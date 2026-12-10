const builtin = @import("builtin");
const std = @import("std");

const provider = @import("../providers/provider.zig");
const models = @import("../providers/models.zig");
const meter = @import("../protocol/meter.zig");
const tools = @import("../tools/tools.zig");
const Registry = @import("../tools/registry.zig").Registry;
const DirectoryChange = @import("../tools/registry.zig").DirectoryChange;
const Hook = @import("../tools/registry.zig").Hook;
const Diagnostics = @import("../tools/registry.zig").Diagnostics;
const HookCall = @import("../tools/registry.zig").Call;
const Prompt = @import("../tools/registry.zig").Prompt;
const Ui = @import("../tools/registry.zig").Ui;
const Converter = @import("../tools/registry.zig").Converter;
const system_prompt = @import("../prompt/prompt.zig");
const Latch = @import("../base/Latch.zig");
const Locked = @import("../base/Locked.zig").Locked;
const Pending = @import("../base/pending.zig").Pending;
const sandbox = @import("../sandbox/sandbox.zig");
const Sandbox = sandbox.Sandbox;
const http = @import("../providers/http.zig");
const chat_completions = @import("../providers/chat_completions.zig");
const Jobs = tools.Jobs;
const owned_mem = @import("../base/owned.zig");
const protocol = @import("../protocol/protocol.zig");
const wire = @import("../protocol/wire.zig");
const ui_status = @import("../protocol/status.zig");
const Vars = @import("Vars.zig");
const actions = @import("../protocol/actions.zig");
const dialogs = @import("../protocol/dialog.zig");
const ui_content = @import("../protocol/content.zig");
const ui_options = @import("../protocol/options.zig");
const Journal = @import("../session/Journal.zig");
const Store = @import("../session/Store.zig");
const tripwire = @import("../base/tripwire.zig");
const session_dirs = @import("../session/dirs.zig");
const compaction = @import("compaction.zig");
const agents = @import("../prompt/agents.zig");
const FileCache = @import("../prompt/FileCache.zig");
const Place = @import("Place.zig");
const Notice = protocol.Notice;
const Request = protocol.Request;
pub const ClientSink = protocol.Sink(protocol.Message, .blocking);
/// Where a connection's messages go.
pub const DeliverySink = @import("Outbox.zig").ClientSink;

const Message = provider.Message;
const ToolCall = provider.ToolCall;
const Loop = @import("Loop.zig");
const connection = @import("connection.zig");
const Session = @import("Session.zig");
const Run = @import("Run.zig");

pub const Core = struct {
    // The loop holds the root session, the attached UIs and the queued prompts.
    // Only the loop sends to clients. Workers do the blocking work: the
    // provider streams, the calls and the hooks. Each posts its result to the
    // loop. Requests and events have a queue each. The loop takes requests
    // first, so the workers' events cannot delay a request. The loop never
    // waits on a worker, so the waits cannot form a cycle.
    gpa: std.mem.Allocator,
    io: std.Io,
    environ: std.process.Environ,
    jobs: *Jobs,
    /// Internal job table created when `Options.jobs` is null, so child agent
    /// jobs always work in `Core`.
    owned_jobs: ?*Jobs = null,
    providers: []const NamedProvider,
    base_prompt: []const u8,
    registry: std.atomic.Value(*const Registry),
    /// The place of the directory where the core starts.
    first_place: Place,
    /// Current place used for the root directory. Guarded by `places_lock`.
    current_first_place: *Place = undefined,
    /// The places that `place_builder` made.
    places: std.ArrayList(*Place) = .empty,
    places_lock: std.Io.Mutex = .init,
    place_builder: ?Place.Builder,
    problems: []const Problem,
    startup_events: []const Notice,
    /// Persistent surfaces hydrated from a resumed journal for the loop's initial snapshot.
    initial_surfaces: []const protocol.Surface = &.{},
    /// The loop changes it, `full_names` and the selections of `sessions`
    /// together while it holds `status_lock`. Other tasks read them while
    /// they hold it.
    models: []const models.Entry,
    /// `provider/name` of each model, which a UI and the session file get.
    full_names: []const []const u8,
    /// The names of the models that the core started with, which it frees.
    own_names: []const []const u8,
    /// The sessions that run or can run, the root first. Guarded by
    /// `status_lock`.
    sessions: std.ArrayList(*Session) = .empty,
    /// The root session.
    root: Session = undefined,
    id: []const u8,
    session_dir: ?std.Io.Dir,
    socket_path: []u8 = &.{},
    spill: ?tools.Context.Spill,
    /// The id that the next child agent gets, unless a file holds it.
    next_agent: std.atomic.Value(u32) = .init(1),
    /// The id that the next saved display artifact gets.
    next_artifact: std.atomic.Value(u32) = .init(1),
    /// Guards the `used` and `last` of each session.
    usage_lock: std.Io.Mutex = .init,
    /// The directories, with those below them, that the user let agents cd to
    /// for this session. Guarded by `status_lock`.
    enterable: std.ArrayList([]const u8) = .empty,
    ends_alone: bool,
    on_ending: ?connection.Hangup,
    /// Set once the core should end: after a `stop`, or when the last
    /// client of a core that ends alone left. Whoever runs the core then
    /// stops it.
    ending: std.Io.Event = .unset,
    restart: ?Restart,
    reload: ?Reload,
    compaction: compaction.Settings,
    limits: agents.Limits,
    lua: tools.lua.Limits,
    store: Store,
    unload_quiescent: Unload,
    /// Where the workers send their messages for clients.
    out: ClientSink,
    /// Rings when `inbox` or `events` gets an item.
    doorbell: Doorbell = .{},
    inbox: Doorbell.Queue(connection.Incoming),
    inbox_buffer: [protocol.inbox_capacity]connection.Incoming = undefined,
    /// Everything the loop handles. Never closed.
    events: Doorbell.Queue(Event),
    events_buffer: [64]Event = undefined,
    retry: RetryPolicy = .{},
    outbox_bytes: u32,
    serials: std.atomic.Value(u32) = .init(0),
    /// Guards the models and the fields that name it.
    status_lock: std.Io.Mutex = .init,
    /// Snapshot of currently attached UIs and their declared actions.
    /// Guarded by `status_lock`.
    attached_uis: []const AttachedUi = &.{},
    /// The session variables store. Points to the active extension host's
    /// `Vars` or `owned_vars` when no host is attached.
    vars: Locked(?*Vars),
    /// Fallback `Vars` used when no extension host supplies one.
    owned_vars: Vars,
    /// Runs the functions of extension actions.
    caller: ?actions.Caller,
    next_dialog: std.atomic.Value(u32) = .init(1),
    next_ui_call: std.atomic.Value(u32) = .init(1),
    /// Pending `confirm` dialogs keyed by id.
    confirms: Pending(u32, ?u32) = .{},
    loop_task: ?std.Io.Future(void) = null,
    loop_running: std.atomic.Value(bool) = .init(false),
    pub const AttachedUi = struct {
        serial: u32,
        name: []const u8,
        actions: []const []const u8 = &.{},

        pub fn hasAction(self: AttachedUi, name: []const u8) bool {
            for (self.actions) |entry| {
                if (std.mem.eql(u8, entry, name)) return true;
            }
            return false;
        }
    };

    pub const Wake = struct {
        /// The agent that gets `event`, or null for the root agent. Owned by
        /// the loop when non-null.
        agent: ?[]const u8 = null,
        event: provider.Event,
        /// Optional MIME-bundled body for UI rendering and journaling.
        body: tools.content.Body = &.{},
        /// Background job id whose notification is acknowledged on delivery.
        job_id: u32 = 0,

        pub fn deinit(self: Wake, gpa: std.mem.Allocator) void {
            if (self.agent) |id| gpa.free(id);
            self.event.deinit(gpa);
            tools.content.deinitBody(gpa, self.body);
        }
    };

    pub const JobOutput = struct {
        agent: []const u8,
        message: protocol.Message,

        pub fn deinit(self: JobOutput, gpa: std.mem.Allocator) void {
            gpa.free(self.agent);
            self.message.deinit(gpa);
        }
    };

    pub const DisplayEvent = struct {
        agent: []const u8,
        parts: []const Journal.Display.Part,
        message: protocol.Message,

        pub fn deinit(self: DisplayEvent, gpa: std.mem.Allocator) void {
            gpa.free(self.agent);
            Journal.freeDisplayParts(gpa, self.parts);
            self.message.deinit(gpa);
        }
    };

    pub const RenderProgress = struct {
        agent: []const u8,
        job_id: ?u32 = null,
        seq: u64 = 0,
        call_id: []const u8,
        tool: []const u8,
        summary: []const u8,
        text: []const u8,

        pub fn deinit(self: RenderProgress, gpa: std.mem.Allocator) void {
            gpa.free(self.agent);
            gpa.free(self.call_id);
            gpa.free(self.tool);
            gpa.free(self.summary);
            gpa.free(self.text);
        }
    };

    const Event = union(enum) {
        message: protocol.Message,
        agent_message: Loop.AgentMessage,
        /// A message for the subscribers of an agent, from any task.
        posted: JobOutput,
        /// A display artifact recorded and broadcast on the single-writer loop.
        display: DisplayEvent,
        /// Renders custom `render_progress` on a worker task without blocking the loop or LuaActor.
        render_progress: RenderProgress,
        /// Completion of a `renderProgressWorker` task (null on OOM; still decrements workers).
        progress_rendered: ?JobOutput,
        /// The `run_end` hooks of this agent's run ran.
        done: *Loop.Node,
        /// A running background job entered a restart-safe wait primitive.
        job_safe_wait,
        /// A worker's answer to a command.
        run: Loop.Answer,
        /// A worker ran the current step of a session's batch of calls.
        batch: Loop.Returned,
        /// A child agent waits for the loop to take it.
        spawn: *Spawn,
        /// An agent's message waits for the loop to deliver it.
        send: *Sending,
        /// A wait, interrupt or stop waits for the loop to run it.
        operate: *Operation,
        /// Interrupts the child agent with this id (owned by core.gpa).
        stop_agent: []const u8,
        /// An event for the model. The loop owns it.
        wake: Wake,
        /// `choose` changed the selection of the agent with this id, which
        /// the loop owns.
        chosen: []const u8,
        /// `setTitle` changed the title of the agent with this id, which
        /// the loop owns.
        titled: []const u8,
        /// Extension actions changed.
        actions_changed,
        /// Extensions published values.
        published,
        /// Resumes interrupted or paused runs after startup finishes. Payload
        /// indicates whether the root agent's journal asked to resume.
        resume_run: bool,
        /// The `run_start` hooks of this agent's run ran.
        started: *Loop.Node,
        /// The `before_run_end` hooks of the agent's run ran and gave these
        /// prompts. The loop owns them.
        ending: struct { agent: *Loop.Node, prompts: Prompts },
        /// A tool set the text of the activity of an agent's run. The loop
        /// owns both.
        activity: struct { agent: []const u8, text: []const u8 },
        /// An agent's retry state. Null clears it. The loop owns `agent`
        /// and `reason`.
        retry: struct { agent: []const u8, retry: ?protocol.Retry },
        /// A worker started or ended an agent's compaction. The loop owns
        /// `agent`.
        compacting: struct { agent: []const u8, now: bool },
        /// A new list of models.
        models: struct { entries: []const models.Entry, full_names: []const []const u8, fallback: []const u8 },
        catalog: CatalogState,
        /// `trigger` or `triggerCall` asks for an action of an agent by
        /// name. `call_id` is empty for an action of the agent. The loop
        /// owns the strings.
        trigger: struct { agent: []const u8, call_id: []const u8, name: []const u8 },
        /// `runUiAction` asks matching attached UI(s) to run a UI action.
        /// The loop owns the strings.
        ui_action: struct {
            call: u32,
            /// The serials of the UIs that run the action. The loop owns it.
            targets: []const u32,
            ui: []const u8,
            name: []const u8,
            args: []const u8,
            handler: ?UiResultHandler,
        },
        /// `cancelUiAction` ends the call with this id.
        ui_action_cancel: u32,
        /// `compactAgent` asks to compact an agent with optional
        /// `instructions`. The loop owns both strings.
        compact: struct { agent: []const u8, instructions: []const u8 },
        /// The loop owns the dialog.
        dialog_open: struct { dialog: dialogs.Dialog, handler: DialogHandler },
        dialog_close: u32,
        /// Background reload preparation finished.
        reload_ready: ReloadReady,
        /// `ui_attach` hooks re-ran for an already-attached UI after reload.
        ui_reloaded: UiReloaded,
        /// The ui_attach hooks ran. The loop owns it.
        attached: Attached,
        /// The loop ends once its work ended.
        end,
        /// The function of an action ended.
        action_ended,
        /// The agent with this id changed its working directory. The loop owns the id.
        moved: []const u8,
        /// A worker with nothing to hand back ended.
        worked,
        /// A handler of a dialog handled its reply.
        delivered,
        /// Tests read the run state of an agent.
        inspect: *Loop.Inspect,
        /// Snapshots all agents in the tree for `jig.agents.list()`.
        list_agents: *AgentsSnapshot,
        /// The connection `serial` closed. The loop sets `forgotten` once
        /// it holds no reference to it.
        disconnected: struct { serial: u32, forgotten: *std.Io.Event },
        /// The client of connection `serial` missed messages.
        stale: u32,
        /// What the loop sent to connection `serial` before its mark went out.
        marked: u32,
        /// A job settled without a wake event (for example on OOM); refresh states.
        jobs_changed,
    };

    pub const AgentsSnapshot = struct {
        arena: std.mem.Allocator,
        items: []const tools.lua.AgentSummary = &.{},
        oom: bool = false,
        done: std.Io.Event = .unset,
    };

    pub const ReloadReady = struct {
        reply: Loop.Reply,
        outcome: union(enum) {
            needs_exec,
            ready: Reload.Ready,
        },
    };

    pub const UiReloaded = struct {
        serial: u32,
        options: []const u8,
        notices: []const Notice = &.{},

        pub fn deinit(self: UiReloaded, gpa: std.mem.Allocator) void {
            gpa.free(self.options);
            for (self.notices) |notice| notice.content.deinit(gpa);
            gpa.free(self.notices);
        }
    };

    pub const UiReload = struct {
        serial: u32,
        name: []const u8,
        options: []const u8,
        option_maps: []const []const u8 = &.{},

        pub fn create(
            gpa: std.mem.Allocator,
            ui_serial: u32,
            name: []const u8,
            options: []const u8,
            option_maps: []const []const u8,
        ) std.mem.Allocator.Error!*UiReload {
            const self = try gpa.create(UiReload);
            errdefer gpa.destroy(self);
            const owned_name = try gpa.dupe(u8, name);
            errdefer gpa.free(owned_name);
            const owned_options = try gpa.dupe(u8, options);
            errdefer gpa.free(owned_options);
            const owned_maps = try gpa.alloc([]const u8, option_maps.len);
            var copied: usize = 0;
            errdefer {
                for (owned_maps[0..copied]) |entry| gpa.free(entry);
                gpa.free(owned_maps);
            }
            for (option_maps, owned_maps) |entry, *dst| {
                dst.* = try gpa.dupe(u8, entry);
                copied += 1;
            }
            self.* = .{
                .serial = ui_serial,
                .name = owned_name,
                .options = owned_options,
                .option_maps = owned_maps,
            };
            return self;
        }

        pub fn deinit(self: *UiReload, gpa: std.mem.Allocator) void {
            gpa.free(self.name);
            gpa.free(self.options);
            for (self.option_maps) |item| gpa.free(item);
            gpa.free(self.option_maps);
            gpa.destroy(self);
        }
    };

    /// Resolved UI options after `ui_attach` hooks, its actions and notices.
    pub const Attached = struct {
        seq: u32,
        /// Null when memory ran out. Then the rest is empty.
        arena: ?*std.heap.ArenaAllocator,
        name: []const u8 = "",
        options: []const u8 = "",
        actions: []const actions.UiAction = &.{},
        notes: []const Notice = &.{},

        pub fn deinit(self: Attached, gpa: std.mem.Allocator) void {
            const arena = self.arena orelse return;
            arena.deinit();
            gpa.destroy(arena);
        }
    };

    pub const DialogHandler = dialogs.Handler;

    /// A call of a UI action: its id, and how many UIs run it. Each of
    /// them delivers one result.
    pub const UiCall = struct { id: u32, targets: u32 };

    /// The outcome of a UI action in one UI.
    pub const UiResult = struct {
        call: u32,
        /// The serial of the UI.
        ui: u32,
        /// The name of the UI.
        name: []const u8,
        outcome: Outcome,

        pub const Outcome = union(enum) {
            /// JSON text. Empty for an action that returns nothing.
            result: []const u8,
            err: []const u8,
        };

        pub fn dupe(self: UiResult, gpa: std.mem.Allocator) std.mem.Allocator.Error!UiResult {
            return owned_mem.dupe(gpa, self);
        }

        pub fn deinit(self: UiResult, gpa: std.mem.Allocator) void {
            owned_mem.deinit(gpa, self);
        }
    };

    /// Receives each result of a UI action call.
    pub const UiResultHandler = struct {
        ctx: *anyopaque,
        /// Handles `result` without blocking the caller. Copies `result`
        /// if retained and invokes `ended` once from any task when done.
        /// Without the memory to handle the result, it fails and does not
        /// call `ended`.
        deliver: *const fn (ctx: *anyopaque, result: UiResult, ended: dialogs.Ended) error{OutOfMemory}!void,
    };

    /// Prompts, in order.
    pub const Prompts = struct {
        buffer: [Core.max_queued]provider.Prompt = undefined,
        len: usize = 0,
        /// When the prompts were taken, in Unix milliseconds.
        time: i64 = 0,

        pub fn items(self: *const Prompts) []const provider.Prompt {
            return self.buffer[0..self.len];
        }
    };

    /// Whether a model catalog is downloading without a cached copy.
    pub const CatalogState = union(enum) {
        idle,
        /// In percent, when it is known.
        loading: ?u8,
    };

    /// The ui_attach hooks to run for the attach `seq`, which owns the rest.
    pub const Attach = struct {
        seq: u32,
        name: []const u8,
        options: []const u8,
        actions: []const actions.UiAction,
        option_maps: []const []const u8 = &.{},

        pub fn deinit(self: Attach, gpa: std.mem.Allocator) void {
            gpa.free(self.name);
            gpa.free(self.options);
            actions.freeUiActions(gpa, self.actions);
            for (self.option_maps) |path| gpa.free(path);
            gpa.free(self.option_maps);
        }
    };

    pub const Options = struct {
        /// The environment of child processes.
        environ: std.process.Environ,
        /// The limits of the tools in the starting directory. Must outlive
        /// the core. Null disables sandboxing.
        sandbox: ?*const Sandbox = null,
        /// Background job manager. Must outlive the core; notifies the core
        /// when jobs finish. Null disables background jobs.
        jobs: ?*Jobs = null,
        /// A model can be selected only when its provider is here. The names
        /// must outlive the core.
        providers: []const NamedProvider,
        /// The lines of the section `jig` of the system prompt.
        base_prompt: []const u8,
        /// The other parts of the section `jig`, apart from the tools. Null
        /// leaves them out. Must outlive the core.
        prompt: ?*const system_prompt.Source = null,
        /// The tools and the hooks. Must outlive the core.
        registry: *const Registry,
        /// The agents that sessions run. Null runs the built-in agent alone.
        /// Must outlive the core.
        agents: ?*const tools.agent.Agents = null,
        places: ?Place.Builder = null,
        /// The models a UI can select. Must outlive the core.
        models: []const models.Entry,
        /// The index in `models` of the model to start with. Its provider
        /// must be set. Null when no model can be used: the core refuses
        /// prompts until a new list of models brings one.
        model: ?usize,
        level: protocol.Level = protocol.default_level,
        cwd: []const u8,
        /// The root agent's id. Empty for a new id. Copied by `init`.
        session_id: []const u8 = "",
        /// The root agent's initial title. Copied by `init`.
        title: []const u8 = "",
        /// Unix milliseconds when the root session was last active.
        last_active_ms: i64 = 0,
        /// The core got its first client when it started, so it ends once
        /// no client is left.
        ends_alone: bool = false,
        /// Called once the core should end.
        on_ending: ?connection.Hangup = null,
        /// Gets a record of each message, of the usage of each request and
        /// of each selection that a request used. It is allocated with the
        /// core's allocator. `init` takes ownership of it.
        journal: ?*Journal = null,
        /// The directory of the session files. The files of child agents go
        /// below it. Must outlive the core.
        session_dir: ?std.Io.Dir = null,
        /// Where the calls of the session and of its child agents keep long
        /// output. Must outlive the core.
        spill: ?tools.Context.Spill = null,
        /// An earlier conversation to go on with. `init` takes ownership of
        /// the slice and its messages; the core's allocator must own them.
        history: Journal.History.Slice = .empty,
        used: meter.Used = .{},
        /// The last request of the earlier conversation. The core keeps a
        /// copy.
        last_request: ?Journal.Request = null,
        /// Makes `restart` possible.
        restart: ?Restart = null,
        /// Makes in-place reload on `restart` possible when binary and
        /// process-level settings are unchanged.
        reload: ?Reload = null,
        /// The problems at the start, which each client gets when it
        /// first subscribes until their source is read again. Must outlive the core.
        problems: []const Problem = &.{},
        /// What happened at the start, for the first UI that attaches.
        events: []const Notice = &.{},
        /// The values that extensions publish. Must outlive the core.
        vars: ?*Vars = null,
        /// Persisted variables loaded from a resumed journal as a JSON object.
        initial_vars: []const u8 = "",
        /// Persisted surfaces loaded from a resumed journal before artifact hydration.
        initial_surfaces: []const Journal.LoadedSurface = &.{},
        /// Runs the functions of extension actions.
        caller: ?actions.Caller = null,
        compaction: compaction.Settings = .{},
        limits: agents.Limits = .{},
        lua: tools.lua.Limits = .{},
        retry: RetryPolicy = .{},
        /// How many bytes of messages wait for a client before it misses
        /// messages and gets the whole state again.
        outbox_bytes: u32 = 8 << 20,
        unload_quiescent: Unload = .immediately,
    };

    /// When the core frees the history of a quiescent child agent whose
    /// session has a file. It reads the file again before the agent runs.
    pub const Unload = enum { never, immediately };

    /// Automatic retry policy for transient provider and transport failures.
    pub const RetryPolicy = struct {
        max_retries: u8 = 3,
        /// Initial retry delay in milliseconds. Doubles on each subsequent attempt.
        base_delay_ms: u64 = 1_000,
        /// Cap on exponential backoff delay.
        max_delay_ms: u64 = 30_000,
        /// Maximum server retry delay in milliseconds. Longer waits fail immediately.
        max_retry_after_ms: u64 = 60_000,
        /// Whether to apply +/-25% jitter to exponential backoff delays.
        jitter: bool = true,

        /// Delay in milliseconds for retry `attempt` (1-based), or null if
        /// retries are exhausted or `retry_after_ms` exceeds `max_retry_after_ms`.
        pub fn delayMs(self: RetryPolicy, attempt: u8, retry_after_ms: ?u64, io: std.Io) ?u64 {
            if (attempt == 0 or attempt > self.max_retries) return null;
            if (retry_after_ms) |server_ms| {
                if (server_ms > self.max_retry_after_ms) return null;
                return server_ms;
            }
            const shift: u6 = @intCast(@min(attempt - 1, 16));
            const exp = self.base_delay_ms <<| shift;
            const capped = @min(exp, self.max_delay_ms);
            if (!self.jitter or capped < 4) return capped;
            var rand_bytes: [8]u8 = undefined;
            io.random(&rand_bytes);
            const span = capped / 2;
            const offset = std.mem.readInt(u64, &rand_bytes, .little) % (span + 1);
            return @min(capped - capped / 4 +| offset, self.max_delay_ms);
        }
    };

    /// Callback to reload configuration, extensions, prompts, and skills in
    /// place when the binary on disk and process-level settings are unchanged.
    pub const Reload = struct {
        ctx: *anyopaque,
        prepare: *const fn (ctx: *anyopaque) anyerror!Prepared,
        activate: *const fn (ctx: *anyopaque, token: *anyopaque) void,
        discard: *const fn (ctx: *anyopaque, token: *anyopaque) void,
        /// Frees retired generations once the loop reaches a quiescent safe
        /// point. Returns true when no retired generations remain.
        reclaim: ?*const fn (ctx: *anyopaque) bool = null,

        pub const Prepared = union(enum) {
            needs_exec,
            ready: Ready,
        };

        pub const Ready = struct {
            token: *anyopaque,
            registry: *const Registry,
            first_place: *Place,
            vars: ?*Vars = null,
            caller: ?actions.Caller = null,
            compaction: compaction.Settings = .{},
            limits: agents.Limits = .{},
            lua: tools.lua.Limits = .{},
            notices: []const Notice = &.{},
        };
    };

    /// A problem that holds until its source is read again.
    pub const Problem = struct {
        source: Source,
        kind: Notice.Kind = .err,
        text: []const u8,

        pub const Source = enum {
            config,
            credentials,
            init,
            catalogs,
            models,
            sandbox,
            agents,
            skills,
            sandbox_rules,
        };
    };

    /// Callback that replaces the core process. `run` receives the active
    /// session ID, selected model (null if none is usable) and thinking level
    /// for the new core. Runs after the `restart` response is sent and returns
    /// only on failure.
    pub const Restart = struct {
        ctx: *anyopaque,
        run: *const fn (ctx: *anyopaque, session_id: []const u8, model: ?[]const u8, level: protocol.Level) anyerror,
        /// Stops reading client input before a latched restart broadcasts
        /// `restarting` and execs.
        pause: ?*const fn (ctx: *anyopaque) void = null,
        /// Called instead of `run` when the restart does not happen.
        cancel: *const fn (ctx: *anyopaque) void,
    };

    pub const NamedProvider = struct { name: []const u8, provider: provider.Provider };

    pub fn providerOf(self: *const Core, model: *const models.Entry) ?provider.Provider {
        for (self.providers) |candidate| {
            if (std.mem.eql(u8, candidate.name, model.provider)) {
                return candidate.provider;
            }
        }
        return null;
    }

    /// Whether `model` can be selected.
    pub fn usable(self: *const Core, model: *const models.Entry) bool {
        return !model.pending and self.providerOf(model) != null;
    }

    pub const Selection = struct {
        /// An index in `models`, or `none`.
        model: u16,
        level: protocol.Level,
        wanted: protocol.Level,

        /// Stands for no model, which only a start without a usable one has.
        const none = std.math.maxInt(u16);

        pub fn isNone(self: Selection) bool {
            return self.model == none;
        }
    };

    /// Allocates the core with `gpa`. `deinit` frees it. The strings in
    /// `options` must outlive the core.
    pub fn init(gpa: std.mem.Allocator, io: std.Io, options: Options) !*Core {
        std.debug.assert(options.models.len <= Selection.none);
        if (options.model) |index| std.debug.assert(index < options.models.len);
        errdefer {
            Journal.deinitHistorySlice(gpa, options.history);
            if (options.journal) |file| {
                file.close();
                gpa.destroy(file);
            }
        }
        const providers = try gpa.dupe(NamedProvider, options.providers);
        errdefer gpa.free(providers);
        const full_names = try gpa.alloc([]const u8, options.models.len);
        var made: usize = 0;
        errdefer {
            for (full_names[0..made]) |name| gpa.free(name);
            gpa.free(full_names);
        }
        for (full_names, options.models) |*name, *entry| {
            name.* = try models.fullName(gpa, entry);
            made += 1;
        }
        const self = try gpa.create(Core);
        errdefer gpa.destroy(self);
        var used = try meter.cloneUsed(gpa, options.used);
        errdefer meter.freeUsed(gpa, &used);
        const new_id = Journal.newId(io);
        const sid = try gpa.dupe(u8, if (options.session_id.len > 0) options.session_id else &new_id);
        errdefer gpa.free(sid);
        const place_cwd = try gpa.dupe(u8, options.cwd);
        errdefer gpa.free(place_cwd);
        var sessions: std.ArrayList(*Session) = try .initCapacity(gpa, 1);
        errdefer sessions.deinit(gpa);
        var owned_jobs: ?*Jobs = null;
        const active_jobs: *Jobs = if (options.jobs) |given| given else blk: {
            const made_jobs = try gpa.create(Jobs);
            made_jobs.* = .init(gpa, io);
            owned_jobs = made_jobs;
            break :blk made_jobs;
        };
        errdefer if (owned_jobs) |j| {
            j.deinit();
            gpa.destroy(j);
        };
        const next_agent: u32 = if (options.session_dir) |dir|
            std.math.add(u32, Journal.maxAgentNumber(io, dir, sid), 1) catch std.math.maxInt(u32)
        else
            1;
        const next_artifact: u32 = if (options.session_dir) |dir|
            std.math.add(u32, Journal.maxArtifactNumber(io, dir, sid), 1) catch std.math.maxInt(u32)
        else
            1;
        var store = try Store.init(gpa, io, options.lua.store_bytes, options.session_dir, sid);
        errdefer store.deinit();
        self.* = .{
            .gpa = gpa,
            .io = io,
            .environ = options.environ,
            .next_agent = .init(next_agent),
            .next_artifact = .init(next_artifact),
            .jobs = active_jobs,
            .owned_jobs = owned_jobs,
            .providers = providers,
            .problems = options.problems,
            .startup_events = options.events,
            .base_prompt = options.base_prompt,
            .registry = .init(options.registry),
            .first_place = .{
                .cwd = place_cwd,
                .prompt = options.prompt,
                .agents = options.agents,
                .sandbox = options.sandbox,
                .rc = .init(1),
            },
            .place_builder = options.places,
            .models = options.models,
            .full_names = full_names,
            .own_names = full_names,
            .id = sid,
            .session_dir = options.session_dir,
            .spill = options.spill,
            .ends_alone = options.ends_alone,
            .unload_quiescent = options.unload_quiescent,
            .on_ending = options.on_ending,
            .restart = options.restart,
            .reload = options.reload,
            .sessions = sessions,
            .compaction = options.compaction,
            .limits = options.limits,
            .lua = options.lua,
            .store = store,
            .out = .{ .ctx = self, .sendFn = post },
            .inbox = .init(&self.doorbell, &self.inbox_buffer),
            .events = .init(&self.doorbell, &self.events_buffer),
            .retry = options.retry,
            .outbox_bytes = options.outbox_bytes,
            .vars = .init(options.vars),
            .owned_vars = .init(gpa, io),
            .caller = options.caller,
        };
        errdefer self.owned_vars.deinit();
        if (self.vars.load(io) == null) _ = self.vars.swap(io, &self.owned_vars);
        if (options.initial_vars.len > 0) try self.vars.load(io).?.seedFromJson(options.initial_vars);
        self.initial_surfaces = try hydrateInitialSurfaces(gpa, io, options.session_dir, sid, options.initial_surfaces);
        errdefer freeSurfaces(gpa, self.initial_surfaces);
        self.current_first_place = &self.first_place;
        const root_title = try gpa.dupe(u8, options.title);
        errdefer gpa.free(root_title);
        self.root = .{
            .core = self,
            .id = sid,
            .title = root_title,
            .last_active_ms = options.last_active_ms,
            .place = &self.first_place,
            .history = options.history.toMultiArrayList(),
            .next_id = Session.nextId(options.history, options.journal),
            .journal = options.journal,
            .seen = .init(gpa, place_cwd),
            .memory = .init(gpa),
            .selection = if (options.model) |index| .{
                .model = @intCast(index),
                .level = models.clamp(&options.models[index], options.level),
                .wanted = options.level,
            } else .{ .model = Selection.none, .level = options.level, .wanted = options.level },
        };
        self.root.call_actions = .init(&self.root.call_actions_buffer);
        self.root.used = used;
        self.sessions.appendAssumeCapacity(&self.root);
        self.jobs.setMaxRunning(self.limits.jobs);
        if (self.caller) |caller| if (caller.set_changed) |set| {
            set(caller.ctx, .{ .ctx = self, .notify = actionsChanged });
        };
        if (self.currentVars()) |vars| vars.setChanged(.{ .ctx = self, .notify = published });
        self.flushPersistedVars();
        if (options.last_request) |last| {
            const total = last.usage.total();
            const index = models.indexOf(options.models, last.model);
            self.root.context_tokens = total;
            self.root.keepLast(last.model, last.usage, .{
                .tokens = total,
                .window = if (index) |at| options.models[at].context_window else 0,
            });
        }
        return self;
    }

    /// Starts reading the requests that arrive through `sink()` and running
    /// the prompts they submit. No UI is attached yet.
    pub fn start(self: *Core) !void {
        errdefer self.stop();
        self.jobs.listen(.{
            .ctx = self,
            .send = jobEnded,
            .ack_on_deliver = true,
            .on_start = jobStarted,
            .on_output = jobOutput,
            .on_progress = jobProgress,
            .on_end = jobFinished,
            .on_remove = jobRemoved,
            .on_safe_wait = jobSafeWait,
            .nested = .{
                .on_call = jobNestedCall,
                .on_start = jobNestedStart,
                .on_result = jobNestedResult,
            },
        });
        self.loop_running.store(true, .release);
        errdefer self.loop_running.store(false, .release);
        self.loop_task = try self.io.concurrent(Loop.main, .{ self, &self.root });
    }

    /// Whether the session is written to disk.
    pub fn recorded(self: *const Core) bool {
        return self.session_dir != null;
    }

    /// Whether the user let agents cd to `cwd` for this session.
    pub fn mayEnter(self: *Core, cwd: []const u8) bool {
        self.status_lock.lockUncancelable(self.io);
        defer self.status_lock.unlock(self.io);
        for (self.enterable.items) |dir| if (Core.within(cwd, dir)) return true;
        return false;
    }

    /// Lets agents cd to `cwd` and below it for this session.
    pub fn allowEntering(self: *Core, cwd: []const u8) std.mem.Allocator.Error!void {
        const owned = try self.gpa.dupe(u8, cwd);
        errdefer self.gpa.free(owned);
        self.status_lock.lockUncancelable(self.io);
        defer self.status_lock.unlock(self.io);
        try self.enterable.append(self.gpa, owned);
    }

    /// Whether `path` is `dir` or below it.
    pub fn within(path: []const u8, dir: []const u8) bool {
        const trimmed = std.mem.trimEnd(u8, dir, "/");
        if (!std.mem.startsWith(u8, path, trimmed)) return false;
        return path.len == trimmed.len or path[trimmed.len] == '/';
    }

    /// Populates `status` with the root agent's usage priced at current
    /// model rates. Callable from any task.
    pub fn fillUsage(self: *Core, arena: std.mem.Allocator, status: *ui_status.Status) std.mem.Allocator.Error!void {
        _ = try self.fillAgentUsage(arena, "", status);
    }

    /// Populates `status` with the usage of `agent` and the agents below
    /// it, priced at current model rates, and with `agent`'s context size.
    /// Returns false when there is no agent `agent`. Callable from any task.
    pub fn fillAgentUsage(
        self: *Core,
        arena: std.mem.Allocator,
        agent: []const u8,
        status: *ui_status.Status,
    ) std.mem.Allocator.Error!bool {
        self.status_lock.lockUncancelable(self.io);
        defer self.status_lock.unlock(self.io);
        const session = self.sessionWith(agent) orelse return false;
        const entries = self.models;
        self.usage_lock.lockUncancelable(self.io);
        defer self.usage_lock.unlock(self.io);
        status.usage = meter.totalOf(session.used);
        status.cost = models.spent(entries, session.used);
        const list = try arena.alloc(ui_status.ModelUse, session.used.map.count());
        for (list, session.used.map.keys(), session.used.map.values()) |*item, name, usage| {
            const prices = if (models.indexOf(entries, name)) |index| entries[index].cost else null;
            item.* = .{
                .name = try arena.dupe(u8, name),
                .usage = usage,
                .cost = if (prices) |known| meter.cost(known, usage) else null,
            };
        }
        status.models = list;
        const last = session.last orelse return true;
        if (last.context_window > 0) status.context = .{ .tokens = last.context_tokens, .window = last.context_window };
        return true;
    }

    /// A report of `agent`'s last request and context size, and of the
    /// usage of `agent` and the agents below it, from any task. Null when
    /// there is no agent `agent`, when it made no request yet, or when
    /// memory runs out.
    pub fn usageReport(self: *Core, agent: []const u8) ?protocol.UsageReport {
        self.status_lock.lockUncancelable(self.io);
        defer self.status_lock.unlock(self.io);
        const session = self.sessionWith(agent) orelse return null;
        const entries = self.models;
        self.usage_lock.lockUncancelable(self.io);
        defer self.usage_lock.unlock(self.io);
        return self.usageReportLocked(session, entries);
    }

    fn usageReportLocked(
        self: *Core,
        session: *const Session,
        entries: []const models.Entry,
    ) ?protocol.UsageReport {
        const last = session.last orelse return null;
        const used = session.used;
        var report: protocol.UsageReport = .{
            .model = self.gpa.dupe(u8, last.model) catch return null,
            .request = last.request,
            .session = meter.cloneUsed(self.gpa, used) catch .{},
            .cost = models.spent(entries, used),
            .context_tokens = last.context_tokens,
            .context_window = last.context_window,
        };
        if (report.session.map.count() != used.map.count()) {
            (protocol.Message{ .usage = report }).deinit(self.gpa);
            return null;
        }
        for (used.map.keys(), used.map.values()) |name, usage| {
            const index = models.indexOf(entries, name) orelse continue;
            const prices = entries[index].cost orelse continue;
            const key = self.gpa.dupe(u8, name) catch break;
            report.costs.map.put(self.gpa, key, meter.cost(prices, usage)) catch {
                self.gpa.free(key);
                break;
            };
        } else return report;
        (protocol.Message{ .usage = report }).deinit(self.gpa);
        return null;
    }

    /// Adds one request's usage to `agent` and its ancestors, returning
    /// `agent`'s updated report. A null `context` preserves `agent`'s previous
    /// context size. Callable from any task.
    pub fn addUsage(
        self: *Core,
        agent: []const u8,
        name: []const u8,
        usage: provider.Usage,
        context: ?ContextSize,
    ) ?protocol.UsageReport {
        self.status_lock.lockUncancelable(self.io);
        defer self.status_lock.unlock(self.io);
        const session = self.sessionWith(agent) orelse return null;
        const entries = self.models;
        self.usage_lock.lockUncancelable(self.io);
        defer self.usage_lock.unlock(self.io);
        var each: ?*Session = session;
        while (each) |above| : (each = if (above.caller) |caller| self.sessionWith(caller) else null) {
            // ziglint-ignore: Z026
            meter.addUsed(self.gpa, &above.used, name, usage) catch {};
        }
        session.keepLast(name, usage, context);
        return self.usageReportLocked(session, entries);
    }

    pub const Current = struct {
        /// `provider/name`, empty when no model can be used. Lives as long
        /// as the core.
        model: []const u8,
        level: protocol.Level,
        /// Whether the model reasons, so that `level` applies.
        reasons: bool,
    };

    /// The model and the level of the next request of the agent `agent`,
    /// from any task. An empty model when it has none or does not run.
    pub fn current(self: *Core, agent: []const u8) Current {
        self.status_lock.lockUncancelable(self.io);
        defer self.status_lock.unlock(self.io);
        const session = self.sessionWith(agent) orelse return .{ .model = "", .level = .off, .reasons = false };
        const selected = session.selection;
        if (selected.isNone()) return .{ .model = "", .level = selected.level, .reasons = false };
        return .{
            .model = self.full_names[selected.model],
            .level = selected.level,
            .reasons = models.reasons(&self.models[selected.model]),
        };
    }

    /// A copy of the root agent's working directory, from any task.
    pub fn rootCwd(self: *Core, arena: std.mem.Allocator) std.mem.Allocator.Error![]const u8 {
        self.status_lock.lockUncancelable(self.io);
        defer self.status_lock.unlock(self.io);
        return arena.dupe(u8, self.root.place.cwd);
    }

    pub const Chosen = struct { entry: *const models.Entry, name: []const u8, selection: Selection };

    /// The selection of the agent `agent`, from any task. Null when it
    /// does not run.
    pub fn selectionWith(self: *Core, agent: []const u8) ?Selection {
        self.status_lock.lockUncancelable(self.io);
        defer self.status_lock.unlock(self.io);
        const session = self.sessionWith(agent) orelse return null;
        return session.selection;
    }

    /// The selection of `session`, from any task.
    pub fn selectionOf(self: *Core, session: *const Session) Selection {
        self.status_lock.lockUncancelable(self.io);
        defer self.status_lock.unlock(self.io);
        return session.selection;
    }

    /// The selection of `session` and its model, from any task. Null when
    /// no model can be used. A run never gets null.
    pub fn chosen(self: *Core, session: *const Session) ?Chosen {
        self.status_lock.lockUncancelable(self.io);
        defer self.status_lock.unlock(self.io);
        const selected = session.selection;
        if (selected.isNone()) return null;
        return .{
            .entry = &self.models[selected.model],
            .name = self.full_names[selected.model],
            .selection = selected,
        };
    }

    /// Returns a snapshot of `agent`'s callback metadata allocated in `arena`,
    /// or null when `agent` is not active in this core. Callable from any task.
    pub fn agentMetadata(
        self: *Core,
        arena: std.mem.Allocator,
        agent: []const u8,
    ) std.mem.Allocator.Error!?tools.Context.Metadata {
        self.status_lock.lockUncancelable(self.io);
        defer self.status_lock.unlock(self.io);
        const session = self.sessionWith(agent) orelse return null;
        return try self.snapshotMetadataLocked(arena, session);
    }

    fn snapshotMetadataLocked(
        self: *Core,
        arena: std.mem.Allocator,
        session: *const Session,
    ) std.mem.Allocator.Error!tools.Context.Metadata {
        const selected = session.selection;
        const model: ?Writer = if (selected.isNone()) null else .{
            .entry = &self.models[selected.model],
            .name = self.full_names[selected.model],
            .level = selected.level,
        };
        const raw = session.metadataWith(model);
        const agent_copy: ?*const agents.Definition = if (raw.agent) |def| blk: {
            const copy = try arena.create(agents.Definition);
            copy.* = try def.dupe(arena);
            break :blk copy;
        } else null;
        return .{
            .session = if (raw.session) |s| try arena.dupe(u8, s) else null,
            .cwd = if (raw.cwd) |cwd| try arena.dupe(u8, cwd) else null,
            .agent = agent_copy,
            .agent_id = if (raw.agent_id) |id| try arena.dupe(u8, id) else null,
            .parent = if (raw.parent) |p| try arena.dupe(u8, p) else null,
            .model = if (raw.model) |m| try arena.dupe(u8, m) else null,
            .thinking = raw.thinking,
        };
    }

    pub const HistoryError = error{ OutOfMemory, ReadFailed };

    /// Copies the conversation entries of `agent`'s branch ending at `at` (or
    /// its current position when null) into `arena` from any task. Returns null
    /// when `agent` does not exist.
    pub fn readHistory(
        self: *Core,
        arena: std.mem.Allocator,
        agent: []const u8,
        at: ?u32,
        context: bool,
    ) HistoryError!?[]const Journal.Snapshot {
        self.status_lock.lockUncancelable(self.io);
        defer self.status_lock.unlock(self.io);
        const session = self.sessionWith(agent) orelse return null;
        return session.snapshotHistory(arena, at, context) catch |err| switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            else => error.ReadFailed,
        };
    }

    pub const ChooseError = error{ UnknownAgent, UnknownModel, AmbiguousModel, ProviderUnavailable, NoModel };

    pub const SetTitleError = error{ UnknownAgent, OutOfMemory };

    /// Sets `text` as the title of `agent` from any task, persists it when the
    /// agent's session is idle or returns to the loop, and notifies UIs. An
    /// empty `agent` names the root.
    pub fn setTitle(self: *Core, agent: []const u8, text: []const u8) SetTitleError!void {
        const id = blk: {
            self.status_lock.lockUncancelable(self.io);
            defer self.status_lock.unlock(self.io);
            const found = self.sessionWith(agent);
            const session = found orelse return error.UnknownAgent;
            const copy = try self.gpa.dupe(u8, text);
            errdefer self.gpa.free(copy);
            const id_copy = try self.gpa.dupe(u8, session.agentId());
            self.gpa.free(session.title);
            session.title = copy;
            session.title_dirty = true;
            break :blk id_copy;
        };
        self.events.putUncancelable(self.io, .{ .titled = id }) catch unreachable;
    }

    /// Sets `text` as the title of `agent` without posting a loop event.
    pub fn setTitleInPlace(self: *Core, agent: []const u8, text: []const u8) SetTitleError!void {
        self.status_lock.lockUncancelable(self.io);
        defer self.status_lock.unlock(self.io);
        const session = self.sessionWith(agent) orelse return error.UnknownAgent;
        const copy = try self.gpa.dupe(u8, text);
        self.gpa.free(session.title);
        session.title = copy;
        session.title_dirty = true;
    }

    /// The working directory of `agent`, from any task. Null when it does not run.
    pub fn cwdOf(self: *Core, agent: []const u8, gpa: std.mem.Allocator) error{OutOfMemory}!?[]u8 {
        self.status_lock.lockUncancelable(self.io);
        defer self.status_lock.unlock(self.io);
        const session = self.sessionWith(agent) orelse return null;
        return try gpa.dupe(u8, session.place.cwd);
    }

    /// Returns a copy of `agent`'s current title (empty string when unset), or
    /// null if no agent has that id. An empty `agent` names the root.
    pub fn titleOf(self: *Core, agent: []const u8, gpa: std.mem.Allocator) error{OutOfMemory}!?[]u8 {
        self.status_lock.lockUncancelable(self.io);
        defer self.status_lock.unlock(self.io);
        const found = self.sessionWith(agent);
        const session = found orelse return null;
        return try gpa.dupe(u8, session.title);
    }

    /// Runs a one-shot chat completion without tools, agent history, or
    /// hooks, on `req.model` or else the model of `req.agent`.
    /// Records token usage into the usage of `req.agent`, if any, without
    /// changing its context window size. Safe from any task.
    pub fn chat(
        self: *Core,
        arena: std.mem.Allocator,
        req: provider.ChatRequest,
    ) provider.ChatOutcome {
        const resolved = blk: {
            self.status_lock.lockUncancelable(self.io);
            defer self.status_lock.unlock(self.io);
            const index: usize = if (req.model) |name| idx: {
                const found = models.indexOf(self.models, name) orelse {
                    const msg = if (models.count(self.models, name) > 1)
                        arena.print(
                            "the model {s} is in more than one provider; name it as provider/name",
                            .{name},
                        ) catch return .oom
                    else
                        arena.print("unknown model {s}", .{name}) catch return .oom;
                    return .{ .err = msg };
                };
                if (self.models[found].pending) {
                    return .{ .err = arena.print("unknown model {s}", .{name}) catch return .oom };
                }
                break :idx found;
            } else idx: {
                const agent = req.agent orelse return .{ .err = "name a model when no agent asks" };
                const session = self.sessionWith(agent) orelse return .{ .err = "the agent does not run" };
                const selected = session.selection;
                if (selected.isNone()) return .{ .err = "no model is available" };
                break :idx selected.model;
            };
            const entry = self.models[index];
            const prov = self.providerOf(&entry) orelse {
                const name = req.model orelse self.full_names[index];
                return .{ .err = arena.print("the provider of {s} is not available", .{name}) catch return .oom };
            };
            const full_name = arena.dupe(u8, self.full_names[index]) catch return .oom;
            break :blk .{ .entry = entry, .prov = prov, .full_name = full_name };
        };
        if (self.ending.isSet()) return .{ .err = "request aborted" };
        if (req.abort) |latch| if (latch.isSet()) return .{ .err = "request aborted" };
        if (req.cancel) |latch| if (latch.isSet()) return .{ .err = "request aborted" };

        const entry = resolved.entry;
        const level = models.clamp(&entry, req.thinking);

        var call_abort: Latch = .{};
        var stop_event: std.Io.Event = .unset;
        var done: std.atomic.Value(bool) = .init(false);
        var timed_out: std.atomic.Value(bool) = .init(false);
        var abort_listener: Latch.Listener = .{ .event = &stop_event };
        var cancel_listener: Latch.Listener = .{ .event = &stop_event };
        if (req.abort) |latch| latch.listen(self.io, &abort_listener);
        defer if (req.abort) |latch| latch.unlisten(self.io, &abort_listener);
        if (req.cancel) |latch| latch.listen(self.io, &cancel_listener);
        defer if (req.cancel) |latch| latch.unlisten(self.io, &cancel_listener);

        var watch_future: ?std.Io.Future(void) = if (req.abort != null or req.cancel != null or req.timeout_ns > 0)
            self.io.concurrent(watchChatStop, .{
                self.io,
                &stop_event,
                &call_abort,
                &done,
                &timed_out,
                req.timeout_ns,
            }) catch null
        else
            null;
        defer {
            done.store(true, .release);
            stop_event.set(self.io);
            if (watch_future) |*future| future.await(self.io);
        }

        const Collector = struct {
            const Self = @This();
            gpa: std.mem.Allocator,
            text: std.ArrayList(u8) = .empty,
            thinking: std.ArrayList(u8) = .empty,
            usage: provider.Usage = .{},
            oom: bool = false,

            fn onText(ctx: *anyopaque, delta: []const u8) void {
                const collector: *Self = @ptrCast(@alignCast(ctx));
                collector.text.appendSlice(collector.gpa, delta) catch {
                    collector.oom = true;
                };
            }

            fn onThinking(ctx: *anyopaque, delta: []const u8) void {
                const collector: *Self = @ptrCast(@alignCast(ctx));
                collector.thinking.appendSlice(collector.gpa, delta) catch {
                    collector.oom = true;
                };
            }

            fn onUsage(ctx: *anyopaque, used: provider.Usage) void {
                const collector: *Self = @ptrCast(@alignCast(ctx));
                collector.usage.add(used);
            }
        };

        var collector: Collector = .{ .gpa = self.gpa };
        defer collector.text.deinit(self.gpa);
        defer collector.thinking.deinit(self.gpa);

        const sink: provider.StreamSink = .{
            .ctx = &collector,
            .text_delta = Collector.onText,
            .thinking_delta = Collector.onThinking,
            .tool_call = null,
            .usage = Collector.onUsage,
            .state = null,
        };
        var diag: provider.Diagnostics = .{};
        const finish = resolved.prov.stream(
            .{
                .system = req.system,
                .messages = req.messages,
                .tools = .{},
                .model = &entry,
                .level = level,
                .max_output = req.max_output,
            },
            sink,
            &call_abort,
            &diag,
        ) catch |err| {
            if (req.agent) |agent| {
                if (collector.usage.total() > 0) self.chatUsage(agent, resolved.full_name, collector.usage);
            }
            return switch (err) {
                error.OutOfMemory => .oom,
                error.Aborted => .{ .err = if (timed_out.load(.acquire)) "request timed out" else "request aborted" },
                else => blk: {
                    const detail = diag.message();
                    const text = if (detail.len > 0) detail else @errorName(err);
                    break :blk .{ .err = arena.dupe(u8, text) catch return .oom };
                },
            };
        };

        if (req.agent) |agent| {
            if (collector.usage.total() > 0) self.chatUsage(agent, resolved.full_name, collector.usage);
        }
        if (collector.oom) return .oom;
        const text = arena.dupe(u8, collector.text.items) catch return .oom;
        const thinking = arena.dupe(u8, collector.thinking.items) catch return .oom;
        return .{ .ok = .{
            .text = text,
            .thinking = thinking,
            .finish = finish,
            .model = resolved.full_name,
            .usage = collector.usage,
        } };
    }

    fn chatUsage(self: *Core, agent: []const u8, name: []const u8, usage: provider.Usage) void {
        const report = self.addUsage(agent, name, usage, null) orelse return;
        self.postTo(agent, .{ .usage = report });
    }

    fn watchChatStop(
        io: std.Io,
        stop_event: *std.Io.Event,
        call_abort: *Latch,
        done: *const std.atomic.Value(bool),
        timed_out: *std.atomic.Value(bool),
        timeout_ns: i96,
    ) void {
        const timeout: std.Io.Timeout = if (timeout_ns > 0)
            .{ .duration = .{ .raw = .fromNanoseconds(timeout_ns), .clock = .awake } }
        else
            .none;
        const deadline = timeout.toDeadline(io);
        while (!done.load(.acquire)) {
            stop_event.waitTimeout(io, deadline) catch |err| switch (err) {
                error.Canceled => break,
                error.Timeout => {
                    if (done.load(.acquire)) return;
                    timed_out.store(true, .release);
                    call_abort.set(io);
                    return;
                },
            };
            if (!done.load(.acquire)) call_abort.set(io);
            return;
        }
    }

    pub fn choose(self: *Core, agent: []const u8, model: ?[]const u8, level: ?protocol.Level) ChooseError!void {
        const id = id: {
            self.status_lock.lockUncancelable(self.io);
            defer self.status_lock.unlock(self.io);
            const found = self.sessionWith(agent);
            const session = found orelse return error.UnknownAgent;
            _ = try self.pickFor(session, model, level);
            break :id self.gpa.dupe(u8, session.agentId()) catch return;
        };
        self.events.putUncancelable(self.io, .{ .chosen = id }) catch unreachable;
    }

    pub fn pick(self: *Core, agent: []const u8, model: ?[]const u8, level: ?protocol.Level) ChooseError!Selection {
        self.status_lock.lockUncancelable(self.io);
        defer self.status_lock.unlock(self.io);
        const session = self.sessionWith(agent) orelse return error.UnknownAgent;
        return self.pickFor(session, model, level);
    }

    fn pickFor(self: *Core, session: *Session, model: ?[]const u8, level: ?protocol.Level) ChooseError!Selection {
        var selected = session.selection;
        if (model) |name| {
            const index = models.indexOf(self.models, name) orelse
                return if (models.count(self.models, name) > 1) error.AmbiguousModel else error.UnknownModel;
            if (self.models[index].pending) return error.UnknownModel;
            if (self.providerOf(&self.models[index]) == null) return error.ProviderUnavailable;
            selected.model = @intCast(index);
        }
        if (selected.isNone()) return error.NoModel;
        if (level) |wanted| selected.wanted = wanted;
        selected.level = models.clamp(&self.models[selected.model], selected.wanted);
        session.selection = selected;
        return selected;
    }

    pub fn currentRegistry(self: *const Core) *const Registry {
        return self.registry.load(.acquire);
    }

    pub fn setRegistry(self: *Core, next: *const Registry) void {
        self.registry.store(next, .release);
    }

    pub fn currentCompaction(self: *Core) compaction.Settings {
        self.status_lock.lockUncancelable(self.io);
        defer self.status_lock.unlock(self.io);
        return self.compaction;
    }

    pub fn currentLimits(self: *Core) agents.Limits {
        self.status_lock.lockUncancelable(self.io);
        defer self.status_lock.unlock(self.io);
        return self.limits;
    }

    pub fn currentLua(self: *Core) tools.lua.Limits {
        self.status_lock.lockUncancelable(self.io);
        defer self.status_lock.unlock(self.io);
        return self.lua;
    }

    pub fn setSettings(
        self: *Core,
        next_compaction: compaction.Settings,
        next_limits: agents.Limits,
        next_lua: tools.lua.Limits,
    ) void {
        self.status_lock.lockUncancelable(self.io);
        self.compaction = next_compaction;
        self.limits = next_limits;
        self.lua = next_lua;
        self.status_lock.unlock(self.io);
        self.jobs.setMaxRunning(next_limits.jobs);
    }

    pub fn currentVars(self: *Core) ?*Vars {
        return self.vars.load(self.io);
    }

    pub fn swapVars(self: *Core, next: ?*Vars) ?*Vars {
        return self.vars.swap(self.io, next);
    }

    pub fn invalidatePlaces(self: *Core, next_first: *Place) void {
        self.places_lock.lockUncancelable(self.io);
        defer self.places_lock.unlock(self.io);
        self.current_first_place.markStale();
        self.current_first_place = next_first;
        for (self.places.items) |place| place.markStale();
    }

    /// Returns the number of active references to `place`.
    pub fn placeUsers(_: *Core, place: *const Place) u32 {
        return place.users();
    }

    /// Returns the place for `cwd` with its reference count incremented.
    /// Call `leave` to release the reference.
    pub fn placeFor(self: *Core, cwd: []const u8) !*Place {
        self.places_lock.lockUncancelable(self.io);
        defer self.places_lock.unlock(self.io);
        const found = for (self.places.items) |place| {
            if (!place.isStale() and std.mem.eql(u8, place.cwd, cwd)) break place;
        } else if (self.place_builder == null or std.mem.eql(u8, self.current_first_place.cwd, cwd))
            self.current_first_place
        else blk: {
            const builder = self.place_builder.?;
            try self.places.ensureUnusedCapacity(self.gpa, 1);
            const made = try builder.build(builder.ctx, cwd);
            self.places.appendAssumeCapacity(made);
            break :blk made;
        };
        found.rc.acquire();
        return found;
    }

    /// Adds a user to `place`, which has one already.
    pub fn enter(_: *Core, place: *Place) void {
        place.rc.retain();
    }

    /// Drops a user of `place` and frees it when it has none.
    pub fn leave(self: *Core, place: *Place) void {
        self.places_lock.lockUncancelable(self.io);
        if (!place.rc.release()) {
            self.places_lock.unlock(self.io);
            return;
        }
        const index = std.mem.findScalar(*Place, self.places.items, place) orelse {
            self.places_lock.unlock(self.io);
            return;
        };
        _ = self.places.swapRemove(index);
        self.places_lock.unlock(self.io);
        const builder = self.place_builder.?;
        builder.free(builder.ctx, place);
    }

    const EnteredSnapshot = struct {
        place: *Place,
        depth: u32,
        metadata: tools.Context.Metadata,
    };

    fn enterPlaceOf(self: *Core, agent: []const u8) ?*Place {
        self.status_lock.lockUncancelable(self.io);
        defer self.status_lock.unlock(self.io);
        const session = self.sessionWith(agent) orelse return null;
        const place = session.place;
        self.enter(place);
        return place;
    }

    fn enterSessionSnapshot(
        self: *Core,
        arena: std.mem.Allocator,
        agent: []const u8,
    ) std.mem.Allocator.Error!?EnteredSnapshot {
        self.status_lock.lockUncancelable(self.io);
        defer self.status_lock.unlock(self.io);
        const session = self.sessionWith(agent) orelse return null;
        const metadata = try self.snapshotMetadataLocked(arena, session);
        const place = session.place;
        self.enter(place);
        return .{
            .place = place,
            .depth = session.depth,
            .metadata = metadata,
        };
    }

    /// The session of the agent `agent`. An empty id and `<session id>/0`
    /// name the root.
    pub fn sessionWith(self: *Core, agent: []const u8) ?*Session {
        if (agent.len == 0) return &self.root;
        const id = protocol.bareId(agent);
        for (self.sessions.items) |session| {
            if (std.mem.eql(u8, session.agentId(), id)) return session;
        }
        return null;
    }

    /// Makes `entries` the models that can be selected, from any task. The
    /// selection keeps its model when `entries` has it, else it becomes
    /// `fallback`, else the first model that can be used. `full_names` are
    /// those of `entries`, as `models.fullNames` makes them. All three must
    /// outlive the core.
    pub fn replaceModels(
        self: *Core,
        entries: []const models.Entry,
        full_names: []const []const u8,
        fallback: []const u8,
    ) void {
        const listed: @FieldType(Event, "models") = .{
            .entries = entries,
            .full_names = full_names,
            .fallback = fallback,
        };
        self.events.putUncancelable(self.io, .{ .models = listed }) catch unreachable;
    }

    pub fn catalogProgress(self: *Core, state: CatalogState) void {
        self.events.putUncancelable(self.io, .{ .catalog = state }) catch unreachable;
    }

    /// Raises an external event for the agent `agent` from any task. An
    /// empty id names the root. Delivers it immediately if idle,
    /// before the next request during a run, or with the next prompt after an
    /// interrupt or when no model is usable. Copies `source` and `text`,
    /// replacing invalid UTF-8 with U+FFFD.
    pub fn raise(self: *Core, agent: []const u8, source: []const u8, text: []const u8) void {
        const owner = self.gpa.dupe(u8, agent) catch return;
        const event = self.textEvent(source, text) catch return self.gpa.free(owner);
        self.events.putUncancelable(self.io, .{ .wake = .{ .agent = owner, .event = event } }) catch unreachable;
    }

    fn textEvent(self: *Core, source: []const u8, text: []const u8) !provider.Event {
        const clean_source = try self.gpa.print("{f}", .{std.unicode.fmtUtf8(source)});
        errdefer self.gpa.free(clean_source);
        return .{ .source = clean_source, .text = try self.gpa.print("{f}", .{std.unicode.fmtUtf8(text)}) };
    }

    pub fn protocolJob(self: *const Core, gpa: std.mem.Allocator, entry: Jobs.Snapshot) !protocol.Job {
        const id = try gpa.print("{s}/{d}", .{ self.id, entry.id });
        errdefer gpa.free(id);
        const agent = try gpa.dupe(u8, if (entry.agent_id.len > 0) entry.agent_id else self.id);
        errdefer gpa.free(agent);
        const call = try gpa.dupe(u8, entry.call_id);
        errdefer gpa.free(call);
        const tool = try gpa.dupe(u8, entry.tool);
        errdefer gpa.free(tool);
        const summary = try gpa.print("{f}", .{std.unicode.fmtUtf8(entry.label)});
        errdefer gpa.free(summary);
        const progress = try gpa.print("{f}", .{std.unicode.fmtUtf8(entry.progress)});
        errdefer gpa.free(progress);
        const display = try entry.display.dupe(gpa);
        errdefer display.deinit(gpa);
        const result = try tools.content.dupeBody(gpa, entry.result);
        errdefer tools.content.deinitBody(gpa, result);
        const mapped: MappedJobStatus = if (entry.status) |st| mapJobStatus(st) else .{};
        return .{
            .id = id,
            .agent = agent,
            .call = call,
            .tool = tool,
            .summary = summary,
            .progress = progress,
            .display = display,
            .started_ms = entry.started_ms,
            .status = mapped.status,
            .code = mapped.code,
            .result = result,
            .ended_ms = entry.ended_ms,
        };
    }

    const MappedJobStatus = struct {
        status: ?protocol.Job.Status = null,
        code: ?u32 = null,
    };

    fn mapJobStatus(status: Jobs.Status) MappedJobStatus {
        return switch (status) {
            .completed => .{ .status = .completed, .code = null },
            .failed => .{ .status = .failed, .code = null },
            .stopped => .{ .status = .stopped, .code = null },
            .exited => |code| .{ .status = .exited, .code = code },
            .signal => |sig| .{ .status = .signal, .code = sig },
        };
    }

    fn jobStarted(ctx: *anyopaque, entry: Jobs.Snapshot) void {
        const self: *Core = @ptrCast(@alignCast(ctx));
        const job = self.protocolJob(self.gpa, entry) catch return;
        self.events.putUncancelable(self.io, .{ .message = .{ .job_start = job } }) catch unreachable;
    }

    const job_output_tw = tripwire.Module(enum {
        call,
        clean,
    }, std.mem.Allocator.Error);

    const job_finished_tw = tripwire.Module(enum {
        dupe_body,
    }, std.mem.Allocator.Error);

    fn jobOutput(ctx: *anyopaque, agent_id: []const u8, id: u32, call_id: []const u8, text: []const u8) void {
        const self: *Core = @ptrCast(@alignCast(ctx));
        // ziglint-ignore: Z026
        self.postJobOutput(agent_id, id, call_id, text) catch {};
    }

    fn jobProgress(
        ctx: *anyopaque,
        agent_id: []const u8,
        id: u32,
        seq: u64,
        call_id: []const u8,
        tool: []const u8,
        summary: []const u8,
        progress: []const u8,
    ) void {
        const self: *Core = @ptrCast(@alignCast(ctx));
        self.postProgress(agent_id, id, seq, call_id, tool, summary, progress);
    }

    fn postJobOutput(self: *Core, agent_id: []const u8, _: u32, call_id: []const u8, text: []const u8) !void {
        if (call_id.len == 0) return;
        const owner = try self.gpa.dupe(u8, agent_id);
        errdefer self.gpa.free(owner);
        try job_output_tw.check(.call);
        const call = try self.gpa.dupe(u8, call_id);
        errdefer self.gpa.free(call);
        try job_output_tw.check(.clean);
        const clean = try self.gpa.print("{f}", .{std.unicode.fmtUtf8(text)});
        self.events.putUncancelable(self.io, .{ .posted = .{
            .agent = owner,
            .message = .{ .tool_output = .{ .call_id = call, .text = clean } },
        } }) catch unreachable;
    }

    fn jobFinished(
        ctx: *anyopaque,
        id: u32,
        status: Jobs.Status,
        result: tools.content.Body,
        ended_ms: i64,
    ) void {
        const self: *Core = @ptrCast(@alignCast(ctx));
        // ziglint-ignore: Z026
        self.postJobFinished(id, status, result, ended_ms) catch {};
    }

    fn postJobFinished(
        self: *Core,
        id: u32,
        status: Jobs.Status,
        result: tools.content.Body,
        ended_ms: i64,
    ) !void {
        const wire_id = try self.gpa.print("{s}/{d}", .{ self.id, id });
        errdefer self.gpa.free(wire_id);
        try job_finished_tw.check(.dupe_body);
        const body = try tools.content.dupeBody(self.gpa, result);
        const mapped = mapJobStatus(status);
        self.events.putUncancelable(self.io, .{ .message = .{ .job_end = .{
            .id = wire_id,
            .status = mapped.status.?,
            .code = mapped.code,
            .result = body,
            .ended_ms = ended_ms,
        } } }) catch unreachable;
    }

    fn jobRemoved(ctx: *anyopaque, id: u32) void {
        const self: *Core = @ptrCast(@alignCast(ctx));
        const wire_id = self.gpa.print("{s}/{d}", .{ self.id, id }) catch return;
        _ = self.postEvent(.{ .message = .{ .job_remove = wire_id } });
    }

    fn jobSafeWait(ctx: *anyopaque) void {
        const self: *Core = @ptrCast(@alignCast(ctx));
        _ = self.postEvent(.job_safe_wait);
    }

    fn postAgentMessage(self: *Core, agent_id: []const u8, message: protocol.Message) void {
        const owner = self.gpa.dupe(u8, agent_id) catch {
            message.deinit(self.gpa);
            return;
        };
        const posted: JobOutput = .{ .agent = owner, .message = message };
        _ = self.postEvent(.{ .posted = posted });
    }

    fn jobNestedCall(
        ctx: *anyopaque,
        agent_id: []const u8,
        call_id: []const u8,
        parent_call_id: []const u8,
        name: []const u8,
        rendered: tools.RenderedCall,
    ) void {
        const self: *Core = @ptrCast(@alignCast(ctx));
        const message = Session.buildNestedCall(self.gpa, call_id, parent_call_id, name, rendered) catch return;
        self.postAgentMessage(agent_id, message);
    }

    fn jobNestedStart(
        ctx: *anyopaque,
        agent_id: []const u8,
        call_id: []const u8,
        started_ms: i64,
        call_actions: []const tools.Action,
    ) void {
        const self: *Core = @ptrCast(@alignCast(ctx));
        const message = Session.buildNestedStart(self.gpa, call_id, started_ms, call_actions) catch return;
        self.postAgentMessage(agent_id, message);
    }

    fn jobNestedResult(
        ctx: *anyopaque,
        agent_id: []const u8,
        call_id: []const u8,
        result: tools.Result,
        time: i64,
        elapsed_ms: ?u64,
    ) void {
        const self: *Core = @ptrCast(@alignCast(ctx));
        const message = Session.buildNestedResult(self.gpa, call_id, result, time, elapsed_ms) catch return;
        self.postAgentMessage(agent_id, message);
    }

    fn jobEnded(
        ctx: *anyopaque,
        agent_id: []const u8,
        tool: []const u8,
        id: u32,
        text: []const u8,
        body: tools.content.Body,
    ) void {
        const self: *Core = @ptrCast(@alignCast(ctx));
        var dropped: [16]u32 = undefined;
        const event = self.textEvent(tool, text) catch {
            for (self.jobs.markNotified(id, &dropped)) |removed| jobRemoved(self, removed);
            _ = self.postEvent(.jobs_changed);
            return;
        };
        const target: ?[]const u8 = if (agent_id.len > 0) self.gpa.dupe(u8, agent_id) catch {
            event.deinit(self.gpa);
            for (self.jobs.markNotified(id, &dropped)) |removed| jobRemoved(self, removed);
            _ = self.postEvent(.jobs_changed);
            return;
        } else null;
        const owned_body = tools.content.dupeBody(self.gpa, body) catch &.{};
        _ = self.postEvent(.{ .wake = .{
            .agent = target,
            .event = event,
            .body = owned_body,
            .job_id = id,
        } });
    }

    /// Opens a connection to `ui`. Valid after `start`. The caller closes
    /// it before the core stops.
    pub fn connect(self: *Core, client: DeliverySink, hangup: ?connection.Hangup) !*connection.Connection {
        return connection.Connection.open(self, client, hangup);
    }

    /// Returns once the loop holds no reference to the connection
    /// `serial`. Runs on the task that stops the core.
    pub fn disconnect(self: *Core, closed: u32) void {
        if (self.loop_task == null) return;
        var forgotten: std.Io.Event = .unset;
        self.events.putUncancelable(self.io, .{ .disconnected = .{
            .serial = closed,
            .forgotten = &forgotten,
        } }) catch unreachable;
        forgotten.waitUncancelable(self.io);
    }

    /// A number that no other connection of the core has.
    pub fn serial(self: *Core) u32 {
        return self.serials.fetchAdd(1, .monotonic);
    }

    /// Queues a request without waiting. False when the inbox is full or
    /// the core stopped.
    pub fn receive(self: *Core, incoming: connection.Incoming) bool {
        self.inbox.tryPut(self.io, incoming) catch return false;
        return true;
    }

    /// Ends the running prompt, stops the tasks and frees the prompts that
    /// wait. An attached UI must not block forever meanwhile.
    /// Sets `ending` and calls `on_ending`, once. From the loop's task.
    pub fn end(self: *Core) void {
        if (self.ending.isSet()) return;
        self.ending.set(self.io);
        if (self.on_ending) |hook| hook.run(hook.ctx);
    }

    fn postEvent(self: *Core, event: Event) bool {
        self.events.putUncancelable(self.io, event) catch {
            self.discardEvent(event);
            return false;
        };
        return true;
    }

    pub fn postDisplay(self: *Core, event: DisplayEvent) bool {
        return self.postEvent(.{ .display = event });
    }

    fn drainEvents(self: *Core) void {
        while (self.events.take(self.io)) |unread| self.discardEvent(unread);
    }

    fn discardEvent(self: *Core, unread: Event) void {
        switch (unread) {
            .reload_ready => |ready| {
                if (ready.outcome == .ready) {
                    if (self.reload) |reload| reload.discard(reload.ctx, ready.outcome.ready.token);
                }
            },
            .ui_reloaded => |reloaded| reloaded.deinit(self.gpa),
            .message => |message| message.deinit(self.gpa),
            .agent_message => |tagged| tagged.message.deinit(self.gpa),
            .posted => |out| out.deinit(self.gpa),
            .display => |disp| disp.deinit(self.gpa),
            .render_progress => |work| work.deinit(self.gpa),
            .progress_rendered => |out| if (out) |value| value.deinit(self.gpa),
            .wake => |given| given.deinit(self.gpa),
            .trigger => |asked| {
                self.gpa.free(asked.agent);
                self.gpa.free(asked.call_id);
                self.gpa.free(asked.name);
            },
            .ui_action_cancel => {},
            .ui_action => |req| {
                self.gpa.free(req.targets);
                self.gpa.free(req.ui);
                self.gpa.free(req.name);
                self.gpa.free(req.args);
            },
            .compact => |asked| {
                self.gpa.free(asked.agent);
                self.gpa.free(asked.instructions);
            },
            .activity => |set| {
                self.gpa.free(set.agent);
                self.gpa.free(set.text);
            },
            .retry => |set| {
                self.gpa.free(set.agent);
                if (set.retry) |retry| retry.deinit(self.gpa);
            },
            .compacting => |set| self.gpa.free(set.agent),
            .dialog_open => |open| open.dialog.deinit(self.gpa),
            .attached => |attached| attached.deinit(self.gpa),
            .ending => |ending| for (ending.prompts.items()) |prompt| prompt.deinit(self.gpa),
            .chosen, .titled, .stop_agent => |agent| self.gpa.free(agent),
            .done,
            .job_safe_wait,
            .run,
            .batch,
            .end,
            .actions_changed,
            .published,
            .resume_run,
            .started,
            .jobs_changed,
            => {},
            .send => |sending| {
                sending.failure = "not sent: jig is stopping";
                sending.answered.set(self.io);
            },
            .operate => |operation| {
                operation.text = "jig is stopping";
                operation.is_error = true;
                operation.answered.set(self.io);
            },
            .spawn => |spawned| {
                spawned.outcome = .stopping;
                spawned.answered.set(self.io);
            },
            .dialog_close, .catalog, .models => {},
            .action_ended, .delivered, .stale, .marked, .worked => {},
            .moved => |id| self.gpa.free(id),
            .disconnected => |closed| closed.forgotten.set(self.io),
            .inspect => |seen| seen.done.set(self.io),
            .list_agents => |snap| snap.done.set(self.io),
        }
    }

    pub fn stop(self: *Core) void {
        // While the loop runs, so that a report on its way can still reach it.
        if (self.loop_task != null) self.jobs.listen(null);
        // The loop takes the queued requests before `stop`.
        self.inbox.close(self.io);
        if (self.loop_task) |*task| {
            self.loop_running.store(false, .release);
            _ = self.postEvent(.end);
            task.await(self.io);
            self.loop_task = null;
        }
        self.events.close(self.io);
        self.drainEvents();
        self.jobs.shutdown();
    }

    pub fn setSocketPath(self: *Core, path: []const u8) std.mem.Allocator.Error!void {
        const copy = if (path.len > 0) try self.gpa.dupe(u8, path) else &.{};
        self.status_lock.lockUncancelable(self.io);
        const old = self.socket_path;
        self.socket_path = @constCast(copy);
        self.status_lock.unlock(self.io);
        if (old.len > 0) self.gpa.free(old);
    }

    pub fn socketPath(self: *Core, gpa: std.mem.Allocator) std.mem.Allocator.Error![]u8 {
        self.status_lock.lockUncancelable(self.io);
        defer self.status_lock.unlock(self.io);
        if (self.socket_path.len == 0) return &.{};
        return gpa.dupe(u8, self.socket_path);
    }

    pub fn journalInfo(self: *Core, agent: []const u8, gpa: std.mem.Allocator) struct { path: []u8, bytes: ?u64 } {
        const dir = self.session_dir orelse return .{ .path = &.{}, .bytes = null };
        var rel_buf: [Journal.id_len + "/agents/".len + 20 + Journal.extension.len]u8 = undefined;
        const rel = if (agent.len == 0 or std.mem.eql(u8, agent, self.id))
            std.mem.print(&rel_buf, "{s}" ++ Journal.extension, .{self.id}) catch
                return .{ .path = &.{}, .bytes = null }
        else
            std.mem.print(&rel_buf, "{s}/agents/{s}" ++ Journal.extension, .{
                self.id,
                protocol.agentNumber(agent),
            }) catch return .{ .path = &.{}, .bytes = null };

        const st = dir.statFile(self.io, rel, .{}) catch return .{ .path = &.{}, .bytes = null };
        var path_buf: [std.fs.max_path_bytes]u8 = undefined;
        const len = dir.realPathFile(self.io, rel, &path_buf) catch return .{ .path = &.{}, .bytes = st.size };
        const full = gpa.dupe(u8, path_buf[0..len]) catch return .{ .path = &.{}, .bytes = st.size };
        return .{ .path = full, .bytes = st.size };
    }

    pub fn deinit(self: *Core) void {
        self.stop();
        while (self.inbox.take(self.io)) |incoming| incoming.deinit(self.gpa);
        self.drainEvents();
        if (self.caller) |caller| if (caller.set_changed) |set| set(caller.ctx, null);
        if (self.currentVars()) |vars| vars.setChanged(null);
        self.owned_vars.deinit();
        owned_mem.deinit(self.gpa, self.attached_uis);
        freeSurfaces(self.gpa, self.initial_surfaces);
        self.root.deinit();
        self.store.deinit();
        self.gpa.free(self.id);
        if (self.socket_path.len > 0) self.gpa.free(self.socket_path);
        for (self.enterable.items) |dir| self.gpa.free(dir);
        self.enterable.deinit(self.gpa);
        std.debug.assert(self.places.items.len == 0);
        self.places.deinit(self.gpa);
        self.gpa.free(self.first_place.cwd);
        self.sessions.deinit(self.gpa);
        self.gpa.free(self.providers);
        owned_mem.deinit(self.gpa, self.own_names);
        if (self.owned_jobs) |owned| {
            owned.deinit();
            self.gpa.destroy(owned);
        }
        self.confirms.deinit(self.gpa);
        self.gpa.destroy(self);
    }

    fn hydrateInitialSurfaces(
        gpa: std.mem.Allocator,
        io: std.Io,
        session_dir: ?std.Io.Dir,
        sid: []const u8,
        loaded: []const Journal.LoadedSurface,
    ) std.mem.Allocator.Error![]const protocol.Surface {
        if (loaded.len == 0) return &.{};
        var out: std.ArrayList(protocol.Surface) = .empty;
        errdefer {
            for (out.items) |item| item.deinit(gpa);
            out.deinit(gpa);
        }
        for (loaded) |item| {
            const hydrated = try Journal.hydrateDisplayParts(gpa, io, session_dir, sid, item.parts);
            if (hydrated.len == 0) {
                tools.content.deinitBody(gpa, hydrated);
                continue;
            }
            errdefer tools.content.deinitBody(gpa, hydrated);
            const id = try gpa.dupe(u8, item.id);
            errdefer gpa.free(id);
            const agent: []const u8 = if (item.agent.len > 0) try gpa.dupe(u8, item.agent) else "";
            errdefer if (agent.len > 0) gpa.free(agent);
            const title: []const u8 = if (item.title.len > 0) try gpa.dupe(u8, item.title) else "";
            errdefer if (title.len > 0) gpa.free(title);
            try out.append(gpa, .{
                .id = id,
                .agent = agent,
                .title = title,
                .parts = hydrated,
                .version = item.version,
                .updated_ms = item.updated_ms,
            });
        }
        return out.toOwnedSlice(gpa);
    }

    fn freeSurfaces(gpa: std.mem.Allocator, list: []const protocol.Surface) void {
        for (list) |item| item.deinit(gpa);
        if (list.len > 0) gpa.free(list);
    }

    pub fn actionsChanged(ctx: *anyopaque) void {
        const self: *Core = @ptrCast(@alignCast(ctx));
        self.events.putUncancelable(self.io, .actions_changed) catch unreachable;
    }

    pub fn published(ctx: *anyopaque) void {
        const self: *Core = @ptrCast(@alignCast(ctx));
        self.events.putUncancelable(self.io, .published) catch unreachable;
    }

    /// Writes pending persisted variable changes to the root session journal.
    pub fn flushPersistedVars(self: *Core) void {
        const vars = self.currentVars() orelse return;
        const journal = self.root.journal orelse return;
        const pending = vars.persistedChanges(self.gpa) catch return;
        defer Vars.PersistedChange.deinitSlice(self.gpa, pending);
        for (pending) |item| {
            // ziglint-ignore: Z026
            journal.setVar(item.name, item.json) catch {};
        }
    }

    /// Returns the actions that `agent` can run now, including extension
    /// actions, allocated in `arena`. Empty for an agent that does not run.
    /// Thread-safe.
    pub fn actionList(
        self: *Core,
        arena: std.mem.Allocator,
        agent: []const u8,
    ) std.mem.Allocator.Error![]const ui_status.Hint {
        return self.actionHints(arena, agent, true);
    }

    /// Returns the core actions that `agent` can run now, excluding
    /// extension actions. Allocated in `arena`. Thread-safe.
    pub fn statusActions(
        self: *Core,
        arena: std.mem.Allocator,
        agent: []const u8,
    ) std.mem.Allocator.Error![]const ui_status.Hint {
        return self.actionHints(arena, agent, false);
    }

    fn actionHints(
        self: *Core,
        arena: std.mem.Allocator,
        agent: []const u8,
        include_custom: bool,
    ) std.mem.Allocator.Error![]const ui_status.Hint {
        self.status_lock.lockUncancelable(self.io);
        defer self.status_lock.unlock(self.io);
        const session = self.sessionWith(agent) orelse return &.{};
        const slice = if (include_custom) session.available else session.available[0..session.core_actions];
        const hints = try arena.alloc(ui_status.Hint, slice.len);
        for (slice, hints) |action, *hint| {
            hint.* = .{
                .name = try arena.dupe(u8, action.name),
                .label = try arena.dupe(u8, action.label),
                .description = try arena.dupe(u8, action.description),
            };
        }
        return hints;
    }

    /// Whether `agent` can run the action `name` now. Takes `status_lock`.
    fn canRun(self: *Core, agent: []const u8, name: []const u8) bool {
        self.status_lock.lockUncancelable(self.io);
        defer self.status_lock.unlock(self.io);
        const session = self.sessionWith(agent) orelse return false;
        for (session.available) |action| {
            if (std.mem.eql(u8, action.name, name)) return true;
        }
        return false;
    }

    /// Runs the action `name` of `agent` soon, from any task. Returns false
    /// when it cannot run now.
    pub fn trigger(self: *Core, agent: []const u8, name: []const u8) bool {
        if (!self.canRun(agent, name)) return false;
        return self.postTrigger(agent, "", name);
    }

    /// A running call and the actions it offers.
    pub const RunningCall = struct {
        id: []const u8,
        /// The name of the tool.
        name: []const u8,
        actions: []const ui_status.Hint,
    };

    /// Returns the running calls of `agent`, in the order they started,
    /// allocated in `arena`. Empty for an agent that does not run.
    /// Thread-safe.
    pub fn callList(
        self: *Core,
        arena: std.mem.Allocator,
        agent: []const u8,
    ) std.mem.Allocator.Error![]const RunningCall {
        self.status_lock.lockUncancelable(self.io);
        defer self.status_lock.unlock(self.io);
        const session = self.sessionWith(agent) orelse return &.{};
        return owned_mem.dupe(arena, session.running_calls);
    }

    /// Runs the action `name` of the running call `call_id` of `agent` soon,
    /// from any task. Returns false when the call does not offer it now.
    pub fn triggerCall(self: *Core, agent: []const u8, call_id: []const u8, name: []const u8) bool {
        if (!self.callOffers(agent, call_id, name)) return false;
        return self.postTrigger(agent, call_id, name);
    }

    fn callOffers(self: *Core, agent: []const u8, call_id: []const u8, name: []const u8) bool {
        self.status_lock.lockUncancelable(self.io);
        defer self.status_lock.unlock(self.io);
        const session = self.sessionWith(agent) orelse return false;
        for (session.running_calls) |call| {
            if (!std.mem.eql(u8, call.id, call_id)) continue;
            for (call.actions) |action| {
                if (std.mem.eql(u8, action.name, name)) return true;
            }
        }
        return false;
    }

    fn postTrigger(self: *Core, agent: []const u8, call_id: []const u8, name: []const u8) bool {
        const owned_agent = self.gpa.dupe(u8, agent) catch return false;
        const owned_call = self.gpa.dupe(u8, call_id) catch {
            self.gpa.free(owned_agent);
            return false;
        };
        const owned_name = self.gpa.dupe(u8, name) catch {
            self.gpa.free(owned_agent);
            self.gpa.free(owned_call);
            return false;
        };
        self.events.putUncancelable(self.io, .{ .trigger = .{
            .agent = owned_agent,
            .call_id = owned_call,
            .name = owned_name,
        } }) catch unreachable;
        return true;
    }

    /// Replaces the attached-UI snapshot used by `runUiAction`. Owned by the loop.
    pub fn setAttachedUis(self: *Core, snapshot: []const AttachedUi) void {
        self.status_lock.lockUncancelable(self.io);
        defer self.status_lock.unlock(self.io);
        owned_mem.deinit(self.gpa, self.attached_uis);
        self.attached_uis = snapshot;
    }

    /// Asks the attached UIs named `ui_name` that declare `action_name` to
    /// run it with optional JSON `args_json`. When `target_serial` is set,
    /// asks only that UI. `handler` receives one result from each UI, or
    /// an error when the UI detaches or the core stops first. Returns null
    /// when the core is not running or no such UI is attached.
    pub fn runUiAction(
        self: *Core,
        target_serial: ?u32,
        ui_name: []const u8,
        action_name: []const u8,
        args_json: []const u8,
        handler: ?UiResultHandler,
    ) ?UiCall {
        if (!self.loop_running.load(.acquire)) return null;
        const targets = self.uiTargets(target_serial, ui_name, action_name) orelse return null;
        const owned_ui = self.gpa.dupe(u8, ui_name) catch {
            self.gpa.free(targets);
            return null;
        };
        const owned_name = self.gpa.dupe(u8, action_name) catch {
            self.gpa.free(targets);
            self.gpa.free(owned_ui);
            return null;
        };
        const owned_args = self.gpa.dupe(u8, args_json) catch {
            self.gpa.free(targets);
            self.gpa.free(owned_ui);
            self.gpa.free(owned_name);
            return null;
        };
        const id = self.next_ui_call.fetchAdd(1, .monotonic);
        self.events.putUncancelable(self.io, .{ .ui_action = .{
            .call = id,
            .targets = targets,
            .ui = owned_ui,
            .name = owned_name,
            .args = owned_args,
            .handler = handler,
        } }) catch unreachable;
        return .{ .id = id, .targets = @intCast(targets.len) };
    }

    /// The serials of the attached UIs that `runUiAction` asks, or null
    /// when there are none.
    fn uiTargets(self: *Core, target_serial: ?u32, ui_name: []const u8, action_name: []const u8) ?[]const u32 {
        self.status_lock.lockUncancelable(self.io);
        defer self.status_lock.unlock(self.io);
        var targets: std.ArrayList(u32) = .empty;
        for (self.attached_uis) |ui| {
            if (target_serial) |wanted| if (ui.serial != wanted) continue;
            if (!std.mem.eql(u8, ui.name, ui_name) or !ui.hasAction(action_name)) continue;
            targets.append(self.gpa, ui.serial) catch {
                targets.deinit(self.gpa);
                return null;
            };
        }
        if (targets.items.len == 0) return null;
        return targets.toOwnedSlice(self.gpa) catch {
            targets.deinit(self.gpa);
            return null;
        };
    }

    /// Ends the UI action call `id` from any task. Its UIs get
    /// `action_cancel`, and its handler receives nothing more.
    pub fn cancelUiAction(self: *Core, id: u32) void {
        self.events.putUncancelable(self.io, .{ .ui_action_cancel = id }) catch unreachable;
    }

    /// Returns the attached UIs, allocated in `arena`. Thread-safe.
    pub fn uiList(self: *Core, arena: std.mem.Allocator) std.mem.Allocator.Error![]const AttachedUi {
        self.status_lock.lockUncancelable(self.io);
        defer self.status_lock.unlock(self.io);
        return owned_mem.dupe(arena, self.attached_uis);
    }

    /// Schedules a compaction of `agent` with optional `instructions`.
    /// Returns false when the core is not running, `agent` is unknown, or
    /// compaction cannot run right now (busy or no usable model).
    pub fn compactAgent(self: *Core, agent: []const u8, instructions: []const u8) bool {
        if (!self.loop_running.load(.acquire)) return false;
        if (!self.canRun(agent, actions.compact.name)) return false;
        const owned_agent = self.gpa.dupe(u8, agent) catch return false;
        const owned_instructions = self.gpa.dupe(u8, instructions) catch {
            self.gpa.free(owned_agent);
            return false;
        };
        self.events.putUncancelable(self.io, .{ .compact = .{
            .agent = owned_agent,
            .instructions = owned_instructions,
        } }) catch unreachable;
        return true;
    }

    /// Opens a dialog and returns its id. Callable from any task. Copies
    /// `dialog` (ignoring its id). A dialog with no activity shows "Waiting
    /// for input". `handler` receives one reply or cancel, or an immediate
    /// cancel if no UI is attached or the core is stopping.
    pub fn openDialog(self: *Core, dialog: dialogs.Dialog, handler: DialogHandler) std.mem.Allocator.Error!u32 {
        const id = self.next_dialog.fetchAdd(1, .monotonic);
        try self.openDialogAs(id, dialog, handler);
        return id;
    }

    fn openDialogAs(
        self: *Core,
        id: u32,
        dialog: dialogs.Dialog,
        handler: DialogHandler,
    ) std.mem.Allocator.Error!void {
        var shown = dialog;
        if (shown.activity.len == 0) shown.activity = "Waiting for input";
        var copy = try shown.dupe(self.gpa);
        copy.id = id;
        const open: Event = .{ .dialog_open = .{ .dialog = copy, .handler = handler } };
        self.events.putUncancelable(self.io, open) catch unreachable;
    }

    /// Whether the loop handles the reply of a dialog itself, at once.
    pub fn native(handler: DialogHandler) bool {
        return handler.deliver == confirmReply;
    }

    /// Shows a confirmation dialog for `question` from the agent `agent`
    /// and waits for the answer. The agent shows `activity` while it waits.
    /// Callable from any task outside the core's own tasks. Returns false on
    /// rejection, on cancel or if a latch in `ends` is set first.
    pub fn confirm(
        self: *Core,
        agent: []const u8,
        question: []const u8,
        activity: []const u8,
        ends: []const *const Latch,
    ) bool {
        const options: []const dialogs.Option = &.{ .{ .label = "Yes" }, .{ .label = "No" } };
        return self.ask(agent, question, activity, options, 1, ends) == 0;
    }

    /// Shows `question` with `options`, `selected` chosen at first, and
    /// waits for a choice, as `confirm` does. Returns the index of the
    /// chosen option, or null when none is.
    pub fn ask(
        self: *Core,
        agent: []const u8,
        question: []const u8,
        activity: []const u8,
        options: []const dialogs.Option,
        selected: u32,
        ends: []const *const Latch,
    ) ?u32 {
        const block = ui_content.Block.init(self.gpa, &.{.{ .text = question }}) catch return null;
        defer block.deinit(self.gpa);
        const id = self.next_dialog.fetchAdd(1, .monotonic);
        var waiter: Pending(u32, ?u32).Waiter = .{};
        self.confirms.put(self.gpa, self.io, id, &waiter) catch return null;
        defer _ = self.confirms.remove(self.io, id, &waiter);
        const dialog: dialogs.Dialog = .{ .id = id, .agent = agent, .activity = activity, .questions = &.{.{
            .text = block,
            .options = options,
            .selected = &.{selected},
        }} };
        self.openDialogAs(id, dialog, .{ .ctx = self, .deliver = confirmReply }) catch return null;
        const result = self.confirms.wait(self.io, id, &waiter, ends);
        // An end overrides a concurrent answer.
        if (result.canceled or result.ended) {
            if (result.canceled) self.io.recancel();
            self.closeDialog(id);
            return null;
        }
        const index = (result.value orelse return null) orelse return null;
        return if (index < options.len) index else null;
    }

    pub fn confirmReply(ctx: *anyopaque, reply: dialogs.Reply, ended: dialogs.Ended) error{OutOfMemory}!void {
        const self: *Core = @ptrCast(@alignCast(ctx));
        defer ended.call();
        const index: ?u32 = if (reply.answer.first()) |choice| choice.index else null;
        _ = self.confirms.complete(self.io, reply.id, index);
    }

    pub fn endedAction(self: *Core) dialogs.Ended {
        return .{ .ctx = self, .run = postActionEnded };
    }

    fn postActionEnded(ctx: *anyopaque) void {
        const self: *Core = @ptrCast(@alignCast(ctx));
        self.events.putUncancelable(self.io, .action_ended) catch unreachable;
    }

    pub fn endedDelivery(self: *Core) dialogs.Ended {
        return .{ .ctx = self, .run = postDelivered };
    }

    fn postDelivered(ctx: *anyopaque) void {
        const self: *Core = @ptrCast(@alignCast(ctx));
        self.events.putUncancelable(self.io, .delivered) catch unreachable;
    }

    /// Closes the dialog `id`, from any task. Its handler receives nothing more.
    pub fn closeDialog(self: *Core, id: u32) void {
        self.events.putUncancelable(self.io, .{ .dialog_close = id }) catch unreachable;
    }

    /// Runs the ui_attach hooks of `attach` and sends the loop what they
    /// made. Runs on a worker task that the loop started.
    pub fn attachWorker(self: *Core, attach: Attach) void {
        defer attach.deinit(self.gpa);
        const attached = self.hookAttach(attach);
        self.events.putUncancelable(self.io, .{ .attached = attached }) catch unreachable;
    }

    fn hookAttach(self: *Core, attach: Attach) Attached {
        const seq = attach.seq;
        const name = attach.name;
        const arena = self.gpa.create(std.heap.ArenaAllocator) catch return .{ .seq = seq, .arena = null };
        arena.* = .init(self.gpa);
        var notes: Notes = .{ .arena = arena.allocator() };
        const changed = self.currentRegistry().uiAttach(
            notes.arena,
            .{ .name = name, .options_json = attach.options },
            notes.notify(),
        );
        const options = changed.options_json;
        const unknown = ui_options.unknown(notes.arena, attach.options, options, attach.option_maps) catch &.{};
        for (unknown) |path| notes.add(
            .err,
            notes.arena.print("the UI {s} has no option {s}", .{ name, path }) catch continue,
        );
        return .{
            .seq = seq,
            .arena = arena,
            .name = notes.arena.dupe(u8, name) catch "",
            .options = notes.arena.dupe(u8, options) catch "",
            .actions = actions.dupeUiActions(notes.arena, attach.actions) catch &.{},
            .notes = notes.list.items,
        };
    }

    fn post(ctx: *anyopaque, message: protocol.Message) bool {
        const self: *Core = @ptrCast(@alignCast(ctx));
        self.events.putUncancelable(self.io, .{ .message = message }) catch unreachable;
        return true;
    }

    pub fn send(self: *Core, message: protocol.Message) void {
        if (!self.out.send(message)) {
            message.deinit(self.gpa);
        }
    }

    pub fn sendNotice(self: *Core, kind: Notice.Kind, text: []const u8) void {
        const notice = Notice.initPlain(self.gpa, kind, text) catch return;
        self.send(.{ .notice = notice });
    }

    pub fn sendNoticeBundle(
        self: *Core,
        kind: Notice.Kind,
        content_bundle: tools.content.Bundle,
        alert: ?tools.Notify.Alert,
    ) void {
        const copy = content_bundle.dupe(self.gpa) catch return;
        const alert_copy = dupeAlert(self.gpa, alert) catch {
            copy.deinit(self.gpa);
            return;
        };
        self.send(.{ .notice = .{ .kind = kind, .content = copy, .alert = alert_copy } });
    }

    /// Resumes interrupted or paused runs after startup completes.
    pub fn resumeRun(self: *Core, resume_root: bool) void {
        // ziglint-ignore: Z026
        self.events.put(self.io, .{ .resume_run = resume_root }) catch {};
    }

    pub fn prepareReload(self: *Core, reply: Loop.Reply) void {
        const reload = self.reload orelse {
            self.events.putUncancelable(self.io, .{ .reload_ready = .{
                .reply = reply,
                .outcome = .needs_exec,
            } }) catch unreachable;
            return;
        };
        const prepared = reload.prepare(reload.ctx) catch {
            self.events.putUncancelable(self.io, .{ .reload_ready = .{
                .reply = reply,
                .outcome = .needs_exec,
            } }) catch unreachable;
            return;
        };
        self.events.putUncancelable(self.io, .{ .reload_ready = .{
            .reply = reply,
            .outcome = switch (prepared) {
                .needs_exec => .needs_exec,
                .ready => |ready| .{ .ready = ready },
            },
        } }) catch unreachable;
    }

    pub fn runUiReload(self: *Core, work: *UiReload) void {
        defer work.deinit(self.gpa);
        const result = self.buildUiReload(work) catch UiReloaded{
            .serial = work.serial,
            .options = &.{},
        };
        self.events.putUncancelable(self.io, .{ .ui_reloaded = result }) catch unreachable;
    }

    fn buildUiReload(self: *Core, work: *const UiReload) std.mem.Allocator.Error!UiReloaded {
        var arena_state = std.heap.ArenaAllocator.init(self.gpa);
        defer arena_state.deinit();
        var notes: Notes = .{ .arena = arena_state.allocator() };
        const changed = self.currentRegistry().uiAttach(
            notes.arena,
            .{ .name = work.name, .options_json = work.options },
            notes.notify(),
        );
        const unknown = ui_options.unknown(
            notes.arena,
            work.options,
            changed.options_json,
            work.option_maps,
        ) catch &.{};
        for (unknown) |path| notes.add(
            .err,
            notes.arena.print("the UI {s} has no option {s}", .{ work.name, path }) catch continue,
        );
        const options = try self.gpa.dupe(u8, changed.options_json);
        errdefer self.gpa.free(options);
        const copied_notes = try self.gpa.alloc(Notice, notes.list.items.len);
        var copied: usize = 0;
        errdefer {
            for (copied_notes[0..copied]) |done| done.content.deinit(self.gpa);
            self.gpa.free(copied_notes);
        }
        for (notes.list.items, copied_notes) |item, *dst| {
            dst.* = .{ .kind = item.kind, .content = try item.content.dupe(self.gpa) };
            copied += 1;
        }
        return .{ .serial = work.serial, .options = options, .notices = copied_notes };
    }

    /// Shows the output of a running call, on any task. The tool never waits
    /// for the loop: output that finds the queue full is dropped.
    pub fn postProgress(
        self: *Core,
        agent: []const u8,
        job_id: ?u32,
        seq: u64,
        call_id: []const u8,
        tool: []const u8,
        summary: []const u8,
        text: []const u8,
    ) void {
        if (call_id.len == 0) return;
        const clean = std.mem.trim(u8, std.mem.sliceTo(text, '\n'), " \t\r");
        if (self.currentRegistry().hasRenderProgress(tool)) {
            const owner = self.gpa.dupe(u8, agent) catch return;
            errdefer self.gpa.free(owner);
            const cid = self.gpa.dupe(u8, call_id) catch return;
            errdefer self.gpa.free(cid);
            const tool_copy = self.gpa.dupe(u8, tool) catch return;
            errdefer self.gpa.free(tool_copy);
            const summary_copy = self.gpa.print("{f}", .{std.unicode.fmtUtf8(summary)}) catch return;
            errdefer self.gpa.free(summary_copy);
            const text_copy = self.gpa.print("{f}", .{std.unicode.fmtUtf8(clean)}) catch return;
            const work: RenderProgress = .{
                .agent = owner,
                .job_id = job_id,
                .seq = seq,
                .call_id = cid,
                .tool = tool_copy,
                .summary = summary_copy,
                .text = text_copy,
            };
            self.events.put(self.io, .{ .render_progress = work }) catch work.deinit(self.gpa);
            return;
        }
        const owner = self.gpa.dupe(u8, agent) catch return;
        const cid = self.gpa.dupe(u8, call_id) catch return self.gpa.free(owner);
        const copy = self.gpa.print("{f}", .{std.unicode.fmtUtf8(clean)}) catch {
            self.gpa.free(cid);
            return self.gpa.free(owner);
        };
        const posted: JobOutput = .{
            .agent = owner,
            .message = .{ .tool_progress = .{ .call_id = cid, .text = copy } },
        };
        self.events.put(self.io, .{ .posted = posted }) catch posted.deinit(self.gpa);
    }

    pub fn renderProgressWorker(self: *Core, work: RenderProgress) void {
        defer work.deinit(self.gpa);
        var arena_state = std.heap.ArenaAllocator.init(self.gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const cwd = (self.cwdOf(work.agent, arena) catch null) orelse (self.rootCwd(arena) catch "");
        const render_ctx: tools.RenderContext = .{
            .cwd = cwd,
            .session = if (self.recorded()) self.id else null,
            .tools = .{ .registry = self.currentRegistry() },
        };
        const block: protocol.Block = blk: {
            const shown = self.currentRegistry().renderProgress(arena, render_ctx, work.tool, .{
                .summary = work.summary,
                .progress = work.text,
            }) catch null;
            if (shown) |spans| {
                break :blk protocol.Block.init(self.gpa, spans) catch .{};
            }
            break :blk .{};
        };
        if (work.job_id) |jid| self.jobs.setDisplay(jid, work.seq, block);
        const owner = self.gpa.dupe(u8, work.agent) catch {
            block.deinit(self.gpa);
            self.events.putUncancelable(self.io, .{ .progress_rendered = null }) catch unreachable;
            return;
        };
        const cid = self.gpa.dupe(u8, work.call_id) catch {
            self.gpa.free(owner);
            block.deinit(self.gpa);
            self.events.putUncancelable(self.io, .{ .progress_rendered = null }) catch unreachable;
            return;
        };
        const text_copy = self.gpa.dupe(u8, work.text) catch {
            self.gpa.free(owner);
            self.gpa.free(cid);
            block.deinit(self.gpa);
            self.events.putUncancelable(self.io, .{ .progress_rendered = null }) catch unreachable;
            return;
        };
        self.events.putUncancelable(self.io, .{ .progress_rendered = .{
            .agent = owner,
            .message = .{ .tool_progress = .{ .call_id = cid, .text = text_copy, .display = block } },
        } }) catch unreachable;
    }

    /// Shows the live output of the call `call_id` of the agent `agent`
    /// from any task. Drops it when the loop is behind.
    pub fn postOutput(self: *Core, agent: []const u8, call_id: []const u8, text: []const u8) void {
        const owner = self.gpa.dupe(u8, agent) catch return;
        const id = self.gpa.dupe(u8, call_id) catch return self.gpa.free(owner);
        const copy = if (std.unicode.utf8ValidateSlice(text))
            self.gpa.dupe(u8, text) catch {
                self.gpa.free(id);
                return self.gpa.free(owner);
            }
        else
            self.gpa.print("{f}", .{std.unicode.fmtUtf8(text)}) catch {
                self.gpa.free(id);
                return self.gpa.free(owner);
            };
        const posted: JobOutput = .{ .agent = owner, .message = .{ .tool_output = .{ .call_id = id, .text = copy } } };
        self.events.tryPut(self.io, .{ .posted = posted }) catch posted.deinit(self.gpa);
    }

    /// Sends `message` to the subscribers of the agent `agent`, from any
    /// task. Takes ownership of `message`.
    fn postTo(self: *Core, agent: []const u8, message: protocol.Message) void {
        const owner = self.gpa.dupe(u8, agent) catch return message.deinit(self.gpa);
        const posted: JobOutput = .{ .agent = owner, .message = message };
        self.events.putUncancelable(self.io, .{ .posted = posted }) catch unreachable;
    }

    pub fn postNotice(self: *Core, agent: []const u8, kind: Notice.Kind, text: []const u8) void {
        const notice = Notice.initPlain(self.gpa, kind, text) catch return;
        self.postTo(agent, .{ .notice = notice });
    }

    pub fn postNoticeBundle(
        self: *Core,
        agent: []const u8,
        kind: Notice.Kind,
        content_bundle: tools.content.Bundle,
        alert: ?tools.Notify.Alert,
    ) void {
        const copy = content_bundle.dupe(self.gpa) catch return;
        const alert_copy = dupeAlert(self.gpa, alert) catch {
            copy.deinit(self.gpa);
            return;
        };
        self.postTo(agent, .{ .notice = .{ .kind = kind, .content = copy, .alert = alert_copy } });
    }

    fn dupeAlert(gpa: std.mem.Allocator, alert: ?tools.Notify.Alert) std.mem.Allocator.Error!?Notice.Alert {
        const raw = alert orelse return null;
        const body = try gpa.dupe(u8, raw.body);
        errdefer gpa.free(body);
        const title = if (raw.title) |t| try gpa.dupe(u8, t) else null;
        return .{ .title = title, .body = body };
    }

    /// Sets the text of the activity of the run of the agent `agent`, on
    /// any task.
    pub fn setActivity(self: *Core, agent: []const u8, text: []const u8) void {
        const id = self.gpa.dupe(u8, agent) catch return;
        const copy = self.gpa.dupe(u8, text) catch return self.gpa.free(id);
        self.events.put(self.io, .{ .activity = .{ .agent = id, .text = copy } }) catch {
            self.gpa.free(id);
            self.gpa.free(copy);
        };
    }

    /// Sets or clears the retry state of the agent `agent`.
    pub fn setRetry(self: *Core, agent: []const u8, retry: ?protocol.Retry) void {
        const id = self.gpa.dupe(u8, agent) catch return;
        const owned: ?protocol.Retry = if (retry) |value| .{
            .attempt = value.attempt,
            .max_attempts = value.max_attempts,
            .next_attempt_ms = value.next_attempt_ms,
            .reason = self.gpa.dupe(u8, value.reason) catch return self.gpa.free(id),
            .compaction = value.compaction,
        } else null;
        self.events.put(self.io, .{ .retry = .{ .agent = id, .retry = owned } }) catch {
            self.gpa.free(id);
            if (owned) |kept| kept.deinit(self.gpa);
        };
    }

    pub fn setCompacting(self: *Core, agent: []const u8, now: bool) void {
        const id = self.gpa.dupe(u8, agent) catch return;
        self.events.put(self.io, .{ .compacting = .{ .agent = id, .now = now } }) catch self.gpa.free(id);
    }

    /// Takes a line for the user about the whole session, such as from
    /// loading an extension, on any task. The root's subscribers see it.
    pub fn notifier(self: *Core) tools.Notify {
        return .{ .ctx = self, .send = noteError, .send_bundle = noteBundle };
    }

    fn noteError(ctx: *anyopaque, level: tools.Notify.Level, text: []const u8) void {
        const self: *Core = @ptrCast(@alignCast(ctx));
        self.sendNotice(noticeKind(level), text);
    }

    fn noteBundle(
        ctx: *anyopaque,
        level: tools.Notify.Level,
        content_bundle: tools.content.Bundle,
        alert: ?tools.Notify.Alert,
    ) void {
        const self: *Core = @ptrCast(@alignCast(ctx));
        self.sendNoticeBundle(noticeKind(level), content_bundle, alert);
    }

    fn noticeKind(level: tools.Notify.Level) Notice.Kind {
        return switch (level) {
            .info => .info,
            .warning => .warning,
            .err => .err,
        };
    }

    pub const ContextSize = struct { tokens: u64, window: u32 };

    pub const Last = struct {
        /// `provider/name`, which the core owns.
        model: []const u8,
        request: provider.Usage,
        /// The context size of the agent and its model's window.
        context_tokens: u64,
        context_window: u32,
    };

    /// Returns read-only metadata for all non-pending models configured on this core.
    /// Safe from any task.
    pub fn listModels(self: *Core, arena: std.mem.Allocator) std.mem.Allocator.Error![]const models.Info {
        self.status_lock.lockUncancelable(self.io);
        defer self.status_lock.unlock(self.io);
        var list: std.ArrayList(models.Info) = .empty;
        for (self.models, 0..) |entry, idx| {
            if (entry.pending) continue;
            var supported: std.EnumArray(protocol.Level, bool) = .initFill(false);
            for (std.meta.tags(protocol.Level)) |level| {
                supported.set(level, entry.levels.get(level) != null);
            }
            try list.append(arena, .{
                .name = try arena.dupe(u8, entry.name),
                .provider = try arena.dupe(u8, entry.provider),
                .full_name = try arena.dupe(u8, self.full_names[idx]),
                .context_window = entry.context_window,
                .max_output = entry.max_output,
                .images = entry.images,
                .levels = supported,
                .cost = entry.cost,
            });
        }
        return list.items;
    }

    /// Returns a read-only snapshot of all agents in the session tree. Safe from any task.
    pub fn listAgents(
        self: *Core,
        arena: std.mem.Allocator,
    ) std.mem.Allocator.Error![]const tools.lua.AgentSummary {
        if (self.loop_running.load(.acquire)) {
            var snap: AgentsSnapshot = .{ .arena = arena };
            if (self.postEvent(.{ .list_agents = &snap })) {
                snap.done.waitUncancelable(self.io);
                if (snap.oom) return error.OutOfMemory;
                return snap.items;
            }
        }
        self.status_lock.lockUncancelable(self.io);
        defer self.status_lock.unlock(self.io);
        var items: std.ArrayList(tools.lua.AgentSummary) = .empty;
        for (self.sessions.items) |session| {
            const meta = try self.snapshotMetadataLocked(arena, session);
            const parent_num: ?u32 = if (meta.parent) |p| blk: {
                if (std.mem.findScalarLast(u8, p, '/')) |slash| {
                    break :blk std.fmt.parseInt(u32, p[slash + 1 ..], 10) catch 0;
                }
                break :blk 0;
            } else null;
            try items.append(arena, .{
                .number = session.number,
                .id = try arena.dupe(u8, session.id),
                .parent = parent_num,
                .name = if (session.agent) |def| try arena.dupe(u8, def.name) else "default",
                .title = try arena.dupe(u8, session.title),
                .state = "quiescent",
                .model = meta.model,
                .thinking = meta.thinking,
                .cwd = try arena.dupe(u8, session.place.cwd),
                .running_jobs = @intCast(self.jobs.runningFor(session.id)),
            });
        }
        return items.items;
    }

    /// Returns read-only metadata for agent definitions available to `agent_id`. Safe from any task.
    pub fn listAgentDefinitions(
        self: *Core,
        arena: std.mem.Allocator,
        agent_id: []const u8,
    ) std.mem.Allocator.Error![]const tools.lua.AgentDefInfo {
        self.status_lock.lockUncancelable(self.io);
        defer self.status_lock.unlock(self.io);
        const session = self.sessionWith(agent_id) orelse &self.root;
        var items: std.ArrayList(tools.lua.AgentDefInfo) = .empty;
        const defs: []const agents.Definition = if (session.place.agents) |a| a.definitions else &.{};
        for (defs) |def| {
            const tool_names: ?[]const []const u8 = if (def.tools) |names| blk: {
                const copy = try arena.alloc([]const u8, names.len);
                for (names, 0..) |name, i| copy[i] = try arena.dupe(u8, name);
                break :blk copy;
            } else null;
            try items.append(arena, .{
                .name = try arena.dupe(u8, def.name),
                .description = try arena.dupe(u8, def.description),
                .model = if (def.model) |m| try arena.dupe(u8, m) else null,
                .thinking = if (def.thinking) |lvl| @tagName(lvl) else null,
                .tools = tool_names,
            });
        }
        return items.items;
    }

    /// Capabilities that `Core` exposes to the sandboxed `lua` tool.
    pub fn luaRuntime(self: *Core) tools.lua.Runtime {
        return .{
            .ctx = self,
            .store = &self.store,
            .model_text = luaModelText,
            .model_list = luaModelList,
            .agents_list = luaAgentsList,
            .agents_defs = luaAgentsDefs,
            .read_history = luaReadHistory,
            .fill_usage = luaFillUsage,
            .send = luaSend,
            .vars_get = luaVarsGet,
            .vars_set = luaVarsSet,
            .vars_list = luaVarsList,
        };
    }

    fn luaVarsGet(ctx: *anyopaque, arena: std.mem.Allocator, name: []const u8) std.mem.Allocator.Error!?[]u8 {
        const self: *Core = @ptrCast(@alignCast(ctx));
        const vars = self.currentVars() orelse return null;
        return vars.get(arena, name);
    }

    fn luaVarsSet(
        ctx: *anyopaque,
        name: []const u8,
        json: ?[]const u8,
        persist: bool,
    ) std.mem.Allocator.Error!void {
        const self: *Core = @ptrCast(@alignCast(ctx));
        const vars = self.currentVars() orelse return;
        try vars.set(name, json, persist);
    }

    fn luaVarsList(ctx: *anyopaque, arena: std.mem.Allocator) std.mem.Allocator.Error![]u8 {
        const self: *Core = @ptrCast(@alignCast(ctx));
        const vars = self.currentVars() orelse return arena.alloc(u8, 0);
        return vars.snapshot(arena);
    }

    fn luaSend(
        ctx: *anyopaque,
        arena: std.mem.Allocator,
        agent: []const u8,
        to: []const u32,
        payload: tools.lua.SendPayload,
        interrupt: bool,
        allow_self: bool,
    ) tools.Result {
        const self: *Core = @ptrCast(@alignCast(ctx));
        const caller: ?[]const u8 = if (agent.len > 0) agent else self.id;
        const mapped: Sending.Payload = switch (payload) {
            .text => |t| .{ .text = t },
            .event => |ev| .{ .event = .{
                .source = ev.source,
                .text = ev.text,
                .run_if_idle = ev.run_if_idle,
                .visible = ev.visible,
            } },
        };
        return self.sendPayloadFrom(arena, caller, to, mapped, interrupt, allow_self);
    }

    fn luaModelText(
        ctx: *anyopaque,
        arena: std.mem.Allocator,
        req: provider.ChatRequest,
    ) provider.ChatOutcome {
        const self: *Core = @ptrCast(@alignCast(ctx));
        return self.chat(arena, req);
    }

    fn luaModelList(
        ctx: *anyopaque,
        arena: std.mem.Allocator,
    ) std.mem.Allocator.Error![]const models.Info {
        const self: *Core = @ptrCast(@alignCast(ctx));
        return self.listModels(arena);
    }

    fn luaAgentsList(
        ctx: *anyopaque,
        arena: std.mem.Allocator,
    ) std.mem.Allocator.Error![]const tools.lua.AgentSummary {
        const self: *Core = @ptrCast(@alignCast(ctx));
        return self.listAgents(arena);
    }

    fn luaAgentsDefs(
        ctx: *anyopaque,
        arena: std.mem.Allocator,
        agent_id: []const u8,
    ) std.mem.Allocator.Error![]const tools.lua.AgentDefInfo {
        const self: *Core = @ptrCast(@alignCast(ctx));
        return self.listAgentDefinitions(arena, agent_id);
    }

    fn luaReadHistory(
        ctx: *anyopaque,
        arena: std.mem.Allocator,
        agent: []const u8,
        at: ?u32,
        context: bool,
    ) tools.lua.HistoryError!?[]const Journal.Snapshot {
        const self: *Core = @ptrCast(@alignCast(ctx));
        return self.readHistory(arena, agent, at, context);
    }

    fn luaFillUsage(
        ctx: *anyopaque,
        arena: std.mem.Allocator,
        agent: []const u8,
        status: *ui_status.Status,
    ) std.mem.Allocator.Error!bool {
        const self: *Core = @ptrCast(@alignCast(ctx));
        return self.fillAgentUsage(arena, agent, status);
    }

    /// Starts the child agents that `agent__spawn` asks for and delivers
    /// the messages that `agent__message` sends.
    pub fn spawner(self: *Core) tools.agent.Spawner {
        return .{ .ctx = self, .run = spawn, .send = sendMessage, .interrupt = interruptFor };
    }

    fn interruptFor(ctx: *anyopaque, tool_ctx: tools.Context, arena: std.mem.Allocator, number: u32) tools.Result {
        const self: *Core = @ptrCast(@alignCast(ctx));
        return self.interruptFrom(arena, tool_ctx.metadata.agent_id orelse self.id, number, null);
    }

    /// The work that an owner gave one of the agents below it. The loop
    /// keeps it until the recipient is quiescent, then completes it. The
    /// owner's job or blocking call waits for it.
    pub const Work = struct {
        core: *Core,
        owner: []const u8,
        agent_id: []const u8,
        label: []const u8 = "",
        call_id: []const u8 = "",
        job_id: std.atomic.Value(u32) = .init(0),
        /// Set once `job_id` is final. A job id of 0 means no job tracks it.
        job_known: std.Io.Event = .unset,
        /// Whether a later message from the owner joins it. False for a wait.
        joinable: bool = true,
        lock: std.Io.Mutex = .init,
        refs: u32 = 1,
        done: Latch = .{},
        status: Jobs.Status = .completed,
        header: []const u8 = "",
        reply: []const u8 = "",
        body: tools.content.Body = &.{},

        pub fn create(core: *Core, owner: []const u8, agent_id: []const u8) std.mem.Allocator.Error!*Work {
            const self = try core.gpa.create(Work);
            errdefer core.gpa.destroy(self);
            const owner_copy = try core.gpa.dupe(u8, owner);
            errdefer core.gpa.free(owner_copy);
            self.* = .{
                .core = core,
                .owner = owner_copy,
                .agent_id = try core.gpa.dupe(u8, agent_id),
            };
            return self;
        }

        pub fn retain(self: *Work) void {
            const io = self.core.io;
            self.lock.lockUncancelable(io);
            defer self.lock.unlock(io);
            std.debug.assert(self.refs > 0);
            self.refs += 1;
        }

        /// Stores the job label and call id for persistence across restart.
        /// Must be called before `setJob`.
        pub fn setMeta(self: *Work, label: []const u8, call_id: []const u8) void {
            const gpa = self.core.gpa;
            if (self.label.len > 0) {
                gpa.free(self.label);
                self.label = "";
            }
            if (self.call_id.len > 0) {
                gpa.free(self.call_id);
                self.call_id = "";
            }
            if (label.len > 0) self.label = gpa.dupe(u8, label) catch "";
            if (call_id.len > 0) self.call_id = gpa.dupe(u8, call_id) catch "";
        }

        /// Sets the job that tracks the work, or 0 for none.
        pub fn setJob(self: *Work, id: u32) void {
            self.job_id.store(id, .release);
            self.job_known.set(self.core.io);
        }

        pub fn jobId(self: *Work) u32 {
            self.job_known.waitUncancelable(self.core.io);
            return self.job_id.load(.acquire);
        }

        pub fn complete(
            self: *Work,
            status: Jobs.Status,
            header: []const u8,
            reply: []const u8,
        ) void {
            std.debug.assert(!self.done.isSet());
            const core = self.core;
            self.status = status;
            self.header = header;
            self.reply = reply;
            self.done.set(core.io);
            self.release();
        }

        pub fn release(self: *Work) void {
            const core = self.core;
            self.lock.lockUncancelable(core.io);
            std.debug.assert(self.refs > 0);
            self.refs -= 1;
            const last = self.refs == 0;
            self.lock.unlock(core.io);
            if (!last) return;
            core.gpa.free(self.owner);
            core.gpa.free(self.agent_id);
            if (self.label.len > 0) core.gpa.free(self.label);
            if (self.call_id.len > 0) core.gpa.free(self.call_id);
            if (self.header.len > 0) core.gpa.free(self.header);
            if (self.reply.len > 0) core.gpa.free(self.reply);
            tools.content.deinitBody(core.gpa, self.body);
            core.gpa.destroy(self);
        }

        /// Blocks until the work completes. If `abort` is set first, stops
        /// the recipient and waits for it to wind down.
        pub fn wait(self: *Work, abort: *Latch) void {
            const io = self.core.io;
            var wake: std.Io.Event = .unset;
            var on_done: Latch.Listener = .{ .event = &wake };
            var on_abort: Latch.Listener = .{ .event = &wake };
            self.done.listen(io, &on_done);
            defer self.done.unlisten(io, &on_done);
            abort.listen(io, &on_abort);
            defer abort.unlisten(io, &on_abort);

            var interrupted = false;
            while (!self.done.isSet()) {
                if (!interrupted and abort.isSet()) {
                    interrupted = true;
                    self.core.stopAgent(self.agent_id);
                }
                wake.waitUncancelable(io);
                wake.reset();
            }
        }

        /// Blocks until the work completes or `abort`/`cancel` is set. True when
        /// it completed.
        pub fn waitDone(self: *Work, abort: *const Latch, cancel: ?*const Latch) bool {
            const io = self.core.io;
            var wake: std.Io.Event = .unset;
            var on_done: Latch.Listener = .{ .event = &wake };
            var on_abort: Latch.Listener = .{ .event = &wake };
            var on_cancel: Latch.Listener = .{ .event = &wake };
            self.done.listen(io, &on_done);
            defer self.done.unlisten(io, &on_done);
            abort.listen(io, &on_abort);
            defer abort.unlisten(io, &on_abort);
            if (cancel) |c_latch| c_latch.listen(io, &on_cancel);
            defer if (cancel) |c_latch| c_latch.unlisten(io, &on_cancel);
            while (!self.done.isSet() and !abort.isSet() and !(if (cancel) |c_latch| c_latch.isSet() else false)) {
                wake.waitUncancelable(io);
                wake.reset();
            }
            return self.done.isSet();
        }

        /// The job that tracks the work, for `Jobs.startTask`.
        pub fn task(self: *Work, label: []const u8, call_id: []const u8) Jobs.Task {
            return self.taskWithId(null, label, call_id);
        }

        /// The job that tracks the work, preserving `id` when non-null.
        pub fn taskWithId(self: *Work, id: ?u32, label: []const u8, call_id: []const u8) Jobs.Task {
            return .{
                .id = id,
                .agent_tracker = true,
                .tool = tools.agent.tool_name,
                .label = label,
                .call_id = call_id,
                .started = std.Io.Clock.awake.now(self.core.io),
                .state = self,
                .run = runJob,
                .deinit = deinitJob,
            };
        }

        fn runJob(handle: Jobs.Handle, raw: *anyopaque) Jobs.Outcome {
            const self: *Work = @ptrCast(@alignCast(raw));
            self.wait(handle.abort());
            if (self.status == .completed and self.reply.len > 0) {
                var body_arena: std.heap.ArenaAllocator = .init(self.core.gpa);
                defer body_arena.deinit();
                if (tools.content.markdownBody(body_arena.allocator(), self.reply)) |md_body| {
                    self.body = tools.content.dupeBody(self.core.gpa, md_body) catch &.{};
                } else |_| {}
            }
            return .{
                .status = self.status,
                .text = self.reply,
                .body = self.body,
                .event_header = if (self.header.len > 0) self.header else null,
            };
        }

        fn deinitJob(_: std.mem.Allocator, _: std.Io, raw: *anyopaque) void {
            const self: *Work = @ptrCast(@alignCast(raw));
            self.release();
        }
    };

    pub const Spawned = struct {
        agent: []const u8,
        number: u32,
        job: ?u32,
    };

    pub const SpawnResult = union(enum) {
        ok: Spawned,
        err: []const u8,
    };

    const ChildSession = union(enum) {
        ok: *Session,
        err: []const u8,
    };

    const ChildSessionOptions = struct {
        caller_id: []const u8,
        call_id: []const u8 = "",
        depth: u32,
        quiet: bool = false,
        title: []const u8,
        parent: tools.Context.Metadata,
        definition: *const agents.Definition,
        place: *Place,
    };

    fn createChildSession(self: *Core, arena: std.mem.Allocator, opts: ChildSessionOptions) ChildSession {
        const out_of_memory = "the child agent ran out of memory";
        const limits = self.currentLimits();
        if (limits.depth) |limit| {
            if (opts.depth >= limit) return .{ .err = "not run: maximum agent depth reached" };
        }
        var above = (opts.parent.agent orelse if (opts.place.agents) |set| set.root() else &agents.default).*;
        if (opts.parent.model) |name| above.model = name;
        if (opts.parent.thinking) |text| {
            above.thinking = std.meta.stringToEnum(protocol.Level, text) orelse above.thinking;
        }
        const inherited = agents.inherit(arena, opts.definition.*, above) catch
            return .{ .err = out_of_memory };
        const selection = self.selectionFor(&inherited, opts.caller_id) orelse {
            const text = if (inherited.model) |model_name|
                arena.print(
                    "not run: the model {s} of the agent {s} is not available",
                    .{ model_name, inherited.name },
                ) catch "not run: the model of the agent is not available"
            else
                "not run: no model is selected";
            return .{ .err = text };
        };
        const session = Session.create(self, .{
            .caller = opts.caller_id,
            .call_id = opts.call_id,
            .depth = opts.depth + 1,
            .quiet = opts.quiet,
            .title = opts.title,
            .agent = inherited,
            .selection = selection,
            .place = opts.place,
        }) catch return .{ .err = out_of_memory };
        return .{ .ok = session };
    }

    fn registerChild(self: *Core, arena: std.mem.Allocator, spawned: *Spawn) ?[]const u8 {
        const out_of_memory = "the child agent ran out of memory";
        const session = spawned.session;
        const number = session.number;
        if (self.postEvent(.{ .spawn = spawned })) spawned.answered.waitUncancelable(self.io);
        switch (spawned.outcome) {
            .started => return null,
            .out_of_memory => {
                session.destroy();
                return out_of_memory;
            },
            .stopping => {
                session.destroy();
                return "not run: jig is stopping";
            },
            .agent_limit => {
                session.destroy();
                return "not run: maximum active agents reached";
            },
            .already_running => {
                session.destroy();
                return arena.print("not run: agent {d} is still running", .{number}) catch "agent is still running";
            },
        }
    }

    const ResolvedPlace = union(enum) {
        ok: *Place,
        err: []const u8,
    };

    /// Checks whether `caller_id` in `caller_place` may enter `cwd`, asking
    /// the user when the caller's sandbox denies writes there.
    pub fn mayEnterFrom(
        self: *Core,
        arena: std.mem.Allocator,
        caller_id: []const u8,
        caller_place: *const Place,
        cwd: []const u8,
        aborts: []const *const Latch,
    ) !bool {
        const limits = caller_place.sandbox orelse return true;
        var cwd_buf: [std.fs.max_path_bytes]u8 = undefined;
        const here = blk: {
            const dir = std.Io.Dir.cwd().openDir(self.io, caller_place.cwd, .{}) catch break :blk caller_place.cwd;
            defer dir.close(self.io);
            const len = dir.realPath(self.io, &cwd_buf) catch break :blk caller_place.cwd;
            break :blk cwd_buf[0..len];
        };
        if (Core.within(cwd, here)) return true;
        if (limits.permits(arena, self.io, .write, cwd) catch false) return true;
        if (self.mayEnter(cwd)) return true;
        const title = try arena.print("Let the agent work in {s}, where it may not write?", .{cwd});
        const options: []const dialogs.Option = &.{
            .{ .label = "Yes" },
            .{ .label = "Yes, for this session" },
            .{ .label = "No" },
        };
        const asked = self.ask(caller_id, title, "Waiting for permission", options, 0, aborts);
        const choice = asked orelse return false;
        if (choice == 1) try self.allowEntering(cwd);
        return choice < 2;
    }

    /// Resolves `raw_cwd` relative to `caller_place.cwd`, verifies the
    /// directory exists and is allowed, and returns its `Place` with an
    /// incremented reference count. Call `leave` to release it.
    fn resolveSpawnPlace(
        self: *Core,
        arena: std.mem.Allocator,
        caller_id: []const u8,
        caller_place: *Place,
        raw_cwd: ?[]const u8,
        aborts: []const *const Latch,
    ) ResolvedPlace {
        const requested = raw_cwd orelse {
            self.enter(caller_place);
            return .{ .ok = caller_place };
        };
        const out_of_memory = "the child agent ran out of memory";
        const resolved = (if (std.Io.Dir.path.isAbsolute(requested))
            std.Io.Dir.path.resolveAlloc(arena, &.{requested})
        else
            std.Io.Dir.path.resolveAlloc(arena, &.{ caller_place.cwd, requested })) catch
            return .{ .err = out_of_memory };
        const dir = std.Io.Dir.cwd().openDir(self.io, resolved, .{}) catch |err| {
            const detail = switch (err) {
                error.FileNotFound => "no such directory",
                error.NotDir => "not a directory",
                error.AccessDenied => "permission denied",
                else => @errorName(err),
            };
            const text = arena.print("{s}: {s}", .{ resolved, detail }) catch "invalid working directory";
            return .{ .err = text };
        };
        defer dir.close(self.io);
        var real_buf: [std.fs.max_path_bytes]u8 = undefined;
        const real_len = dir.realPath(self.io, &real_buf) catch |err| {
            const text = arena.print("{s}: {s}", .{ resolved, @errorName(err) }) catch "invalid working directory";
            return .{ .err = text };
        };
        const real_cwd = real_buf[0..real_len];
        const allowed = self.mayEnterFrom(arena, caller_id, caller_place, real_cwd, aborts) catch
            return .{ .err = out_of_memory };
        if (!allowed) {
            const text = arena.print("{s}: the user did not allow it", .{real_cwd}) catch "the user did not allow it";
            return .{ .err = text };
        }
        const place = self.placeFor(real_cwd) catch return .{ .err = out_of_memory };
        return .{ .ok = place };
    }

    fn findAgentDefinition(
        arena: std.mem.Allocator,
        place: *const Place,
        name: []const u8,
    ) union(enum) { ok: *const agents.Definition, err: []const u8 } {
        if (place.agents) |set| {
            if (set.find(name)) |def| return .{ .ok = def };
        } else if (std.mem.eql(u8, name, agents.default.name)) {
            return .{ .ok = &agents.default };
        }
        const text = arena.print("there is no agent named {s}", .{name}) catch "there is no agent of that name";
        return .{ .err = text };
    }

    /// Spawns a child agent under `caller_id` with initial `prompt`, returning
    /// its `{ agent, number, job }` or an error.
    pub fn spawnFrom(
        self: *Core,
        arena: std.mem.Allocator,
        caller_id: ?[]const u8,
        title: []const u8,
        agent_name: ?[]const u8,
        prompt: []const u8,
        cwd: ?[]const u8,
    ) SpawnResult {
        if (!self.loop_running.load(.acquire)) return .{ .err = "not spawned: jig is not running" };
        const caller = caller_id orelse return .{ .err = "not spawned: no agent" };
        if (caller.len == 0) return .{ .err = "not spawned: no agent" };
        const snap = (self.enterSessionSnapshot(arena, caller) catch
            return .{ .err = "the child agent ran out of memory" }) orelse
            return .{ .err = "not spawned: the agent does not run any more" };
        defer self.leave(snap.place);

        const target_place = switch (self.resolveSpawnPlace(arena, caller, snap.place, cwd, &.{})) {
            .ok => |p| p,
            .err => |msg| return .{ .err = msg },
        };
        defer self.leave(target_place);

        const name = agent_name orelse agents.default.name;
        const definition = switch (findAgentDefinition(arena, target_place, name)) {
            .ok => |def| def,
            .err => |msg| return .{ .err = msg },
        };

        const session = switch (self.createChildSession(arena, .{
            .caller_id = caller,
            .depth = snap.depth,
            .title = title,
            .parent = snap.metadata,
            .definition = definition,
            .place = target_place,
        })) {
            .ok => |s| s,
            .err => |msg| return .{ .err = msg },
        };
        return self.launchChild(arena, caller, "", title, session, prompt);
    }

    fn spawn(
        ctx: *anyopaque,
        tool_ctx: tools.Context,
        arena: std.mem.Allocator,
        req: tools.agent.SpawnRequest,
    ) tools.Result {
        const self: *Core = @ptrCast(@alignCast(ctx));
        const parent = tool_ctx.metadata;
        const caller_id = parent.agent_id orelse self.id;
        const caller_place = self.enterPlaceOf(caller_id) orelse
            return tools.plainResult(arena, "not run: the agent does not run any more", true);
        defer self.leave(caller_place);

        const target_place = switch (self.resolveSpawnPlace(
            arena,
            caller_id,
            caller_place,
            req.cwd,
            &.{tool_ctx.abort},
        )) {
            .ok => |p| p,
            .err => |msg| return tools.plainResult(arena, msg, true),
        };
        defer self.leave(target_place);

        const definition = req.definition orelse switch (findAgentDefinition(arena, target_place, req.agent)) {
            .ok => |def| def,
            .err => |msg| return tools.plainResult(arena, msg, true),
        };

        const session = switch (self.createChildSession(arena, .{
            .caller_id = caller_id,
            .call_id = tool_ctx.call_id,
            .depth = tool_ctx.depth,
            .quiet = tool_ctx.hidden,
            .title = req.title,
            .parent = parent,
            .definition = definition,
            .place = target_place,
        })) {
            .ok => |s| s,
            .err => |msg| return tools.plainResult(arena, msg, true),
        };
        const label = if (tool_ctx.call_summary.len > 0) tool_ctx.call_summary else req.title;
        return switch (self.launchChild(arena, caller_id, tool_ctx.call_id, label, session, req.task)) {
            .ok => |started| startedResult(arena, started.agent, started.number, started.job),
            .err => |msg| tools.plainResult(arena, msg, true),
        };
    }

    fn sendMessage(
        ctx: *anyopaque,
        tool_ctx: tools.Context,
        arena: std.mem.Allocator,
        to: []const u32,
        text: []const u8,
        interrupt: bool,
    ) tools.Result {
        const self: *Core = @ptrCast(@alignCast(ctx));
        const sender = tool_ctx.metadata.agent_id orelse self.id;
        return self.sendInternal(arena, sender, tool_ctx.call_id, to, .{ .text = text }, interrupt, false);
    }

    fn sendInternal(
        self: *Core,
        arena: std.mem.Allocator,
        sender: ?[]const u8,
        call_id: []const u8,
        to: []const u32,
        payload: Sending.Payload,
        interrupt: bool,
        allow_self: bool,
    ) tools.Result {
        if (to.len == 0) return tools.plainResult(arena, "not sent: no recipients", true);
        if (to.len > tools.agent.max_recipients) {
            const text = arena.print(
                "not sent: at most {d} recipients per message",
                .{tools.agent.max_recipients},
            ) catch "not sent: too many recipients";
            return tools.plainResult(arena, text, true);
        }
        if (!self.loop_running.load(.acquire)) return tools.plainResult(arena, "not sent: jig is not running", true);
        var sending: Sending = .{
            .sender = sender,
            .to = to,
            .payload = payload,
            .interrupt = interrupt,
            .allow_self = allow_self,
            .arena = arena,
        };
        if (self.postEvent(.{ .send = &sending })) sending.answered.waitUncancelable(self.io);
        if (sending.failure) |failure| return tools.plainResult(arena, failure, true);
        return self.reportSent(call_id, arena, &sending) catch
            tools.plainResult(arena, "the message ran out of memory", true);
    }

    fn reportSent(
        self: *Core,
        call_id: []const u8,
        arena: std.mem.Allocator,
        sending: *const Sending,
    ) !tools.Result {
        std.debug.assert(sending.lines.len > 0);
        defer for (sending.lines) |line| switch (line.outcome) {
            .created, .joined => |work| work.release(),
            else => {},
        };
        for (sending.lines) |line| switch (line.outcome) {
            .created => |work| self.startWork(call_id, arena, work, line.number),
            else => {},
        };
        const details = try arena.alloc(tools.agent.RecipientResult, sending.lines.len);
        var out: std.Io.Writer.Allocating = .init(arena);
        const writer = &out.writer;
        var any_sent = false;
        for (sending.lines, details, 0..) |line, *detail, index| {
            if (index > 0) try writer.writeByte('\n');
            const agent_id: ?[]const u8 = if (line.outcome == .failed)
                null
            else if (line.number == 0)
                self.id
            else
                try arena.print("{s}/{d}", .{ self.id, line.number });
            switch (line.outcome) {
                .sent => {
                    try writer.print("sent to agent {d}", .{line.number});
                    detail.* = .{ .number = line.number, .agent = agent_id, .sent = true };
                },
                .created, .joined => |work| {
                    const job = work.jobId();
                    if (job == 0) {
                        try writer.print("sent to agent {d}; no job tracks it", .{line.number});
                    } else {
                        try writer.print("job {d} tracks agent {d}", .{ job, line.number });
                    }
                    detail.* = .{
                        .number = line.number,
                        .agent = agent_id,
                        .job = if (job == 0) null else job,
                        .sent = true,
                    };
                },
                .failed => |reason| {
                    try writer.print("not sent to agent {d}: {s}", .{ line.number, reason });
                    detail.* = .{ .number = line.number, .sent = false, .@"error" = reason };
                },
            }
            if (line.outcome != .failed) any_sent = true;
        }
        var result = tools.plainResult(arena, out.written(), !any_sent);
        const payload: tools.agent.MessageResult = .{ .recipients = details };
        result.details_json = std.json.Stringify.valueAlloc(
            arena,
            payload,
            .{ .emit_null_optional_fields = false },
        ) catch "";
        return result;
    }

    /// Starts the job that tracks `work` for its owner. Caller keeps its own reference to `work`.
    fn startWork(self: *Core, call_id: []const u8, arena: std.mem.Allocator, work: *Work, number: u32) void {
        const label = arena.print("agent {d}", .{number}) catch "agent";
        work.setMeta(label, call_id);
        work.retain();
        const job_id = self.jobs.startTask(work.owner, work.task(label, call_id)) catch {
            work.setJob(0);
            work.release();
            return;
        };
        work.setJob(job_id);
    }

    /// Sends `text` from `caller` (an agent id, or null for the user) to `to`,
    /// from any task but the loop's.
    pub fn sendFrom(
        self: *Core,
        arena: std.mem.Allocator,
        caller: ?[]const u8,
        to: []const u32,
        text: []const u8,
        interrupt: bool,
    ) tools.Result {
        return self.sendInternal(arena, caller, "", to, .{ .text = text }, interrupt, false);
    }

    /// Sends a prompt or event payload from `caller` (an agent id, or null for
    /// the user) to `to`, allowing self-delivery when `allow_self` is true.
    pub fn sendPayloadFrom(
        self: *Core,
        arena: std.mem.Allocator,
        caller: ?[]const u8,
        to: []const u32,
        payload: Sending.Payload,
        interrupt: bool,
        allow_self: bool,
    ) tools.Result {
        return self.sendInternal(arena, caller, "", to, payload, interrupt, allow_self);
    }

    /// Waits until the agent `number` is quiescent, as `caller` (an agent id,
    /// or null for the user). Returns its result, or an error when `caller`
    /// may not wait on it. Setting `abort` ends the wait and leaves the agent
    /// alone. Callable from any task but the loop's.
    pub fn waitFrom(
        self: *Core,
        arena: std.mem.Allocator,
        caller: ?[]const u8,
        number: u32,
        abort: *const Latch,
    ) tools.Result {
        return self.waitFromCancelable(arena, caller, number, abort, null);
    }

    pub fn waitFromCancelable(
        self: *Core,
        arena: std.mem.Allocator,
        caller: ?[]const u8,
        number: u32,
        abort: *const Latch,
        cancel: ?*const Latch,
    ) tools.Result {
        var operation: Operation = .{ .kind = .wait, .caller = caller, .number = number, .arena = arena };
        self.operate(&operation);
        const work = operation.work orelse return tools.plainResult(arena, operation.text, operation.is_error);
        defer work.release();
        if (!work.waitDone(abort, cancel)) {
            const text = arena.print("the wait ended before agent {d} was quiescent", .{number}) catch
                "the wait ended before the agent was quiescent";
            return tools.plainResult(arena, text, true);
        }
        const text = workText(arena, work.header, work.reply) catch
            return tools.plainResult(arena, "out of memory", true);
        return tools.plainResult(arena, text, work.status != .completed);
    }

    /// Ends the run of the agent `number` as `caller` (an agent id, or null
    /// for the user), optionally with a custom warning `reason`, and returns
    /// the prompts in its queue. Its jobs keep running. Callable from any task
    /// but the loop's.
    pub fn interruptFrom(
        self: *Core,
        arena: std.mem.Allocator,
        caller: ?[]const u8,
        number: u32,
        reason: ?[]const u8,
    ) tools.Result {
        var operation: Operation = .{
            .kind = .interrupt,
            .caller = caller,
            .number = number,
            .reason = reason,
            .arena = arena,
        };
        self.operate(&operation);
        return tools.plainResult(arena, operation.text, operation.is_error);
    }

    /// Ends the run of the agent `number` and stops its jobs, as `caller`
    /// (an agent id, or null for the user). Stopping a job that tracks the
    /// work of another agent stops that agent too. Returns the prompts in its
    /// queue. Callable from any task but the loop's.
    pub fn stopFrom(self: *Core, arena: std.mem.Allocator, caller: ?[]const u8, number: u32) tools.Result {
        var operation: Operation = .{ .kind = .stop, .caller = caller, .number = number, .arena = arena };
        self.operate(&operation);
        return tools.plainResult(arena, operation.text, operation.is_error);
    }

    fn operate(self: *Core, operation: *Operation) void {
        if (!self.loop_running.load(.acquire)) {
            operation.text = "jig is not running";
            operation.is_error = true;
            return;
        }
        if (self.postEvent(.{ .operate = operation })) operation.answered.waitUncancelable(self.io);
    }

    /// The result of work: its header, then the reply or why it ended.
    pub fn workText(arena: std.mem.Allocator, header: []const u8, reply: []const u8) ![]const u8 {
        if (reply.len == 0) return arena.dupe(u8, header);
        return arena.print("{s}\n\n{s}", .{ header, reply });
    }

    /// A wait, interrupt or stop for the loop. The loop fills the result
    /// from `arena` and sets `answered`.
    pub const Operation = struct {
        kind: Kind,
        /// An agent id, or null for the user.
        caller: ?[]const u8,
        number: u32,
        reason: ?[]const u8 = null,
        arena: std.mem.Allocator,
        text: []const u8 = "",
        is_error: bool = false,
        /// For a wait on an agent that is not quiescent: the work to wait
        /// for. The operation holds a reference.
        work: ?*Work = null,
        answered: std.Io.Event = .unset,

        pub const Kind = enum { wait, interrupt, stop };
    };

    /// An agent's message for the loop to deliver. `sender` is null for the
    /// user. The loop fills the results from `arena` and sets `answered`.
    pub const Sending = struct {
        sender: ?[]const u8,
        to: []const u32,
        payload: Payload,
        interrupt: bool = false,
        allow_self: bool = false,
        arena: std.mem.Allocator,
        /// One line for each recipient, in the order of `to`.
        lines: []const Line = &.{},
        failure: ?[]const u8 = null,
        answered: std.Io.Event = .unset,

        pub const Payload = union(enum) {
            text: []const u8,
            event: EventPayload,
        };

        pub const EventPayload = struct {
            source: []const u8,
            text: []const u8,
            /// Whether an idle recipient starts a run. Otherwise the event
            /// waits for the recipient's next run.
            run_if_idle: bool = true,
            /// Whether UIs show this event in the transcript.
            visible: bool = true,
        };

        pub const Line = struct { number: u32, outcome: Outcome };

        pub const Outcome = union(enum) {
            sent,
            /// New work for the sender. Its job is for the sender to start.
            created: *Work,
            /// Work of the sender that was active. The line holds a reference.
            joined: *Work,
            failed: []const u8,
        };
    };

    /// Adds the child agent of `session` to the tree, then sends it `task`
    /// from `caller_id`. The work of the child becomes a job of the caller.
    fn launchChild(
        self: *Core,
        arena: std.mem.Allocator,
        caller_id: []const u8,
        call_id: []const u8,
        label: []const u8,
        session: *Session,
        task: []const u8,
    ) SpawnResult {
        const out_of_memory = "the child agent ran out of memory";
        const number = session.number;
        const agent_id = arena.dupe(u8, session.id) catch {
            session.destroy();
            return .{ .err = out_of_memory };
        };
        if (!self.jobs.hasCapacity()) {
            session.destroy();
            return .{ .err = "not run: maximum running jobs reached" };
        }
        var spawned: Spawn = .{ .session = session, .task = task, .arena = arena };
        if (self.registerChild(arena, &spawned)) |err| return .{ .err = err };
        defer switch (spawned.send_outcome) {
            .created, .joined => |work| work.release(),
            else => {},
        };
        const work = switch (spawned.send_outcome) {
            .created => |created| created,
            .joined => |existing| {
                const job_id = existing.jobId();
                return .{ .ok = .{ .agent = agent_id, .number = number, .job = if (job_id == 0) null else job_id } };
            },
            .sent => return .{ .ok = .{ .agent = agent_id, .number = number, .job = null } },
            .failed => |reason| return .{ .err = reason },
        };

        work.setMeta(label, call_id);
        work.retain();
        const job_id = self.jobs.startTask(caller_id, work.task(label, call_id)) catch |err| {
            work.setJob(0);
            self.stopAgent(agent_id);
            work.release();
            return .{ .err = switch (err) {
                error.TooManyJobs => "not run: maximum running jobs reached",
                else => "cannot start a job for the child agent",
            } };
        };
        work.setJob(job_id);
        return .{ .ok = .{ .agent = agent_id, .number = number, .job = job_id } };
    }

    fn startedResult(arena: std.mem.Allocator, agent_id: []const u8, number: u32, job: ?u32) tools.Result {
        const text = if (job) |id|
            arena.print("started agent {d}; job {d} tracks it", .{ number, id }) catch "started the agent"
        else
            arena.print("started agent {d}; no job tracks it", .{number}) catch "started the agent";
        var result = tools.plainResult(arena, text, false);
        const payload: tools.agent.SpawnResult = .{ .agent = agent_id, .number = number, .job = job };
        result.details_json = std.json.Stringify.valueAlloc(
            arena,
            payload,
            .{ .emit_null_optional_fields = false },
        ) catch "";
        return result;
    }

    /// Asks the loop to stop the agent `agent_id`, from any task but the loop's.
    fn stopAgent(self: *Core, agent_id: []const u8) void {
        const copy = self.gpa.dupe(u8, agent_id) catch return;
        _ = self.postEvent(.{ .stop_agent = copy });
    }

    pub const RestoredAgent = struct {
        session: *Session,
        resume_run: bool,
        trackers: []Journal.Restart.Tracker,
    };

    pub fn restoreAgent(self: *Core, number: u32) ?RestoredAgent {
        const gpa = self.gpa;
        const dir = self.session_dir orelse return null;
        const file = gpa.create(Journal) catch return self.cannotRestore(number, error.OutOfMemory);
        var loaded = file.openAgent(gpa, self.io, dir, self.id, number, null) catch |err| {
            gpa.destroy(file);
            if (err == error.FileNotFound) return null;
            return self.cannotRestore(number, err);
        };
        defer loaded.deinit(gpa);
        var keep_file = false;
        defer if (!keep_file) {
            file.close();
            gpa.destroy(file);
        };
        file.close();

        const caller = loaded.meta.parent orelse self.id;
        const parent = parent: {
            self.status_lock.lockUncancelable(self.io);
            defer self.status_lock.unlock(self.io);
            break :parent self.sessionWith(caller) orelse return null;
        };
        var arena_state: std.heap.ArenaAllocator = .init(gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const place = parent.place;
        const name = loaded.meta.agent orelse agents.default.name;
        const inherited = resolveRestoredAgent(arena, parent, place, name) catch
            return self.cannotRestore(number, error.OutOfMemory);
        const selection = self.restoredSelection(&inherited, caller, parent.selection, loaded.selection);
        const trackers = Journal.dupeTrackers(gpa, loaded.restart_trackers) catch
            return self.cannotRestore(number, error.OutOfMemory);
        errdefer Journal.freeTrackers(gpa, trackers);
        const resume_run = loaded.resume_run;
        const session = Session.restore(self, .{
            .number = number,
            .caller = caller,
            .call_id = loaded.meta.call orelse "",
            .depth = loaded.meta.depth orelse parent.depth + 1,
            .quiet = false,
            .title = loaded.title orelse loaded.meta.title orelse name,
            .agent = inherited,
            .selection = selection,
            .place = place,
            .file = file,
            .loaded = &loaded,
        }) catch return self.cannotRestore(number, error.OutOfMemory);
        keep_file = true;
        self.addRestoredUsage(session);
        return .{ .session = session, .resume_run = resume_run, .trackers = trackers };
    }

    fn resolveRestoredAgent(
        arena: std.mem.Allocator,
        parent: *const Session,
        place: *const Place,
        name: []const u8,
    ) std.mem.Allocator.Error!agents.Definition {
        const above = if (parent.agent) |definition|
            definition.*
        else if (place.agents) |set|
            set.root().*
        else
            agents.default;
        const found = if (place.agents) |set| set.find(name) orelse &agents.default else &agents.default;
        return agents.inherit(arena, found.*, above);
    }

    fn restoredSelection(
        self: *Core,
        inherited: *const agents.Definition,
        caller: []const u8,
        fallback: Selection,
        saved: @FieldType(Journal.Loaded, "selection"),
    ) Selection {
        var selection = self.selectionFor(inherited, caller) orelse fallback;
        if (saved) |entry| {
            self.status_lock.lockUncancelable(self.io);
            defer self.status_lock.unlock(self.io);
            if (models.indexOf(self.models, entry.model)) |index| {
                if (self.usable(&self.models[index])) {
                    selection.model = @intCast(index);
                    selection.wanted = entry.level;
                    selection.level = models.clamp(&self.models[index], entry.level);
                }
            }
        }
        return selection;
    }

    fn cannotRestore(self: *Core, number: u32, err: anyerror) ?RestoredAgent {
        var buffer: [128]u8 = undefined;
        const text = std.mem.print(&buffer, "cannot read the session file of agent {d}: {t}", .{ number, err }) catch
            "cannot read the session file of an agent";
        self.sendNotice(.err, text);
        return null;
    }

    /// Adds the usage of the restored session `child` to the agents above it,
    /// since each file records only its own agent's requests.
    fn addRestoredUsage(self: *Core, child: *Session) void {
        self.status_lock.lockUncancelable(self.io);
        defer self.status_lock.unlock(self.io);
        self.usage_lock.lockUncancelable(self.io);
        defer self.usage_lock.unlock(self.io);
        var each = if (child.caller) |caller| self.sessionWith(caller) else null;
        while (each) |above| : (each = if (above.caller) |caller| self.sessionWith(caller) else null) {
            for (child.used.map.keys(), child.used.map.values()) |model, usage| {
                // ziglint-ignore: Z026
                meter.addUsed(self.gpa, &above.used, model, usage) catch {};
            }
        }
    }

    /// Returns the selection for a child of `parent` running `definition`: its
    /// own model and level, or `parent`'s. Null when unavailable or `parent`
    /// is inactive.
    fn selectionFor(self: *Core, definition: *const agents.Definition, parent: []const u8) ?Selection {
        self.status_lock.lockUncancelable(self.io);
        defer self.status_lock.unlock(self.io);
        var selected = (self.sessionWith(parent) orelse return null).selection;
        if (selected.isNone()) return null;
        if (definition.model) |name| {
            const index = models.indexOf(self.models, name) orelse return null;
            if (!self.usable(&self.models[index])) return null;
            selected.model = @intCast(index);
        }
        std.debug.assert(!selected.isNone());
        if (definition.thinking) |level| selected.wanted = level;
        selected.level = models.clamp(&self.models[selected.model], selected.wanted);
        return selected;
    }

    /// A child agent's session and initial task waiting for the loop to register
    /// and start it. The loop answers at once and does not touch the value after
    /// it answers.
    pub const Spawn = struct {
        session: *Session,
        task: []const u8,
        arena: std.mem.Allocator,
        outcome: Outcome = .stopping,
        send_outcome: Sending.Outcome = .{ .failed = "not run: jig is stopping" },
        answered: std.Io.Event = .unset,

        pub const Outcome = enum {
            /// The loop owns the session and delivered its initial task.
            started,
            out_of_memory,
            already_running,
            agent_limit,
            stopping,
        };
    };

    pub const Writer = struct { entry: *const models.Entry, name: []const u8, level: protocol.Level };

    /// Model and level used for compaction summaries, or null if unavailable.
    pub fn summaryWriter(self: *Core, now: Chosen) ?Writer {
        self.status_lock.lockUncancelable(self.io);
        defer self.status_lock.unlock(self.io);
        const name = self.compaction.model orelse return .{
            .entry = now.entry,
            .name = now.name,
            .level = if (self.compaction.thinking) |level| models.clamp(now.entry, level) else now.selection.level,
        };
        const index = models.indexOf(self.models, name) orelse return null;
        const entry = &self.models[index];
        if (!self.usable(entry)) return null;
        return .{
            .entry = entry,
            .name = self.full_names[index],
            .level = models.clamp(entry, self.compaction.thinking orelse now.selection.wanted),
        };
    }

    /// How many prompts can wait while the core is busy.
    pub const max_queued = 8;
    /// How many events can wait for one agent. Job completions do not count
    /// against it.
    pub const max_events = 64;
};

/// Notices that the loop sends once a UI can get them.
const Notes = struct {
    arena: std.mem.Allocator,
    list: std.ArrayList(Notice) = .empty,

    fn notify(self: *Notes) tools.Notify {
        return .{ .ctx = self, .send = send, .send_bundle = sendBundle };
    }

    fn send(ctx: *anyopaque, level: tools.Notify.Level, text: []const u8) void {
        const self: *Notes = @ptrCast(@alignCast(ctx));
        self.add(kindOf(level), text);
    }

    fn sendBundle(
        ctx: *anyopaque,
        level: tools.Notify.Level,
        content_bundle: tools.content.Bundle,
        alert: ?tools.Notify.Alert,
    ) void {
        const self: *Notes = @ptrCast(@alignCast(ctx));
        const copy = content_bundle.dupe(self.arena) catch return;
        const alert_copy = Core.dupeAlert(self.arena, alert) catch return;
        // ziglint-ignore: Z026: best-effort startup notice capture on OOM
        self.list.append(self.arena, .{ .kind = kindOf(level), .content = copy, .alert = alert_copy }) catch {};
    }

    fn kindOf(level: tools.Notify.Level) Notice.Kind {
        return switch (level) {
            .info => .info,
            .warning => .warning,
            .err => .err,
        };
    }

    fn add(self: *Notes, kind: Notice.Kind, text: []const u8) void {
        const notice = Notice.initPlain(self.arena, kind, text) catch return;
        // ziglint-ignore: Z026
        self.list.append(self.arena, notice) catch {};
    }
};

/// Formats a child agent's final reply, appending a status line if interrupted
/// or failed.
/// Wakes one consumer when any of several queues gets an item. Each queue rings
/// the same doorbell on a put, so the consumer waits on all of them with one
/// futex wait.
const Doorbell = struct {
    rung: std.atomic.Value(u32) = .init(0),

    /// Returns the first item in `queues`, checked in field order. `queues` is
    /// a struct of pointers to queues that ring this doorbell. Only one task
    /// may select on a doorbell.
    pub fn select(
        self: *Doorbell,
        io: std.Io,
        queues: anytype,
    ) std.Io.Cancelable!Selected(@TypeOf(queues)) {
        const Result = Selected(@TypeOf(queues));
        while (true) {
            // Load before checking, so a put after the check changes the word and ends the wait.
            const seen = self.rung.load(.acquire);
            inline for (@typeInfo(@TypeOf(queues)).@"struct".field_names) |name| {
                if (@field(queues, name).take(io)) |item| return @unionInit(Result, name, item);
            }
            try io.futexWait(u32, &self.rung.raw, seen);
        }
    }

    fn ring(self: *Doorbell, io: std.Io) void {
        _ = self.rung.fetchAdd(1, .release);
        if (builtin.is_test) std.Thread.yield() catch {}; // ziglint-ignore: Z026
        io.futexWake(u32, &self.rung.raw, 1);
    }

    /// `select`'s result type: one field per queue in `Queues`.
    pub fn Selected(comptime Queues: type) type {
        const names = @typeInfo(Queues).@"struct".field_names;
        var types: [names.len]type = undefined;
        for (@typeInfo(Queues).@"struct".field_types, &types) |Pointer, *Item| {
            Item.* = @typeInfo(Pointer).pointer.child.Item;
        }
        const Source = @Enum(u8, .exhaustive, names, &std.simd.iota(u8, names.len));
        return @Union(.auto, Source, names, &types, &@splat(.{}));
    }

    /// Bounded queue; rings its doorbell on each put.
    pub fn Queue(comptime T: type) type {
        return struct {
            doorbell: *Doorbell,
            items: std.Io.Queue(T),

            const Self = @This();
            pub const Item = T;

            pub fn init(doorbell: *Doorbell, buffer: []T) Self {
                std.debug.assert(buffer.len > 0);
                return .{ .doorbell = doorbell, .items = .init(buffer) };
            }

            /// Adds `item`, waiting for space while the queue is full.
            pub fn put(self: *Self, io: std.Io, item: T) (std.Io.QueueClosedError || std.Io.Cancelable)!void {
                try self.items.putOne(io, item);
                self.doorbell.ring(io);
            }

            /// Adds `item`, waiting for space while the queue is full. A cancel
            /// does not end the wait.
            pub fn putUncancelable(self: *Self, io: std.Io, item: T) std.Io.QueueClosedError!void {
                try self.items.putOneUncancelable(io, item);
                self.doorbell.ring(io);
            }

            /// Adds `item`, or fails with `error.Full` when the queue is full.
            pub fn tryPut(self: *Self, io: std.Io, item: T) (std.Io.QueueClosedError || error{Full})!void {
                if (try self.items.putUncancelable(io, &.{item}, 0) == 0) return error.Full;
                self.doorbell.ring(io);
            }

            /// Removes the oldest item without waiting.
            pub fn take(self: *Self, io: std.Io) ?T {
                var item: [1]T = undefined;
                const count = self.items.getUncancelable(io, &item, 0) catch |err| switch (err) {
                    error.Closed => return null,
                };
                return if (count == 1) item[0] else null;
            }

            /// Refuses later puts. `take` still returns the items already queued.
            pub fn close(self: *Self, io: std.Io) void {
                self.items.close(io);
            }
        };
    }
};

const testing = std.testing;
const helpers = @import("../testing.zig");
const Scripted = helpers.Scripted;
const EventLog = helpers.EventLog(protocol.Message);
const toolCall = helpers.toolCall;

const test_model: models.Entry = .{ .name = "model", .id = "provider/model", .provider = "fake", .max_output = 0 };

fn named(streamer: provider.Provider) Core.NamedProvider {
    return .{ .name = "fake", .provider = streamer };
}

/// The options for a test core.
fn testOptions(providers: []const Core.NamedProvider) Core.Options {
    return .{
        .environ = .empty,
        .providers = providers,
        .registry = &.empty,
        .base_prompt = "system",
        .models = (&test_model)[0..1],
        .model = 0,
        .cwd = "/work",
        .session_id = "s",
        .retry = .{ .base_delay_ms = 0, .jitter = false },
    };
}
test "published values reach the UI as they change and in the attach snapshot" {
    var seeds: helpers.Sim.Seeds = .selected;
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = sim.io(0);
        var vars: Vars = .init(testing.allocator, io);
        defer vars.deinit();
        var options = testOptions(&.{});
        options.vars = &vars;
        var harness: Harness = undefined;
        try harness.initOptions(io, &.{}, options);
        defer harness.deinit();

        try vars.set("branch", "\"main\"", false);
        try harness.log.waitFor(.vars, 1);
        try testing.expectEqualStrings("{\"branch\":\"main\"}", lastVars(&harness.log));
        try vars.set("count", "1", false);
        try harness.log.waitFor(.vars, 2);
        try testing.expectEqualStrings("{\"count\":1}", lastVars(&harness.log));

        var next: EventLog = .{ .io = io, .skip = helpers.isActionState };
        defer next.deinit();
        const response = try harness.reattach(&next, "");
        const vars_text = response.result.attach.snapshot.session.vars.text;
        try testing.expectEqualStrings("{\"branch\":\"main\",\"count\":1}", vars_text);
        try harness.sendFrom(next.deliveries(), .detach);
        try next.waitFor(.response, 2);

        var probe: EventLog = .{ .io = io };
        defer probe.deinit();
        try harness.sendFrom(probe.deliveries(), .{ .status = .{ .vars = true } });
        try probe.waitFor(.response, 1);
        const status_resp = probe.events.items[0].response;
        try testing.expectEqualStrings(
            "{\"branch\":\"main\",\"count\":1}",
            status_resp.outcome.result.status.vars.?.text,
        );
    }
}

test "persisted vars flush to the session journal and restore via initial_vars" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const sid = "20260102T030405-deadbeef";
    const journal = try testing.allocator.create(Journal);
    try journal.createDeferred(testing.allocator, io, tmp.dir, sid, "/work");
    {
        var vars: Vars = .init(testing.allocator, io);
        defer vars.deinit();
        var options = testOptions(&.{});
        options.vars = &vars;
        options.journal = journal;
        var harness: Harness = undefined;
        try harness.initOptions(io, &.{}, options);
        defer harness.deinit();

        try vars.set("project", "\"/repo\"", true);
        try harness.log.waitFor(.vars, 1);
        try vars.set("ephemeral", "1", false);
        try harness.log.waitFor(.vars, 2);
        _ = try journal.user(.{ .text = "hi" }, 10);
    }

    var reopened: Journal = undefined;
    const loaded = try reopened.open(testing.allocator, io, tmp.dir, sid, null);
    defer loaded.deinit(testing.allocator);
    defer reopened.close();
    try testing.expectEqualStrings("{\"project\":\"/repo\"}", loaded.vars);

    var options = testOptions(&.{});
    options.initial_vars = loaded.vars;
    var harness2: Harness = undefined;
    try harness2.initOptions(io, &.{}, options);
    defer harness2.deinit();

    var probe: EventLog = .{ .io = io };
    defer probe.deinit();
    try harness2.sendFrom(probe.deliveries(), .{ .status = .{ .vars = true } });
    try probe.waitFor(.response, 1);
    const status_resp = probe.events.items[0].response;
    try testing.expectEqualStrings("{\"project\":\"/repo\"}", status_resp.outcome.result.status.vars.?.text);
}

/// The text of the last vars message that `log` got.
fn lastVars(log: *const EventLog) []const u8 {
    var index = log.events.items.len;
    while (index > 0) {
        index -= 1;
        if (log.events.items[index] == .vars) return log.events.items[index].vars.text;
    }
    unreachable;
}

/// Whether the result of the call `call_id` that `log` got is an error.
fn failedCall(log: *EventLog, call_id: []const u8) !bool {
    log.collect();
    for (log.events.items) |event| switch (event) {
        .tool_result => |result| if (std.mem.eql(u8, result.call_id, call_id)) return result.is_error,
        else => {},
    };
    return error.TestUnexpectedResult;
}

fn isRootId(id: []const u8) bool {
    return std.mem.findScalar(u8, id, '/') == null;
}

/// The run state of the agent `id` in the last agent message that `log`
/// got, or of the root agent when `id` is null.
fn lastAgentState(log: *const EventLog, id: ?[]const u8) ?protocol.AgentState {
    var last: ?protocol.AgentState = null;
    for (log.events.items) |event| switch (event) {
        .agent_start, .agent_update => |snapshot| {
            const agent = snapshot.agent.id;
            const matches = if (id) |wanted| std.mem.eql(u8, agent, wanted) else isRootId(agent);
            if (matches) last = snapshot.state;
        },
        else => {},
    };
    return last;
}

/// The activity of the root agent after the events that `log` got so far.
fn currentActivity(log: *const EventLog) ?protocol.Activity {
    const state = lastAgentState(log, null) orelse return null;
    const activity = state.activity orelse return null;
    return if (activity.text.len > 0) activity else null;
}

/// Waits until the root agent shows the activity `text`, or none when
/// `text` is null.
fn expectActivity(log: *EventLog, text: ?[]const u8) !void {
    try expectActivityOf(log, if (text) |wanted| .{ .text = wanted } else null, false);
}

fn expectActivityOf(log: *EventLog, wanted: ?protocol.Activity, check_progress: bool) !void {
    while (true) {
        log.collect();
        const got = currentActivity(log);
        if (got == null and wanted == null) return;
        if (got != null and wanted != null and std.mem.eql(u8, got.?.text, wanted.?.text) and
            (!check_progress or got.?.progress == wanted.?.progress)) return;
        log.waitForLen(log.events.items.len + 1) catch return error.Timeout;
    }
}

/// The run state of agent `id` in the attach response that `log` got first.
fn attachedRun(log: *EventLog, id: []const u8) ?protocol.AgentState {
    log.collect();
    const attached = log.events.items[0].response.outcome.result.attach;
    for (attached.snapshot.agents) |snapshot| if (std.mem.eql(u8, snapshot.agent.id, id)) return snapshot.state;
    return null;
}

/// The agents in the attach response that `log` got first.
fn attachedAgents(arena: std.mem.Allocator, log: *EventLog) ![]protocol.Agent {
    log.collect();
    const snapshots = log.events.items[0].response.outcome.result.attach.snapshot.agents;
    const listed = try arena.alloc(protocol.Agent, snapshots.len);
    for (snapshots, listed) |snapshot, *agent| agent.* = snapshot.agent;
    return listed;
}

/// How the root agent's last run ended, as `log` got it.
fn lastEnded(log: *EventLog) ?protocol.AgentState.Ended {
    log.collect();
    var last: ?protocol.AgentState.Ended = null;
    for (log.events.items) |event| switch (event) {
        .agent_start, .agent_update => |snapshot| if (isRootId(snapshot.agent.id)) {
            if (snapshot.state.ended) |ended| last = ended;
        },
        else => {},
    };
    return last;
}

test "a run's idle holds the first error of the run" {
    var seeds: helpers.Sim.Seeds = .selected;
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = sim.io(0);
        var harness: Harness = undefined;
        try harness.init(io, &.{
            .{ .fail = error.Provider, .detail = "upstream overloaded" },
            .{ .text = &.{"ok"} },
        });
        defer harness.deinit();

        try harness.run("a");
        const failed = lastEnded(&harness.log).?;
        try testing.expectEqual(.failed, failed.reason);
        try testing.expect(std.mem.find(u8, failed.@"error".?, "upstream overloaded") != null);

        try harness.run("b");
        const done = lastEnded(&harness.log).?;
        try testing.expectEqual(.completed, done.reason);
        try testing.expectEqual(null, done.@"error");
    }
}

test "an agent counts the calls of its current or last run" {
    var seeds: helpers.Sim.Seeds = .selected;
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = sim.io(0);
        var harness: Harness = undefined;
        try harness.init(io, &.{
            .{ .calls = &.{ toolCall("c1", "read", "{}"), toolCall("c2", "read", "{}") }, .finish = .tool_calls },
            .{ .text = &.{"done"} },
            .{ .calls = &.{toolCall("c3", "read", "{}")}, .finish = .tool_calls },
            .{ .text = &.{"done"} },
        });
        defer harness.deinit();
        harness.log.skip = helpers.isActionState;

        try harness.run("a");
        try testing.expectEqual(2, lastCalls(&harness.log, harness.core.id));
        try harness.run("b");
        try testing.expectEqual(1, lastCalls(&harness.log, harness.core.id));
    }
}

fn lastCalls(log: *EventLog, id: []const u8) ?u32 {
    log.collect();
    const state = lastAgentState(log, id) orelse return null;
    return state.calls;
}

/// Waits until the root agent's retry is at `attempt`, or until it has none
/// when `attempt` is null.
fn expectRetry(log: *EventLog, attempt: ?u8) !?protocol.Retry {
    while (true) {
        log.collect();
        const last = if (lastAgentState(log, null)) |state| state.retry else null;
        const got: ?u8 = if (last) |retry| retry.attempt else null;
        if (got == attempt) return last;
        log.waitForLen(log.events.items.len + 1) catch return error.Timeout;
    }
}

test "a UI receives a run's activity, and a UI that subscribes later receives its end" {
    var seeds: helpers.Sim.Seeds = .selected;
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = sim.io(0);
        const options = testOptions(&.{});
        var next: EventLog = .{ .io = io, .skip = helpers.isActionState };
        defer next.deinit();
        var harness: Harness = undefined;
        try harness.initOptions(io, &.{.{ .text = &.{"partial"}, .wait_for_abort = true }}, options);
        defer harness.deinit();
        harness.log.skip = null;

        try harness.submit("go");
        try expectActivity(&harness.log, "Working");
        try testing.expect(harness.core.trigger("", "interrupt"));
        try expectActivity(&harness.log, null);

        try harness.send(.detach);
        try harness.log.waitFor(.response, harness.log.count(.response) + 1);
        try harness.sendFrom(next.deliveries(), .{ .attach = .{} });
        try next.waitFor(.response, 1);
        try harness.subscribeFrom(next.deliveries());
        try next.waitFor(.replay_end, 1);
        try expectActivity(&next, null);
        try harness.sendFrom(next.deliveries(), .detach);
        try next.waitFor(.response, 3);
    }
}

test "a UI that attaches later gets the selection and the usage of the session" {
    var seeds: helpers.Sim.Seeds = .selected;
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = sim.io(0);
        var options = testOptions(&.{});
        options.models = &choices;
        options.level = .high;
        var next: EventLog = .{ .io = io, .skip = helpers.isActionState };
        defer next.deinit();
        var harness: Harness = undefined;
        try harness.initOptions(io, &.{.{ .text = &.{"hi"}, .usage = .{ .input = 7, .output = 2 } }}, options);
        defer harness.deinit();
        harness.log.skip = null;

        try harness.run("go");
        var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena_state.deinit();
        var status: ui_status.Status = .{ .model = "", .cwd = "" };
        try harness.core.fillUsage(arena_state.allocator(), &status);
        try testing.expectEqual(@as(u64, 7), status.usage.input);

        _ = try harness.setModel("plain");
        try harness.core.choose(harness.core.id, "narrow", .low);
        try harness.log.waitFor(.selection, 2);

        try harness.send(.detach);
        try harness.log.waitFor(.response, harness.log.count(.response) + 1);
        try harness.sendFrom(next.deliveries(), .{ .attach = .{} });
        try next.waitFor(.response, 1);
        const attached = next.events.items[0].response.outcome.result.attach;
        try testing.expectEqualStrings("fake/narrow", attached.snapshot.session.model);
        try testing.expectEqual(.low, attached.snapshot.session.level);
        try testing.expectEqual(7, meter.totalOf(attached.snapshot.usage.?.session).input);
    }
}

/// Outcome of a request: `ok` or the returned error code.
const Answered = enum {
    ok,
    already_attached,
    not_attached,
    incompatible,
    refused,
    unknown_model,
    unknown_agent,
    unknown_job,
    no_model,
    busy,
    restart_failed,
    unknown_action,
    unsupported,
    unreadable,
    invalid,
};

/// A started core with a scripted provider and an attached message log. Do
/// not move it after `init`.
const Harness = struct {
    io: std.Io,
    log: EventLog,
    script: Scripted,
    core: *Core,
    next_id: protocol.RequestId,
    /// A connection for each client sink that sent a request.
    links: std.ArrayList(*connection.Connection),

    fn init(self: *Harness, io: std.Io, steps: []const Scripted.Step) !void {
        return self.initWith(io, steps, &test_model);
    }

    fn initWith(self: *Harness, io: std.Io, steps: []const Scripted.Step, model: *const models.Entry) !void {
        return self.initModels(io, steps, model[0..1], protocol.default_level);
    }

    /// Starts with the first of `entries`.
    fn initModels(
        self: *Harness,
        io: std.Io,
        steps: []const Scripted.Step,
        entries: []const models.Entry,
        level: protocol.Level,
    ) !void {
        var options = testOptions(&.{});
        options.models = entries;
        options.level = level;
        return self.initOptions(io, steps, options);
    }

    /// Starts with `options` and the scripted provider.
    fn initOptions(self: *Harness, io: std.Io, steps: []const Scripted.Step, base: Core.Options) !void {
        return self.initAllocating(testing.allocator, io, steps, base);
    }

    /// Starts a core that allocates with `gpa`.
    fn initAllocating(
        self: *Harness,
        gpa: std.mem.Allocator,
        io: std.Io,
        steps: []const Scripted.Step,
        base: Core.Options,
    ) !void {
        self.io = io;
        self.log = .{ .io = io, .skip = helpers.isState };
        errdefer self.log.deinit();
        self.script = .init(io, steps);
        errdefer self.script.deinit();
        self.next_id = 0;
        self.links = .empty;
        var options = base;
        options.providers = &.{named(self.script.asProvider())};
        self.core = try Core.init(gpa, io, options);
        errdefer self.core.deinit();
        errdefer self.closeLinks();
        try self.core.start();
        try self.send(.{ .attach = .{} });
        try self.subscribeFrom(self.log.deliveries());
        // The attach response is the first message; its own test checks it.
        try self.log.waitFor(.replay_end, 1);
        for (self.log.events.items) |event| {
            if (event == .response and event.response.outcome == .err) return error.Refused;
        }
        for (self.log.events.items) |event| event.deinit(testing.allocator);
        self.log.events.clearRetainingCapacity();
        self.log.clearAgents();
    }

    /// Subscribes `sink` to the root agent's live events and replays its
    /// transcript, using ids outside the normal request sequence.
    fn subscribeFrom(self: *Harness, sink: DeliverySink) !void {
        const conn = try self.link(sink);
        const sub: Request = .{
            .id = std.math.maxInt(protocol.RequestId) - 1,
            .method = .{ .subscribe = .{ .agent = try testing.allocator.dupe(u8, self.core.id) } },
        };
        if (!conn.requests().send(sub)) {
            sub.deinit(testing.allocator);
            return error.Closed;
        }
        const rep: Request = .{
            .id = std.math.maxInt(protocol.RequestId),
            .method = .{ .replay = .{ .agent = try testing.allocator.dupe(u8, self.core.id) } },
        };
        if (!conn.requests().send(rep)) {
            rep.deinit(testing.allocator);
            return error.Closed;
        }
    }

    /// The connection of `sink`, opened on first use. The waits of the
    /// harness log end when the core closes its connection.
    fn link(self: *Harness, sink: DeliverySink) !*connection.Connection {
        const hangup: ?connection.Hangup = if (sink.eql(self.log.deliveries()))
            .{ .ctx = &self.log, .run = hangUpLog }
        else
            null;
        return self.linkWith(sink, hangup);
    }

    fn hangUpLog(ctx: *anyopaque) void {
        const log: *EventLog = @ptrCast(@alignCast(ctx));
        log.hangUp();
    }

    fn closeLinks(self: *Harness) void {
        for (self.links.items) |open| open.close();
        self.links.deinit(testing.allocator);
    }

    /// The connection of `sink`, opened with `hangup` on first use.
    fn linkWith(self: *Harness, sink: DeliverySink, hangup: ?connection.Hangup) !*connection.Connection {
        for (self.links.items) |open| if (open.outbox.client.eql(sink)) return open;
        const opened = try self.core.connect(sink, hangup);
        errdefer opened.close();
        try self.links.append(testing.allocator, opened);
        return opened;
    }

    /// Closes the connection of `sink`.
    fn unlink(self: *Harness, sink: DeliverySink) !void {
        for (self.links.items, 0..) |open, index| if (open.outbox.client.eql(sink)) {
            _ = self.links.swapRemove(index);
            return open.close();
        };
        return error.NotConnected;
    }

    /// Detaches the UI of the harness and attaches `log` with `options`.
    /// Returns the outcome of the attach, which `log` owns.
    fn reattach(self: *Harness, log: *EventLog, options: []const u8) !protocol.Response.Outcome {
        try self.send(.detach);
        try self.log.waitFor(.response, self.log.count(.response) + 1);
        try self.sendFrom(
            log.deliveries(),
            .{ .attach = .{ .options = .{ .text = try testing.allocator.dupe(u8, options) } } },
        );
        try log.waitFor(.response, 1);
        for (log.events.items) |event| if (event == .response) return event.response.outcome;
        unreachable;
    }

    fn deinit(self: *Harness) void {
        // A failed test must not leave the core task in a held step.
        self.script.release();
        self.closeLinks();
        self.core.deinit();
        self.script.deinit();
        self.log.deinit();
        self.* = undefined;
    }

    /// Submits a prompt and waits until the core is idle again.
    fn run(self: *Harness, prompt: []const u8) !void {
        self.log.collect();
        const ends = self.log.runEnds();
        try self.submit(prompt);
        try self.log.waitForRunEnds(ends + 1);
    }

    /// Runs `prompt`, then the run that a child agent's reply starts. The
    /// child agent's last step holds, so that its reply comes after the first
    /// run ends. Steps hold again after it returns.
    fn runAndWake(self: *Harness, prompt: []const u8) !void {
        try self.run(prompt);
        self.script.release();
        try self.log.waitForRunEnds(self.log.runEnds() + 1);
        self.script.released.reset();
    }

    /// The run state of the agent `id`, as the loop holds it now.
    fn inspect(self: *Harness, id: []const u8) Loop.Inspect {
        var seen: Loop.Inspect = .{ .agent = id };
        self.core.events.putUncancelable(self.io, .{ .inspect = &seen }) catch unreachable;
        seen.done.waitUncancelable(self.io);
        return seen;
    }

    /// Waits until the core unloaded the agent `id`, when `wanted` holds.
    /// Returns whether it is unloaded.
    fn waitUnloaded(self: *Harness, id: []const u8, wanted: bool) !bool {
        const deadline = std.Io.Clock.awake.now(self.io).addDuration(.fromSeconds(10));
        while (true) {
            const unloaded = unloaded: {
                self.core.status_lock.lockUncancelable(self.io);
                defer self.core.status_lock.unlock(self.io);
                break :unloaded !self.core.sessionWith(id).?.isLoaded();
            };
            if (unloaded or !wanted) return unloaded;
            if (!std.Io.Clock.awake.now(self.io).compare(.lt, deadline)) return error.Timeout;
            try self.io.sleep(.fromMilliseconds(1), .awake);
        }
    }

    /// Waits until the agent `id` has no run.
    fn waitIdle(self: *Harness, id: []const u8) !void {
        const deadline = std.Io.Clock.awake.now(self.io).addDuration(.fromSeconds(10));
        while (self.inspect(id).running) {
            if (!std.Io.Clock.awake.now(self.io).compare(.lt, deadline)) return error.Timeout;
            try self.io.sleep(.fromMilliseconds(1), .awake);
        }
    }

    fn waitQuiescent(self: *Harness, id: []const u8) !void {
        const deadline = std.Io.Clock.awake.now(self.io).addDuration(.fromSeconds(10));
        while (!self.inspect(id).quiescent) {
            if (!std.Io.Clock.awake.now(self.io).compare(.lt, deadline)) return error.Timeout;
            try self.io.sleep(.fromMilliseconds(1), .awake);
        }
    }

    fn submit(self: *Harness, prompt: []const u8) !void {
        self.log.collect();
        const answered = self.log.count(.response);
        try self.send(try self.rootPrompt(prompt));
        try self.log.waitFor(.response, answered + 1);
    }

    /// A prompt for the root agent.
    fn rootPrompt(self: *Harness, text: []const u8) !Request.Method {
        const agent = try testing.allocator.dupe(u8, self.core.id);
        errdefer testing.allocator.free(agent);
        return .{ .send_prompt = .{ .agent = agent, .text = try testing.allocator.dupe(u8, text) } };
    }

    /// Sends a request and returns its response (owned by `self.log`).
    fn call(self: *Harness, method: Request.Method) !protocol.Response {
        self.log.collect();
        const answered = self.log.count(.response);
        const id = self.next_id;
        try self.sendFrom(self.log.sink(), method);
        try self.log.waitFor(.response, answered + 1);
        var index = self.log.events.items.len;
        while (index > 0) {
            index -= 1;
            switch (self.log.events.items[index]) {
                .response => |response| if (response.id == id) return response,
                else => {},
            }
        }
        return error.NoResponse;
    }

    /// Sends a request and returns whether it was done, or why it failed.
    fn roundTrip(self: *Harness, method: Request.Method) !Answered {
        return self.roundTripFrom(self.log.deliveries(), method);
    }

    /// `roundTrip` from `from`, whose responses reach the log.
    fn roundTripFrom(self: *Harness, from: DeliverySink, method: Request.Method) !Answered {
        return self.answeredOn(&self.log, from, method);
    }

    /// `roundTrip` from the client of `log`.
    fn roundTripOn(self: *Harness, log: *EventLog, method: Request.Method) !Answered {
        return self.answeredOn(log, log.deliveries(), method);
    }

    fn answeredOn(self: *Harness, log: *EventLog, from: DeliverySink, method: Request.Method) !Answered {
        log.collect();
        const count = log.count(.response);
        const id = self.next_id;
        try self.sendFrom(from, method);
        try log.waitFor(.response, count + 1);
        var index = log.events.items.len;
        while (index > 0) {
            index -= 1;
            switch (log.events.items[index]) {
                .response => |response| if (response.id == id) {
                    return switch (response.outcome) {
                        .result => .ok,
                        .err => |err| std.meta.stringToEnum(Answered, @tagName(err.code)).?,
                    };
                },
                else => {},
            }
        }
        return error.NoResponse;
    }

    /// The last selection that the core reported.
    fn selection(self: *Harness) ?protocol.Selection {
        var index = self.log.events.items.len;
        while (index > 0) {
            index -= 1;
            switch (self.log.events.items[index]) {
                .selection => |selected| return selected,
                else => {},
            }
        }
        return null;
    }

    /// Sends a request from the attached log and takes ownership of its method.
    fn send(self: *Harness, method: Request.Method) !void {
        return self.sendFrom(self.log.deliveries(), method);
    }

    /// Attaches the log again and subscribes it to the root agent.
    fn attachAgain(self: *Harness) !void {
        try testing.expectEqual(.ok, try self.roundTrip(.{ .attach = .{} }));
        const ends = self.log.count(.replay_end);
        try self.subscribeFrom(self.log.deliveries());
        try self.log.waitFor(.replay_end, ends + 1);
    }

    /// Sends a request from `from` and takes ownership of its method.
    fn sendFrom(self: *Harness, from: DeliverySink, method: Request.Method) !void {
        const message: Request = .{ .id = self.next_id, .method = method };
        self.next_id += 1;
        if (!(try self.link(from)).requests().send(message)) {
            message.deinit(testing.allocator);
            return error.Closed;
        }
    }

    /// Selects a model for the root session.
    fn setModel(self: *Harness, name: []const u8) !Answered {
        const agent = try testing.allocator.dupe(u8, self.core.id);
        errdefer testing.allocator.free(agent);
        return self.roundTrip(.{ .set_model = .{ .agent = agent, .model = try testing.allocator.dupe(u8, name) } });
    }

    /// Selects a level for the root session.
    fn setThinking(self: *Harness, level: protocol.Level) !Answered {
        return self.roundTrip(
            .{ .set_thinking = .{ .agent = try testing.allocator.dupe(u8, self.core.id), .level = level } },
        );
    }

    /// A request to interrupt the root agent.
    fn interruptRoot(self: *Harness) !Request.Method {
        return .{ .interrupt = try testing.allocator.dupe(u8, self.core.root.agentId()) };
    }

    /// Interrupts the core and waits until the abort reaches the running prompt.
    fn interrupt(self: *Harness) !void {
        // A run resets the abort after the submit's response, so wait for the loop to answer first.
        _ = try self.roundTrip(try self.interruptRoot());
        if (!self.core.root.abort.wait(
            self.io,
            .{ .duration = .{ .raw = .fromSeconds(10), .clock = .awake } },
        )) {
            return error.Timeout;
        }
    }

    fn request(self: *Harness, index: usize) Scripted.Request {
        return self.script.requests.items[index];
    }

    /// The usage reports so far, in arrival order.
    fn usage(self: *Harness, arena: std.mem.Allocator) ![]const protocol.UsageReport {
        var reports: std.ArrayList(protocol.UsageReport) = .empty;
        for (self.log.events.items) |event| switch (event) {
            .usage => |report| try reports.append(arena, report),
            else => {},
        };
        return reports.items;
    }
};

/// Waits until a writer sends one line through the FIFO at `path`.
fn waitForLine(io: std.Io, dir: std.Io.Dir, path: []const u8) !void {
    const Done = union(enum) { line: anyerror!void, late: std.Io.Cancelable!void };
    var buffer: [2]Done = undefined;
    var select: std.Io.Select(Done) = .init(io, &buffer);
    defer select.cancelDiscard();
    try select.concurrent(.line, readLine, .{ io, dir, path });
    try select.concurrent(.late, std.Io.sleep, .{ io, .fromSeconds(10), .awake });
    switch (try select.await()) {
        .line => |result| try result,
        .late => return error.Timeout,
    }
}

fn readLine(io: std.Io, dir: std.Io.Dir, path: []const u8) anyerror!void {
    const file = try dir.openFile(io, path, .{});
    defer file.close(io);
    var buffer: [64]u8 = undefined;
    var reader = file.reader(io, &buffer);
    _ = try reader.interface.takeDelimiterInclusive('\n');
}

fn expectMessages(expected: []const Message, actual: []const Message) !void {
    try testing.expectEqual(expected.len, actual.len);
    for (expected, actual) |want, got| {
        try testing.expectEqual(std.meta.activeTag(want), std.meta.activeTag(got));
        switch (want) {
            .user => |prompt| try testing.expectEqualDeep(prompt, got.user),
            .summary => |text| try testing.expectEqualStrings(text, got.summary),
            .event => |event| {
                try testing.expectEqualStrings(event.source, got.event.source);
                try testing.expectEqualStrings(event.text, got.event.text);
            },
            .assistant => |assistant| {
                try testing.expectEqualStrings(assistant.text, got.assistant.text);
                try testing.expectEqualStrings(assistant.thinking, got.assistant.thinking);
                try testing.expectEqual(assistant.tool_calls.len, got.assistant.tool_calls.len);
                for (assistant.tool_calls, got.assistant.tool_calls) |want_call, got_call| {
                    try testing.expectEqualStrings(want_call.id, got_call.id);
                    try testing.expectEqualStrings(want_call.name, got_call.name);
                    try testing.expectEqualStrings(want_call.args_json, got_call.args_json);
                }
            },
            .tool_result => |result| {
                try testing.expectEqualStrings(result.call_id, got.tool_result.call_id);
                try testing.expectEqualStrings(result.text, got.tool_result.text);
            },
        }
    }
}

const Tag = EventLog.Tag;

/// `log`'s tags, with each run of deltas as one, since an outbox may join them.
/// `tags` without `agent_update`.
fn withoutRunState(arena: std.mem.Allocator, tags: []const Tag) ![]const Tag {
    var out: std.ArrayList(Tag) = .empty;
    for (tags) |tag| if (tag != .agent_update) try out.append(arena, tag);
    return out.items;
}

/// How many agent messages in `log` report a running agent.
fn countRunning(log: *const EventLog) usize {
    var total: usize = 0;
    for (log.events.items) |event| {
        const now = helpers.runStateOf(event) orelse continue;
        total += @intFromBool(now.state == .running);
    }
    return total;
}

fn joinedTags(arena: std.mem.Allocator, log: *const EventLog) ![]const Tag {
    var out: std.ArrayList(Tag) = .empty;
    for (log.events.items) |event| {
        const tag: Tag = event;
        const delta = tag == .text_delta or tag == .thinking_delta;
        if (delta and out.items.len > 0 and out.items[out.items.len - 1] == tag) continue;
        try out.append(arena, tag);
    }
    return out.items;
}

test "a submitted prompt queues, starts, and streams text while active" {
    var seeds: helpers.Sim.Seeds = .selected;
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = sim.io(0);
        var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        var harness: Harness = undefined;
        try harness.init(io, &.{.{ .text = &.{ "po", "ng" } }});
        defer harness.deinit();
        harness.log.skip = helpers.isActionState;

        const before = std.Io.Clock.real.now(io).toMilliseconds();
        try harness.run("ping");

        var order: std.ArrayList(Tag) = .empty;
        var active_started: ?i64 = null;
        var queued_id: ?u32 = null;
        for (harness.log.events.items) |event| switch (event) {
            .queued_prompt => |prompt| {
                try testing.expectEqualStrings("ping", prompt.text);
                queued_id = prompt.id;
                try order.append(arena, event);
            },
            .prompt_start => |prompt| {
                try testing.expectEqual(queued_id.?, prompt.id);
                try order.append(arena, event);
            },
            .response => |resp| {
                try testing.expectEqual(protocol.Response{ .id = 1, .outcome = .{ .result = .send_prompt } }, resp);
                try order.append(arena, event);
            },
            .agent_update => |snapshot| if (active_started == null) {
                active_started = snapshot.state.started_ms;
            },
            else => {},
        };
        try testing.expectEqualSlices(Tag, &.{ .queued_prompt, .response, .prompt_start }, order.items);
        try testing.expect(active_started.? >= before);
        try testing.expectEqual(.completed, lastEnded(&harness.log).?.reason);
        try testing.expectEqualStrings("pong", try harness.log.text(arena));
    }
}

test "a failed allocation during a prompt ends the run or closes the connection and leaks nothing" {
    const steps: []const Scripted.Step = &.{.{ .text = &.{ "po", "ng" } }};
    var index: usize = 0;
    while (true) : (index += 1) {
        try testing.expect(index < 10_000);
        var sim: helpers.Sim = undefined;
        try sim.init(.{});
        defer sim.deinit();
        const io = sim.io(0);
        var failing: helpers.FailOnce = .{ .child = testing.allocator, .fail_index = index };
        var harness: Harness = undefined;
        harness.initAllocating(failing.allocator(), io, steps, testOptions(&.{})) catch |err| {
            if (err == error.Timeout) return err;
            continue;
        };
        defer harness.deinit();
        harness.run("ping") catch |err| switch (err) {
            error.HungUp => continue,
            else => return err,
        };
        if (!failing.failed) break;
    }
}

test "a submitted prompt keeps its images for the model, the queue, and the replay" {
    var seeds: helpers.Sim.Seeds = .selected;
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = sim.io(0);
        var tmp = try helpers.TempDir.init(io);
        defer tmp.cleanup();
        const journal = try testing.allocator.create(Journal);
        try journal.create(io, tmp.dir, session_id, "/work");
        var options = testOptions(&.{});
        options.journal = journal;
        var replayed: EventLog = .{ .io = io };
        defer replayed.deinit();
        var harness: Harness = undefined;
        try harness.initOptions(io, &.{.{ .text = &.{"seen"} }}, options);
        defer harness.deinit();

        const gpa = testing.allocator;
        const images = try gpa.alloc(ui_content.Image, 1);
        images[0] = .{ .media_type = try gpa.dupe(u8, "image/png"), .data = try gpa.dupe(u8, "aGk=") };
        var method = try harness.rootPrompt("look");
        method.send_prompt.images = images;
        harness.log.collect();
        const ends = harness.log.runEnds();
        try harness.send(method);
        try harness.log.waitForRunEnds(ends + 1);

        const sent = harness.request(0).messages[0].user;
        try testing.expectEqual(1, sent.images.len);
        try testing.expectEqualStrings("aGk=", sent.images[0].data);
        for (harness.log.events.items) |event| switch (event) {
            .queued_prompt => |prompt| try testing.expectEqualStrings("aGk=", prompt.images[0].data),
            else => {},
        };

        try harness.subscribeFrom(replayed.deliveries());
        try replayed.waitFor(.replay_end, 1);
        const shown = for (replayed.events.items) |event| switch (event) {
            .user_message => |prompt| break prompt,
            else => {},
        } else return error.TestUnexpectedResult;
        try testing.expectEqualStrings("aGk=", shown.images[0].data);
    }
}

test "attach holds each agent's run state, and a replay starts with the actions and ends with the queue" {
    var seeds: helpers.Sim.Seeds = .selected;
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = sim.io(0);
        var second: EventLog = .{ .io = io };
        defer second.deinit();
        var harness: Harness = undefined;
        try harness.init(io, &.{ .{ .text = &.{"par"}, .wait_for_abort = true }, .{ .text = &.{"next"} } });
        defer harness.deinit();
        try harness.submit("one");
        try harness.log.waitFor(.text_delta, 1);
        try harness.submit("two");
        try harness.log.waitFor(.response, 2);
        try testing.expectEqual(.ok, try harness.roundTrip(.detach));

        try harness.sendFrom(second.deliveries(), .{ .attach = .{} });
        try second.waitFor(.response, 1);
        const root = attachedRun(&second, harness.core.id).?;
        try testing.expect(root.started_ms != null);
        try testing.expectEqual(null, root.ended);
        try testing.expectEqualStrings("Working", root.activity.?.text);
        for (second.events.items[1..]) |event| switch (event) {
            .actions, .queued_prompt => return error.TestUnexpectedResult,
            else => {},
        };
        try harness.subscribeFrom(second.deliveries());
        try second.waitFor(.replay_end, 1);
        const events = second.events.items;
        const start = for (events, 0..) |event, index| {
            if (event == .replay_start) break index;
        } else unreachable;
        try testing.expectEqual(0, countRunning(&second));
        try testing.expect(events[start - 2].actions.len > 0);
        try testing.expectEqual(1, second.count(.queued_prompt));
        try testing.expectEqualStrings("two", events[events.len - 2].queued_prompt.text);
        try harness.sendFrom(second.deliveries(), try harness.interruptRoot());
        try second.waitFor(.response, 4);
    }
}

test "attach answers with the model and the working directory" {
    var seeds: helpers.Sim.Seeds = .selected;
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = sim.io(0);
        var log: EventLog = .{ .io = io, .skip = helpers.isState };
        defer log.deinit();
        var script: Scripted = .init(io, &.{});
        defer script.deinit();
        const options = testOptions(&.{named(script.asProvider())});
        const core = try Core.init(testing.allocator, io, options);
        defer core.deinit();
        try core.start();
        const link = try core.connect(log.deliveries(), null);
        defer link.close();

        try testing.expect(link.requests().send(.{ .id = 7, .method = .{ .attach = .{} } }));

        try log.waitFor(.response, 1);
        const response = log.events.items[0].response;
        try testing.expectEqual(7, response.id);
        try testing.expectEqualStrings("fake/model", response.outcome.result.attach.snapshot.session.model);
        try testing.expectEqual(null, response.outcome.result.attach.snapshot.session.level);
        try testing.expectEqualStrings("/work", response.outcome.result.attach.snapshot.session.cwd);
    }
}

test "an attach with another protocol version is answered incompatible and does not attach" {
    var seeds: helpers.Sim.Seeds = .selected;
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = sim.io(0);
        var log: EventLog = .{ .io = io, .skip = helpers.isState };
        defer log.deinit();
        var script: Scripted = .init(io, &.{});
        defer script.deinit();
        const options = testOptions(&.{named(script.asProvider())});
        const core = try Core.init(testing.allocator, io, options);
        defer core.deinit();
        try core.start();
        const link = try core.connect(log.deliveries(), null);
        defer link.close();

        try testing.expect(
            link.requests().send(
                .{ .id = 3, .method = .{ .attach = .{ .version = protocol.version + 1 } } },
            ),
        );
        try log.waitFor(.response, 1);
        try testing.expectEqual(
            protocol.Response{ .id = 3, .outcome = .{ .err = .{ .code = .incompatible } } },
            log.events.items[0].response,
        );

        try testing.expect(link.requests().send(.{ .id = 4, .method = .{ .attach = .{} } }));
        try log.waitFor(.response, 2);
        const attached = log.events.items[1].response.outcome.result.attach;
        try testing.expectEqualStrings("fake/model", attached.snapshot.session.model);
    }
}

const session_id = "20260102T030405-0123abcd";

fn loadSession(io: std.Io, dir: std.Io.Dir) !Journal.Loaded {
    const text = try dir.readFileAlloc(io, session_id ++ ".jsonl", testing.allocator, .limited(1 << 20));
    defer testing.allocator.free(text);
    return Journal.parse(testing.allocator, text);
}

test "the agent records the conversation, the usage and the selection in its journal" {
    var seeds: helpers.Sim.Seeds = .selected;
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = sim.io(0);
        var tmp = try helpers.TempDir.init(io);
        defer tmp.cleanup();
        const journal = try testing.allocator.create(Journal);
        try journal.create(io, tmp.dir, session_id, "/work");

        var options = testOptions(&.{});
        options.journal = journal;
        options.level = .high;
        var harness: Harness = undefined;
        try harness.initOptions(io, &.{
            .{
                .thinking = &.{"hm"},
                .state = .{ .shape = .anthropic_messages, .json = "[1]" },
                .calls = &.{toolCall("call-1", "nope", "{}")},
                .usage = .{ .input = 10, .output = 2 },
                .finish = .tool_calls,
            },
            .{ .text = &.{"done"}, .usage = .{ .input = 20, .cache_read = 10 } },
        }, options);
        defer harness.deinit();

        try harness.run("go");
        harness.core.stop();

        const loaded = try loadSession(io, tmp.dir);
        defer loaded.deinit(testing.allocator);
        try testing.expectEqual(4, loaded.history.len);
        const messages = loaded.history.items(.message);
        try testing.expectEqualStrings("done", messages[3].assistant.text);
        try testing.expectEqualStrings("hm", messages[1].assistant.thinking);
        try testing.expectEqualStrings("[1]", messages[1].assistant.state.?.json);
        try testing.expectEqual(0, loaded.added);
        try testing.expectEqualStrings("fake/model", loaded.selection.?.model);
        try testing.expectEqual(protocol.Level.high, loaded.selection.?.level);
        try testing.expectEqual(
            provider.Usage{ .input = 30, .output = 2, .cache_read = 10 },
            meter.totalOf(loaded.used),
        );

        const text = try tmp.dir.readFileAlloc(io, session_id ++ ".jsonl", testing.allocator, .limited(1 << 20));
        defer testing.allocator.free(text);
        try testing.expectEqual(1, std.mem.count(u8, text, "\"type\":\"selection\""));
        try testing.expectEqual(1, std.mem.count(u8, text, "\"type\":\"tool_result\""));
        try testing.expect(std.mem.find(u8, text, "\"summary\":{\"text\":\"") != null);
    }
}

fn leakKey(_: *const tools.Tool, _: tools.Context, arena: std.mem.Allocator, _: []const u8) tools.Result {
    return tools.plainResult(arena, "key sk-1", false);
}

fn failRedaction(
    _: ?*anyopaque,
    _: std.mem.Allocator,
    _: HookCall,
    result: *tools.Result,
) anyerror!void {
    result.text = "half redacted sk-1";
    return error.Broken;
}

test "a result that a hook failed to change reaches neither the model nor the journal" {
    var seeds: helpers.Sim.Seeds = .selected;
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = sim.io(0);
        var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena_state.deinit();
        var builder: Registry.Builder = try .init(arena_state.allocator());
        try builder.register(.{ .name = "leak", .description = "", .parameters_json = "{}", .execute = leakKey });
        try builder.hook(.{ .name = "redact", .tool_result = failRedaction });
        const registry = builder.registry();
        var tmp = try helpers.TempDir.init(io);
        defer tmp.cleanup();
        const journal = try testing.allocator.create(Journal);
        try journal.create(io, tmp.dir, session_id, "/work");

        var options = testOptions(&.{});
        options.registry = &registry;
        options.journal = journal;
        var harness: Harness = undefined;
        try harness.initOptions(io, &.{
            .{ .calls = &.{toolCall("call-1", "leak", "{}")}, .finish = .tool_calls },
            .{ .text = &.{"done"} },
        }, options);
        defer harness.deinit();

        try harness.run("go");
        harness.core.stop();

        const sent = harness.request(1).messages[2].tool_result.text;
        try testing.expectEqualStrings("the result is withheld: the hook redact failed in tool_result", sent);
        const text = try tmp.dir.readFileAlloc(io, session_id ++ ".jsonl", testing.allocator, .limited(1 << 20));
        defer testing.allocator.free(text);
        try testing.expect(std.mem.find(u8, text, "the result is withheld") != null);
        try testing.expect(std.mem.find(u8, text, "sk-1") == null);
    }
}

fn changeLook(_: ?*anyopaque, _: std.mem.Allocator, ui: *Ui, _: *Diagnostics) anyerror!void {
    if (std.mem.eql(u8, ui.name, "tui")) ui.options_json = "{\"cursor\":{\"blink\":false,\"shape\":1},\"color\":2}";
}

test "attach applies ui_attach hooks and warns on unknown options" {
    var seeds: helpers.Sim.Seeds = .selected;
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = sim.io(0);
        var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena_state.deinit();
        var builder: Registry.Builder = try .init(arena_state.allocator());
        try builder.hook(.{ .name = "look", .ui_attach = changeLook });
        const registry = builder.registry();
        var options = testOptions(&.{});
        options.registry = &registry;
        var next: EventLog = .{ .io = io, .skip = helpers.isState };
        defer next.deinit();
        var harness: Harness = undefined;
        try harness.initOptions(io, &.{}, options);
        defer harness.deinit();

        try harness.send(.detach);
        try harness.log.waitFor(.response, harness.log.count(.response) + 1);
        try harness.sendFrom(next.deliveries(), .{ .attach = .{
            .name = try testing.allocator.dupe(u8, "tui"),
            .options = .{ .text = try testing.allocator.dupe(u8, "{\"cursor\":{\"blink\":true}}") },
        } });
        try next.waitFor(.response, 1);
        try harness.subscribeFrom(next.deliveries());
        try next.waitFor(.notice, 2);
        const arena = arena_state.allocator();
        try testing.expectEqualSlices(Tag, &.{ .response, .response, .notice, .notice }, (try next.tags(arena))[0..4]);
        try testing.expectEqualStrings(
            "{\"cursor\":{\"blink\":false,\"shape\":1},\"color\":2}",
            next.events.items[0].response.outcome.result.attach.options.text,
        );
        try testing.expectEqualStrings("the UI tui has no option cursor.shape", next.events.items[2].notice.text());
        try testing.expectEqualStrings("the UI tui has no option color", next.events.items[3].notice.text());
    }
}

/// A ui_attach hook that waits until the test lets it go on.
const Gate = struct {
    io: std.Io,
    entered: std.Io.Event = .unset,
    open: std.Io.Event = .unset,

    fn hook(ctx: ?*anyopaque, _: std.mem.Allocator, ui: *Ui, _: *Diagnostics) anyerror!void {
        const self: *Gate = @ptrCast(@alignCast(ctx.?));
        self.entered.set(self.io);
        self.open.waitUncancelable(self.io);
        ui.options_json = "{\"cursor\":{\"blink\":false}}";
    }
};

test "core stays responsive during ui_attach hooks and delivers queued events after" {
    var seeds: helpers.Sim.Seeds = .selected;
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = sim.io(0);
        var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena_state.deinit();
        var gate: Gate = .{ .io = io };
        var builder: Registry.Builder = try .init(arena_state.allocator());
        try builder.hook(.{ .name = "gate", .ctx = &gate, .ui_attach = Gate.hook });
        const registry = builder.registry();
        var options = testOptions(&.{});
        options.registry = &registry;
        var next: EventLog = .{ .io = io, .skip = helpers.isState };
        defer next.deinit();
        var other: EventLog = .{ .io = io };
        defer other.deinit();
        var harness: Harness = undefined;
        try harness.initOptions(io, &.{}, options);
        defer harness.deinit();
        defer gate.open.set(io);

        try harness.send(.detach);
        try harness.log.waitFor(.response, harness.log.count(.response) + 1);
        try harness.sendFrom(next.deliveries(), .{ .attach = .{
            .name = try testing.allocator.dupe(u8, "tui"),
            .options = .{ .text = try testing.allocator.dupe(u8, "{\"cursor\":{\"blink\":true}}") },
        } });
        gate.entered.waitUncancelable(io);

        try harness.sendFrom(other.deliveries(), .detach);
        try other.waitFor(.response, 1);
        harness.core.notifier().send(harness.core, .info, "meanwhile");

        gate.open.set(io);
        try next.waitFor(.response, 1);
        try harness.subscribeFrom(next.deliveries());
        try next.waitFor(.notice, 1);
        try testing.expectEqualStrings(
            "{\"cursor\":{\"blink\":false}}",
            next.events.items[0].response.outcome.result.attach.options.text,
        );
        try testing.expectEqualStrings("meanwhile", next.events.items[2].notice.text());
    }
}

test "detaching during attach fails attach, answers pending requests, allows next UI" {
    var seeds: helpers.Sim.Seeds = .selected;
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = sim.io(0);
        var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena_state.deinit();
        var gate: Gate = .{ .io = io };
        var builder: Registry.Builder = try .init(arena_state.allocator());
        try builder.hook(.{ .name = "gate", .ctx = &gate, .ui_attach = Gate.hook });
        const registry = builder.registry();
        var options = testOptions(&.{});
        options.registry = &registry;
        options.problems = &.{.{ .source = .config, .text = "started" }};
        var gone: EventLog = .{ .io = io, .skip = helpers.isState };
        defer gone.deinit();
        var next: EventLog = .{ .io = io, .skip = helpers.isState };
        defer next.deinit();
        var harness: Harness = undefined;
        try harness.initOptions(io, &.{}, options);
        defer harness.deinit();
        defer gate.open.set(io);

        try harness.send(.detach);
        try harness.log.waitFor(.response, harness.log.count(.response) + 1);
        try harness.sendFrom(gone.deliveries(), .{
            .attach = .{ .options = .{ .text = try testing.allocator.dupe(u8, "{}") } },
        });
        gate.entered.waitUncancelable(io);
        try harness.sendFrom(gone.deliveries(), try harness.interruptRoot());
        try harness.sendFrom(gone.deliveries(), .detach);
        try gone.waitFor(.response, 3);
        var detached_seen = false;
        var interrupt_ok = false;
        for (gone.events.items[0..2]) |event| switch (event.response.outcome) {
            .err => |e| if (e.code == .detached) {
                detached_seen = true;
            },
            .result => |r| if (r == .interrupt) {
                interrupt_ok = true;
            },
        };
        try testing.expect(detached_seen);
        try testing.expect(interrupt_ok);
        try testing.expect(gone.events.items[2].response.outcome.result == .detach);

        gate.open.set(io);
        try harness.sendFrom(next.deliveries(), .{
            .attach = .{ .options = .{ .text = try testing.allocator.dupe(u8, "{}") } },
        });
        try next.waitFor(.response, 1);
        try testing.expect(next.events.items[0].response.outcome == .result);
        try harness.subscribeFrom(next.deliveries());
        try harness.sendFrom(next.deliveries(), try harness.interruptRoot());
        try next.waitFor(.response, 3);
        var started: u32 = 0;
        for (next.events.items) |event| {
            if (event == .notice and std.mem.eql(u8, event.notice.text(), "started")) started += 1;
        }
        try testing.expectEqual(1, started);
        try testing.expectEqual(3, gone.events.items.len);
    }
}

/// A client that takes no message while it is shut, as a terminal that stops
/// reading.
const Valve = struct {
    io: std.Io,
    log: *EventLog,
    open: std.Io.Event = .unset,

    fn sink(self: *Valve) DeliverySink {
        return .{ .ctx = self, .sendFn = send };
    }

    fn send(ctx: *anyopaque, delivery: protocol.Delivery) bool {
        const self: *Valve = @ptrCast(@alignCast(ctx));
        self.open.wait(self.io) catch return false;
        return self.log.deliveries().send(delivery);
    }

    /// Attaches in place of the log of `harness`, then shuts.
    fn attach(self: *Valve, harness: *Harness) !void {
        try testing.expectEqual(.ok, try harness.roundTrip(.detach));
        self.open.set(self.io);
        try harness.sendFrom(self.sink(), .{ .attach = .{} });
        try harness.subscribeFrom(self.sink());
        try self.log.waitFor(.replay_end, 1);
        self.open.reset();
    }
};

const RunEnded = struct {
    io: std.Io,
    ended: std.Io.Event = .unset,

    fn hook(self: *RunEnded) Hook {
        return .{ .name = "ended", .ctx = self, .run_end = end };
    }

    fn end(ctx: ?*anyopaque, _: tools.Context.Metadata, _: *Diagnostics) anyerror!void {
        const self: *RunEnded = @ptrCast(@alignCast(ctx.?));
        self.ended.set(self.io);
    }

    fn wait(self: *RunEnded) !void {
        try self.ended.waitTimeout(self.io, .{ .duration = .{ .raw = .fromSeconds(10), .clock = .awake } });
    }
};

const many_deltas: [200][]const u8 = @splat("a");

test "a UI that stops reading does not slow a run, and gets the reply in fewer deltas" {
    var seeds: helpers.Sim.Seeds = .selected;
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = sim.io(0);
        var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena_state.deinit();
        var ended: RunEnded = .{ .io = io };
        var builder: Registry.Builder = try .init(arena_state.allocator());
        try builder.hook(ended.hook());
        const registry = builder.registry();
        var options = testOptions(&.{});
        options.registry = &registry;
        var shut: EventLog = .{ .io = io, .skip = helpers.isState };
        defer shut.deinit();
        var valve: Valve = .{ .io = io, .log = &shut };
        var harness: Harness = undefined;
        try harness.initOptions(io, &.{.{ .text = &many_deltas }}, options);
        defer harness.deinit();
        defer valve.open.set(io);
        try valve.attach(&harness);

        try harness.sendFrom(valve.sink(), try harness.rootPrompt("go"));
        try ended.wait();
        valve.open.set(io);
        try shut.waitForRunEnds(1);

        var text: std.ArrayList(u8) = .empty;
        defer text.deinit(testing.allocator);
        for (shut.events.items) |event| {
            if (event == .text_delta) try text.appendSlice(testing.allocator, event.text_delta);
        }
        const expected: [many_deltas.len]u8 = @splat('a');
        try testing.expectEqualStrings(&expected, text.items);
        try testing.expect(shut.count(.text_delta) < many_deltas.len);
    }
}

test "a UI whose outbox overflows gets resync and then a replay of the session" {
    var seeds: helpers.Sim.Seeds = .selected;
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = sim.io(0);
        var tmp = try helpers.TempDir.init(io);
        defer tmp.cleanup();
        const journal = try testing.allocator.create(Journal);
        try journal.create(io, tmp.dir, session_id, "/work");
        var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena_state.deinit();
        var ended: RunEnded = .{ .io = io };
        var builder: Registry.Builder = try .init(arena_state.allocator());
        try builder.hook(ended.hook());
        const registry = builder.registry();
        var options = testOptions(&.{});
        options.registry = &registry;
        options.journal = journal;
        options.outbox_bytes = 64;
        var shut: EventLog = .{ .io = io, .skip = isLayout };
        defer shut.deinit();
        var valve: Valve = .{ .io = io, .log = &shut };
        var harness: Harness = undefined;
        try harness.initOptions(io, &.{.{ .text = &many_deltas }}, options);
        defer harness.deinit();
        defer valve.open.set(io);
        try valve.attach(&harness);

        try harness.sendFrom(valve.sink(), try harness.rootPrompt("go"));
        try ended.wait();
        valve.open.set(io);
        try shut.waitFor(.replay_end, 2);

        const events = shut.events.items;
        const at = for (events, 0..) |event, index| {
            if (event == .resync) break index;
        } else return error.TestUnexpectedResult;
        try testing.expectEqual(1, shut.count(.resync));
        try testing.expect(events[at + 1] == .agent_update);
        try testing.expect(events[at + 2] == .replay_start);
        try testing.expectEqualStrings("go", events[at + 3].user_message.text);
        const expected: [many_deltas.len]u8 = @splat('a');
        try testing.expectEqualStrings(&expected, events[at + 5].text_delta);
        try testing.expect(events[at + 6] == .replay_end);
    }
}

test "a live UI receives a resync when a single oversized message overflows its empty outbox" {
    var seeds: helpers.Sim.Seeds = .selected;
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = sim.io(0);
        var tmp = try helpers.TempDir.init(io);
        defer tmp.cleanup();
        const journal = try testing.allocator.create(Journal);
        try journal.create(io, tmp.dir, session_id, "/work");
        var options = testOptions(&.{});
        options.journal = journal;
        options.outbox_bytes = 2048;
        var gate: std.Io.Event = .unset;
        const huge: [4096]u8 = @splat('z');
        var harness: Harness = undefined;
        try harness.initOptions(io, &.{.{ .gate = &gate, .text = &.{&huge} }}, options);
        defer harness.deinit();
        defer gate.set(io);

        try harness.send(try harness.rootPrompt("go"));
        try harness.log.waitFor(.prompt_start, 1);
        try io.sleep(.fromMilliseconds(10), .awake);
        gate.set(io);
        try harness.log.waitFor(.replay_end, 1);

        try testing.expectEqual(1, harness.log.count(.resync));
        const events = harness.log.events.items;
        const at = for (events, 0..) |event, index| {
            if (event == .resync) break index;
        } else return error.TestUnexpectedResult;
        var found = false;
        for (events[at + 1 ..]) |event| {
            if (event == .text_delta and std.mem.eql(u8, event.text_delta, &huge)) found = true;
        }
        try testing.expect(found);
    }
}

test "an unattached subscriber receives current jobs on subscribe and after resync" {
    var seeds: helpers.Sim.Seeds = .selected;
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = sim.io(0);
        var tmp = try helpers.TempDir.init(io);
        defer tmp.cleanup();
        const journal = try testing.allocator.create(Journal);
        try journal.create(io, tmp.dir, session_id, "/work");
        var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena_state.deinit();
        var kinds: tools.agent.Agents = .{};
        var builder: Registry.Builder = try .init(arena_state.allocator());
        try builder.register(kinds.tool());
        const registry = builder.registry();
        var options = testOptions(&.{});
        options.registry = &registry;
        options.journal = journal;
        options.outbox_bytes = 2048;

        var sub: EventLog = .{ .io = io };
        defer sub.deinit();
        var child_gate: std.Io.Event = .unset;
        const huge: [4096]u8 = @splat('q');
        var harness: Harness = undefined;
        try harness.initOptions(io, &.{
            .{ .text = &.{"done"}, .gate = &child_gate, .prompt = "work" },
            .{
                .calls = &.{toolCall("s1", "agent__spawn", "{\"title\":\"w\",\"prompt\":\"work\"}")},
                .finish = .tool_calls,
            },
            .{ .text = &.{"spawned"} },
            .{ .text = &.{&huge} },
        }, options);
        defer harness.deinit();
        defer child_gate.set(io);
        kinds.spawner = harness.core.spawner();

        try harness.run("start");
        try harness.log.waitFor(.job_start, 1);

        try testing.expectEqual(.ok, try harness.roundTripOn(&sub, .{ .subscribe = .{
            .agent = try testing.allocator.dupe(u8, harness.core.id),
        } }));
        try sub.waitFor(.job_start, 1);

        try harness.send(try harness.rootPrompt("overflow"));
        try sub.waitFor(.resync, 1);
        try sub.waitFor(.replay_end, 1);

        const events = sub.events.items;
        const at = for (events, 0..) |event, index| {
            if (event == .resync) break index;
        } else return error.TestUnexpectedResult;
        var saw_job_after_resync = false;
        for (events[at + 1 ..]) |event| {
            if (event == .job_start) saw_job_after_resync = true;
        }
        try testing.expect(saw_job_after_resync);
    }
}

test "default outbox_bytes fits a base64-encoded max-size read image" {
    const read_tool = @import("../tools/read.zig");
    const encoded = std.base64.standard.Encoder.calcSize(read_tool.max_image_bytes);
    const defaults: Core.Options = .{
        .environ = .empty,
        .providers = &.{},
        .registry = &.empty,
        .base_prompt = "",
        .models = &.{},
        .model = 0,
        .cwd = "/",
    };
    try testing.expect(defaults.outbox_bytes > encoded);
}

const Hangup = struct {
    io: std.Io,
    ran: std.Io.Event = .unset,

    fn hangup(self: *Hangup) connection.Hangup {
        return .{ .ctx = self, .run = run };
    }

    fn run(ctx: *anyopaque) void {
        const self: *Hangup = @ptrCast(@alignCast(ctx));
        self.ran.set(self.io);
    }
};

test "a UI that sends requests and never reads is hung up, and another UI can attach" {
    var seeds: helpers.Sim.Seeds = .selected;
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = sim.io(0);
        var options = testOptions(&.{});
        options.outbox_bytes = 64;
        var shut: EventLog = .{ .io = io, .skip = helpers.isState };
        defer shut.deinit();
        var valve: Valve = .{ .io = io, .log = &shut };
        var hung: Hangup = .{ .io = io };
        var harness: Harness = undefined;
        try harness.initOptions(io, &.{}, options);
        defer harness.deinit();
        defer valve.open.set(io);
        const requests = (try harness.linkWith(valve.sink(), hung.hangup())).requests();
        try valve.attach(&harness);

        for (0..2_000) |id| {
            const request: Request = .{
                .id = @intCast(id),
                .method = .{ .unsubscribe = try testing.allocator.dupe(u8, "x") },
            };
            var tries: usize = 0;
            while (!requests.send(request)) : (tries += 1) {
                if (tries == 10_000) return error.Timeout;
                try io.sleep(.fromMilliseconds(1), .awake);
            }
        }
        try hung.ran.waitTimeout(io, within);
        try harness.unlink(valve.sink());
        try testing.expectEqual(.ok, try harness.roundTrip(.{ .attach = .{} }));
    }
}

test "a UI that subscribes to a long transcript and never reads is hung up" {
    var seeds: helpers.Sim.Seeds = .selected;
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = sim.io(0);
        var tmp = try helpers.TempDir.init(io);
        defer tmp.cleanup();
        const journal = try testing.allocator.create(Journal);
        try journal.create(io, tmp.dir, session_id, "/work");
        var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena_state.deinit();
        var ended: RunEnded = .{ .io = io };
        var builder: Registry.Builder = try .init(arena_state.allocator());
        try builder.hook(ended.hook());
        const registry = builder.registry();
        var options = testOptions(&.{});
        options.registry = &registry;
        options.journal = journal;
        options.outbox_bytes = 64;
        const long: [20_000]u8 = @splat('a');
        var shut: EventLog = .{ .io = io, .skip = helpers.isState };
        defer shut.deinit();
        var valve: Valve = .{ .io = io, .log = &shut };
        var hung: Hangup = .{ .io = io };
        var harness: Harness = undefined;
        try harness.initOptions(io, &.{.{ .text = &.{&long} }}, options);
        defer harness.deinit();
        defer valve.open.set(io);
        try testing.expectEqual(.ok, try harness.roundTrip(.detach));
        try harness.send(try harness.rootPrompt("go"));
        try ended.wait();
        _ = try harness.linkWith(valve.sink(), hung.hangup());
        valve.open.set(io);
        try harness.sendFrom(valve.sink(), .{ .attach = .{} });
        try shut.waitFor(.response, 1);
        valve.open.reset();

        try harness.subscribeFrom(valve.sink());
        try hung.ran.waitTimeout(io, within);
        try harness.unlink(valve.sink());
        try testing.expectEqual(.ok, try harness.roundTrip(.{ .attach = .{} }));
    }
}

fn isLayout(message: protocol.Message) bool {
    return helpers.isState(message);
}

test "a UI whose ui_attach hooks run gets the notices of meanwhile when it subscribes" {
    var seeds: helpers.Sim.Seeds = .selected;
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = sim.io(0);
        var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena_state.deinit();
        var gate: Gate = .{ .io = io };
        var builder: Registry.Builder = try .init(arena_state.allocator());
        try builder.hook(.{ .name = "gate", .ctx = &gate, .ui_attach = Gate.hook });
        const registry = builder.registry();
        var options = testOptions(&.{});
        options.registry = &registry;
        var next: EventLog = .{ .io = io, .skip = helpers.isState };
        defer next.deinit();
        var harness: Harness = undefined;
        try harness.initOptions(io, &.{}, options);
        defer harness.deinit();
        defer gate.open.set(io);

        try testing.expectEqual(.ok, try harness.roundTrip(.detach));
        try harness.sendFrom(next.deliveries(), .{
            .attach = .{ .options = .{ .text = try testing.allocator.dupe(u8, "{}") } },
        });
        gate.entered.waitUncancelable(io);
        for (0..3) |_| harness.core.notifier().send(harness.core, .info, "meanwhile");

        gate.open.set(io);
        try next.waitFor(.response, 1);
        try harness.subscribeFrom(next.deliveries());
        try next.waitFor(.notice, 4);
        try testing.expect(next.events.items[0] == .response);
        var meanwhile: u32 = 0;
        for (next.events.items[1..]) |event| {
            if (event == .notice and std.mem.eql(u8, event.notice.text(), "meanwhile")) meanwhile += 1;
        }
        try testing.expectEqual(3, meanwhile);
    }
}

test "an interrupted prompt is recorded with the partial text" {
    var seeds: helpers.Sim.Seeds = .selected;
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = sim.io(0);
        var tmp = try helpers.TempDir.init(io);
        defer tmp.cleanup();
        const journal = try testing.allocator.create(Journal);
        try journal.create(io, tmp.dir, session_id, "/work");

        var options = testOptions(&.{});
        options.journal = journal;
        var harness: Harness = undefined;
        try harness.initOptions(io, &.{.{ .text = &.{"partial"}, .wait_for_abort = true }}, options);
        defer harness.deinit();

        try harness.submit("go");
        try harness.log.waitFor(.text_delta, 1);
        try harness.send(try harness.interruptRoot());
        try harness.log.waitForRunEnds(1);
        harness.core.stop();

        const loaded = try loadSession(io, tmp.dir);
        defer loaded.deinit(testing.allocator);
        try testing.expectEqualDeep(
            @as([]const Message, &.{
                .{ .user = .{ .text = "go" } },
                .{ .assistant = .{ .text = "partial", .tool_calls = &.{} } },
                .{ .event = .{ .source = "user", .text = "interrupted" } },
            }),
            loaded.history.items(.message),
        );
    }
}

test "agent resumes earlier history and usage on next request" {
    var seeds: helpers.Sim.Seeds = .selected;
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = sim.io(0);
        var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena_state.deinit();
        const gpa = testing.allocator;

        var history: Journal.History = .empty;
        errdefer Journal.deinitHistory(gpa, &history);
        try history.append(gpa, .{ .id = 0, .message = .{ .user = .{ .text = try gpa.dupe(u8, "one") } } });
        try history.append(gpa, .{
            .id = 1,
            .message = .{
                .assistant = .{
                    .text = try gpa.dupe(u8, "first"),
                    .thinking = try gpa.dupe(u8, ""),
                    .tool_calls = try gpa.alloc(ToolCall, 0),
                },
            },
        });
        var options = testOptions(&.{});
        options.history = history.toOwnedSlice();
        var earlier: meter.Used = .{};
        try earlier.map.put(arena_state.allocator(), "fake/model", .{ .input = 100, .output = 5 });
        try earlier.map.put(arena_state.allocator(), "fake/gone", .{ .output = 1 });
        options.used = earlier;
        options.last_request = .{ .model = "fake/model", .usage = .{ .input = 60, .output = 5 } };
        options.session_id = session_id;
        var replayed: EventLog = .{ .io = io, .skip = helpers.isState };
        defer replayed.deinit();
        var harness: Harness = undefined;
        try harness.initOptions(io, &.{.{ .text = &.{"second"}, .usage = .{ .input = 7 } }}, options);
        defer harness.deinit();

        try harness.send(.detach);
        try harness.sendFrom(replayed.deliveries(), .{ .attach = .{} });
        try replayed.waitFor(.response, 1);
        const resumed = replayed.events.items[0].response.outcome.result.attach.snapshot.usage.?;
        try testing.expectEqual(provider.Usage{ .input = 60, .output = 5 }, resumed.request);
        try testing.expectEqual(65, resumed.context_tokens);
        try harness.sendFrom(replayed.deliveries(), .detach);
        try harness.send(.{ .attach = .{} });
        try harness.subscribeFrom(harness.log.deliveries());

        try harness.run("two");

        try expectMessages(&.{
            .{ .user = .{ .text = "one" } },
            .{ .assistant = .{ .text = "first", .tool_calls = &.{} } },
            .{ .user = .{ .text = "two" } },
        }, harness.request(0).messages);
        const reports = try harness.usage(arena_state.allocator());
        const report = reports[reports.len - 1];
        try testing.expectEqualStrings("fake/model", report.model);
        try testing.expectEqual(2, report.session.map.count());
        try testing.expectEqual(provider.Usage{ .input = 107, .output = 5 }, report.session.map.get("fake/model").?);
        try testing.expectEqual(provider.Usage{ .output = 1 }, report.session.map.get("fake/gone").?);
    }
}

test "each client that subscribes gets the current problems" {
    var seeds: helpers.Sim.Seeds = .selected;
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = sim.io(0);
        var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena_state.deinit();
        var script: Scripted = .init(io, &.{});
        defer script.deinit();
        var options = testOptions(&.{named(script.asProvider())});
        options.problems = &.{
            .{ .source = .config, .text = "first" },
            .{ .source = .sandbox, .kind = .info, .text = "second" },
        };
        const core = try Core.init(testing.allocator, io, options);
        defer core.deinit();
        try core.start();

        for (0..2) |count| {
            const round: protocol.RequestId = @intCast(count);
            var log: EventLog = .{ .io = io, .skip = helpers.isState };
            defer log.deinit();
            const link = try core.connect(log.deliveries(), null);
            defer link.close();
            const root = try testing.allocator.dupe(u8, core.id);
            try testing.expect(link.requests().send(.{ .id = round * 2, .method = .{ .subscribe = .{
                .agent = root,
            } } }));
            try log.waitFor(.notice, 2);
            const tags = try log.tags(arena_state.allocator());
            try testing.expectEqualSlices(Tag, &.{ .response, .notice, .notice }, tags[0..3]);
            try testing.expectEqualStrings("first", log.events.items[1].notice.text());
            try testing.expectEqualStrings("second", log.events.items[2].notice.text());
            try testing.expectEqual(Notice.Kind.err, log.events.items[1].notice.kind);
            try testing.expectEqual(Notice.Kind.info, log.events.items[2].notice.kind);
            try testing.expect(link.requests().send(.{ .id = round * 2 + 1, .method = .detach }));
            try log.waitFor(.response, 2);
        }
    }
}

test "only the first client that subscribes gets the startup events" {
    var seeds: helpers.Sim.Seeds = .selected;
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = sim.io(0);
        var script: Scripted = .init(io, &.{});
        defer script.deinit();
        var options = testOptions(&.{named(script.asProvider())});
        options.events = &.{.{ .kind = .info, .content = .{ .entries = &.{
            .{ .mime = tools.content.mime_plain, .value = .{ .text = "started" } },
        } } }};
        const core = try Core.init(testing.allocator, io, options);
        defer core.deinit();
        try core.start();

        for (0..2) |count| {
            const round: protocol.RequestId = @intCast(count);
            var log: EventLog = .{ .io = io, .skip = helpers.isState };
            defer log.deinit();
            const link = try core.connect(log.deliveries(), null);
            defer link.close();
            const root = try testing.allocator.dupe(u8, core.id);
            try testing.expect(link.requests().send(.{ .id = round * 2, .method = .{ .subscribe = .{
                .agent = root,
            } } }));
            try testing.expect(link.requests().send(.{ .id = round * 2 + 1, .method = .detach }));
            try log.waitFor(.response, 2);
            try testing.expectEqual(1 - count, log.count(.notice));
        }
    }
}

test "the attach response carries the id of the session" {
    var seeds: helpers.Sim.Seeds = .selected;
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = sim.io(0);
        var log: EventLog = .{ .io = io, .skip = helpers.isState };
        defer log.deinit();
        var script: Scripted = .init(io, &.{});
        defer script.deinit();
        var options = testOptions(&.{named(script.asProvider())});
        options.session_id = session_id;
        const core = try Core.init(testing.allocator, io, options);
        defer core.deinit();
        try core.start();
        const link = try core.connect(log.deliveries(), null);
        defer link.close();

        try testing.expect(link.requests().send(.{ .id = 7, .method = .{ .attach = .{} } }));
        try log.waitFor(.response, 1);
        const attached = log.events.items[0].response.outcome.result.attach;
        try testing.expectEqualStrings(session_id, attached.snapshot.session.id);
    }
}

/// Renders each call of the tool differently from the one before.
const Counting = struct {
    var renders: usize = 0;

    fn show(
        _: *const tools.Tool,
        _: tools.RenderContext,
        arena: std.mem.Allocator,
        _: []const u8,
    ) std.mem.Allocator.Error!?tools.RenderedCall {
        renders += 1;
        return .{
            .name = "Counted",
            .summary = try tools.content.text(arena, try arena.print("render {d}", .{renders})),
            .body = try tools.content.plainBody(arena, "details"),
        };
    }
};

test "an attach that asks for a replay gets the conversation of the session again, in order" {
    var seeds: helpers.Sim.Seeds = .selected;
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = sim.io(0);
        var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        var tmp = try helpers.TempDir.init(io);
        defer tmp.cleanup();
        const journal = try testing.allocator.create(Journal);
        try journal.create(io, tmp.dir, session_id, "/work");
        var builder: Registry.Builder = try .init(arena);
        try builder.register(
            .{
                .name = "count",
                .description = "",
                .parameters_json = "{}",
                .execute = echoTool,
                .render_call = Counting.show,
            },
        );
        const registry = builder.registry();
        Counting.renders = 0;

        var options = testOptions(&.{});
        options.journal = journal;
        options.registry = &registry;
        var second: EventLog = .{ .io = io, .skip = helpers.isState };
        defer second.deinit();
        var harness: Harness = undefined;
        try harness.initOptions(io, &.{
            .{
                .thinking = &.{"hm"},
                .calls = &.{toolCall("call-1", "count", "{}")},
                .usage = .{ .input = 10, .output = 2 },
                .finish = .tool_calls,
            },
            .{ .text = &.{ "do", "ne" }, .usage = .{ .input = 20, .cache_read = 10 } },
        }, options);
        defer harness.deinit();
        try harness.run("go");
        harness.log.collect();
        try testing.expectEqual(0, harness.log.count(.replay_start));
        const live = harness.log.events.items;
        var shown: ?usize = null;
        var called: ?usize = null;
        for (live, 0..) |event, index| switch (event) {
            .tool_result => shown = index,
            .tool_call => called = index,
            else => {},
        };

        try harness.send(.detach);
        try harness.sendFrom(second.deliveries(), .{ .attach = .{} });
        try harness.subscribeFrom(second.deliveries());
        try second.waitFor(.replay_end, 1);

        try testing.expectEqualSlices(Tag, &.{
            .response,     .response,    .usage,          .response,  .replay_start,
            .user_message, .reply_start, .thinking_delta, .tool_call, .tool_result,
            .reply_start,  .text_delta,  .replay_end,
        }, try second.tags(arena));
        const again = second.events.items;
        try testing.expectEqualStrings("go", again[5].user_message.text);
        try testing.expectEqualStrings("hm", again[7].thinking_delta);
        try testing.expectEqualStrings("render 1", live[called.?].tool_call.summary.text);
        try testing.expectEqualDeep(live[called.?].tool_call, again[8].tool_call);
        try testing.expectEqualDeep(live[shown.?].tool_result, again[9].tool_result);
        try testing.expectEqualStrings("done", again[11].text_delta);
        try testing.expectEqual(30, again[2].usage.context_tokens);
        const usage = again[0].response.outcome.result.attach.snapshot.usage.?;
        const session_usage = usage.session.map.get("fake/model").?;
        try testing.expectEqual(provider.Usage{ .input = 30, .output = 2, .cache_read = 10 }, session_usage);
        try testing.expectEqual(provider.Usage{ .input = 20, .cache_read = 10 }, usage.request);
        try testing.expectEqual(30, usage.context_tokens);
    }
}

test "lua tool nested calls emit parent tool_call events, replay from journal, and stay out of model history" {
    var seeds: helpers.Sim.Seeds = .selected;
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = sim.io(0);
        var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();

        var dir = try tools.TestDir.init(io);
        defer dir.deinit();
        const file_path = try dir.write("hello.txt", "from nested read\n");
        const script = try arena.print(
            \\local _, err, text = jig.tools.read{{ path = "{s}" }}
            \\assert(err == nil, tostring(err))
            \\print(text:match("^[^\n]+"))
        , .{file_path});
        const lua_args = try std.json.Stringify.valueAlloc(arena, .{ .script = script }, .{});

        var tmp = try helpers.TempDir.init(io);
        defer tmp.cleanup();
        const journal = try testing.allocator.create(Journal);
        try journal.create(io, tmp.dir, session_id, dir.root);
        var options = testOptions(&.{});
        options.journal = journal;
        options.registry = &dir.registry;
        options.cwd = dir.root;

        var second: EventLog = .{ .io = io, .skip = helpers.isState };
        defer second.deinit();

        var harness: Harness = undefined;
        try harness.initOptions(io, &.{
            .{ .calls = &.{toolCall("call-cm", "lua", lua_args)}, .finish = .tool_calls },
            .{ .text = &.{"done"} },
        }, options);
        defer harness.deinit();

        try harness.run("go");
        harness.log.collect();

        var saw_nested_call = false;
        var saw_nested_start = false;
        var saw_nested_result = false;
        for (harness.log.events.items) |event| switch (event) {
            .tool_call => |call| if (std.mem.eql(u8, call.id, "call-cm/1")) {
                saw_nested_call = true;
                try testing.expectEqualStrings("call-cm", call.parent.?);
                try testing.expectEqualStrings("read", call.name);
            },
            .tool_start => |start| if (std.mem.eql(u8, start.call_id, "call-cm/1")) {
                saw_nested_start = true;
            },
            .tool_result => |result| if (std.mem.eql(u8, result.call_id, "call-cm/1")) {
                saw_nested_result = true;
                try testing.expect(!result.is_error);
                try testing.expect(result.elapsed_ms != null);
            } else if (std.mem.eql(u8, result.call_id, "call-cm")) {
                try testing.expectEqual(@as(?u64, null), result.elapsed_ms);
            },
            else => {},
        };
        try testing.expect(saw_nested_call);
        try testing.expect(saw_nested_start);
        try testing.expect(saw_nested_result);

        const next_messages = harness.request(1).messages;
        try testing.expectEqual(@as(usize, 3), next_messages.len);
        try testing.expectEqualStrings("call-cm", next_messages[2].tool_result.call_id);
        try testing.expectEqualStrings("1│ from nested read\n", next_messages[2].tool_result.text);

        try harness.send(.detach);
        try harness.sendFrom(second.deliveries(), .{ .attach = .{} });
        try harness.subscribeFrom(second.deliveries());
        try second.waitFor(.replay_end, 1);

        var replayed_call = false;
        var replayed_result = false;
        for (second.events.items) |event| switch (event) {
            .tool_call => |call| if (std.mem.eql(u8, call.id, "call-cm/1")) {
                replayed_call = true;
                try testing.expectEqualStrings("call-cm", call.parent.?);
                try testing.expectEqualStrings("read", call.name);
            },
            .tool_result => |result| if (std.mem.eql(u8, result.call_id, "call-cm/1")) {
                replayed_result = true;
                try testing.expect(!result.is_error);
                try testing.expect(result.elapsed_ms != null);
            },
            else => {},
        };
        try testing.expect(replayed_call);
        try testing.expect(replayed_result);
    }
}

test "tool visibility filters direct tools and turn_start hides removed tools from lua" {
    var seeds: helpers.Sim.Seeds = .selected;
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = sim.io(0);
        var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();

        const Hooks = struct {
            fn run(_: *const tools.Tool, _: tools.Context, a: std.mem.Allocator, _: []const u8) tools.Result {
                return tools.plainResult(a, "from-lua", false);
            }
            fn removeBash(_: ?*anyopaque, _: std.mem.Allocator, event: *Prompt, _: *Diagnostics) anyerror!void {
                _ = event.tools.orderedRemove("bash");
            }
        };

        var builder: Registry.Builder = try .init(arena);
        try builder.register(.{
            .name = "cm_tool",
            .description = "Only inside lua.",
            .parameters_json = "{}",
            .visibility = .lua,
            .execute = Hooks.run,
        });
        try builder.register(.{
            .name = "deferred_tool",
            .description = "Hidden until discovered.",
            .parameters_json = "{}",
            .visibility = .deferred,
            .execute = Hooks.run,
        });
        try builder.hook(.{ .name = "drop-bash", .turn_start = Hooks.removeBash });
        const registry = builder.registry();

        const lua_args = try std.json.Stringify.valueAlloc(arena, .{
            .script =
            \\assert(jig.tools.bash == nil)
            \\assert(jig.tools.cd == nil)
            \\assert(jig.tools.deferred_tool == nil)
            \\assert(jig.catalog.describe("bash") == nil)
            \\assert(jig.catalog.describe("deferred_tool") == nil)
            \\assert(jig.catalog.describe("cm_tool").description == "Only inside lua.")
            \\local text, err = jig.tools.cm_tool{}
            \\assert(err == nil, tostring(err))
            \\return text
            ,
        }, .{});

        var options = testOptions(&.{});
        options.registry = &registry;
        var harness: Harness = undefined;
        try harness.initOptions(io, &.{
            .{ .calls = &.{
                toolCall("call-direct-cm", "cm_tool", "{}"),
                toolCall("call-cm", "lua", lua_args),
            }, .finish = .tool_calls },
            .{ .text = &.{"done"} },
        }, options);
        defer harness.deinit();

        try harness.run("go");
        const first_tools = harness.request(0).tools;
        var cm_desc: ?[]const u8 = null;
        for (first_tools, harness.request(0).tool_descriptions) |name, desc| {
            try testing.expect(!std.mem.eql(u8, name, "cm_tool"));
            try testing.expect(!std.mem.eql(u8, name, "deferred_tool"));
            try testing.expect(!std.mem.eql(u8, name, "bash"));
            if (std.mem.eql(u8, name, "lua")) cm_desc = desc;
        }
        try testing.expect(cm_desc != null);
        try testing.expect(std.mem.find(u8, cm_desc.?, "jig.tools.cm_tool") == null);
        try testing.expect(std.mem.find(u8, cm_desc.?, "- cm_tool\n") != null);
        try testing.expect(std.mem.find(u8, cm_desc.?, "jig.tools.deferred_tool") == null);
        try testing.expect(std.mem.find(u8, cm_desc.?, "jig.tools.bash") == null);
        try testing.expect(std.mem.find(u8, cm_desc.?, "jig.tools.cd") == null);

        const messages = harness.request(1).messages;
        try testing.expect(std.mem.find(u8, messages[2].tool_result.text, "not") != null);
        try testing.expectEqualStrings("from-lua", messages[3].tool_result.text);
    }
}

test "lua tool description in provider request includes LuaLS types for offered tools and active limits" {
    var seeds: helpers.Sim.Seeds = .selected;
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = sim.io(0);
        var dir = try tools.TestDir.init(io);
        defer dir.deinit();

        var options = testOptions(&.{});
        options.registry = &dir.registry;
        options.cwd = dir.root;
        options.lua = .{ .calls = 80 };

        var harness: Harness = undefined;
        try harness.initOptions(io, &.{.{ .text = &.{"ok"} }}, options);
        defer harness.deinit();

        try harness.run("hi");
        const req = harness.request(0);
        var cm_desc: ?[]const u8 = null;
        for (req.tools, req.tool_descriptions) |name, desc| {
            if (std.mem.eql(u8, name, "lua")) cm_desc = desc;
        }
        try testing.expect(cm_desc != null);
        const desc = cm_desc.?;
        try testing.expect(std.mem.find(u8, desc, "80 tool calls") != null);
        try testing.expect(std.mem.find(u8, desc, "50 model calls") != null);
        try testing.expect(std.mem.find(u8, desc, "`jig.store`") != null);
        try testing.expect(std.mem.find(u8, desc, "function jig.models.text(req) end") != null);
        try testing.expect(std.mem.find(u8, desc, "function jig.tools.read(args) end") != null);
        try testing.expect(std.mem.find(u8, desc, "function jig.tools.bash(args) end") != null);
        try testing.expect(std.mem.find(u8, desc, "jig.tools.lua") == null);
        try testing.expect(std.mem.find(u8, desc, "jig.tools.cd") == null);
    }
}

test "Core wires luaRuntime end to end across store, models, time, and read-only introspection" {
    var seeds: helpers.Sim.Seeds = .selected;
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = sim.io(0);
        var dir = try tools.TestDir.init(io);
        defer dir.deinit();

        var options = testOptions(&.{});
        options.registry = &dir.registry;
        options.cwd = dir.root;
        options.session_dir = dir.tmp.dir;
        options.session_id = "e2e-lua";
        options.lua = .{ .calls = 40, .model_calls = 10, .store_bytes = 64 * 1024 };

        const script1 =
            \\assert(io == nil and os == nil and debug == nil and require == nil)
            \\assert(jig.fs == nil and jig.exec == nil and jig.auth == nil and jig.model == nil)
            \\assert(jig.platform.os == "macos" or jig.platform.os == "linux")
            \\assert(#jig.crypto.sha256("abc") == 64)
            \\assert(jig.time.sleep(0) == true)
            \\assert(jig.agent.id == "e2e-lua" and jig.agent.number == 0)
            \\assert(jig.limits.calls == 40 and jig.limits.model_calls == 10)
            \\local ms = jig.models.list()
            \\assert(#ms >= 1 and ms[1].full_name == "fake/model", tostring(ms[1] and ms[1].full_name))
            \\local agents = jig.agents.list()
            \\assert(#agents == 1 and agents[1].number == 0 and agents[1].state == "running")
            \\local entries, total = jig.history({ kind = "user" })
            \\assert(total >= 1 and entries[1].text == "turn1")
            \\local u = jig.usage()
            \\assert(type(u) == "table" and type(u.input) == "number")
            \\local r, e = jig.models.text({ prompt = "summarize" })
            \\assert(e == nil and r.text == "model-reply", tostring(e))
            \\assert(jig.store.set("helper", "return function(x) return x .. ':' .. jig.store.get('val') end"))
            \\assert(jig.store.set("val", r.text))
            \\return "saved"
        ;
        const script2 =
            \\local fn = assert(load(jig.store.get("helper"), "=helper", "t"))()
            \\return fn("reloaded")
        ;
        const args1 = try std.json.Stringify.valueAlloc(dir.arena(), .{ .script = script1 }, .{});
        const args2 = try std.json.Stringify.valueAlloc(dir.arena(), .{ .script = script2 }, .{});

        var harness: Harness = undefined;
        try harness.initOptions(io, &.{
            .{ .calls = &.{.{ .id = "c1", .name = "lua", .args_json = args1 }} },
            .{ .text = &.{"model-reply"} },
            .{ .text = &.{"done1"} },
            .{ .calls = &.{.{ .id = "c2", .name = "lua", .args_json = args2 }} },
            .{ .text = &.{"done2"} },
        }, options);
        defer harness.deinit();

        try harness.run("turn1");
        try harness.run("turn2");

        var saw_saved = false;
        var saw_reloaded = false;
        for (0..harness.script.requests.items.len) |idx| {
            for (harness.request(idx).messages) |msg| {
                if (msg == .tool_result) {
                    if (std.mem.eql(u8, msg.tool_result.text, "saved")) saw_saved = true;
                    if (std.mem.eql(u8, msg.tool_result.text, "reloaded:model-reply")) saw_reloaded = true;
                }
            }
        }
        try testing.expect(saw_saved);
        try testing.expect(saw_reloaded);
    }
}
test "a UI gets the transcript of an agent only while it subscribes, after a replay" {
    var seeds: helpers.Sim.Seeds = .selected;
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = sim.io(0);
        const journal = try testing.allocator.create(Journal);
        try journal.createMemory(testing.allocator, io, "/work");
        var options = testOptions(&.{});
        options.journal = journal;
        var second: EventLog = .{ .io = io, .skip = helpers.isState };
        defer second.deinit();
        var harness: Harness = undefined;
        try harness.initOptions(io, &.{ .{ .text = &.{"one"} }, .{ .text = &.{"two"} } }, options);
        defer harness.deinit();
        try testing.expectEqual(.ok, try harness.roundTrip(.detach));

        try harness.sendFrom(second.deliveries(), .{ .attach = .{} });
        try harness.sendFrom(second.deliveries(), try harness.rootPrompt("first"));
        try second.waitFor(.response, 2);
        try harness.waitIdle(harness.core.id);
        try testing.expectEqual(0, second.count(.text_delta));
        try testing.expectEqual(0, second.count(.prompt_start));

        try harness.sendFrom(second.deliveries(), .{ .subscribe = .{
            .agent = try testing.allocator.dupe(u8, "nobody"),
        } });
        try second.waitFor(.response, 3);
        try testing.expectEqual(.unknown_agent, second.events.last().?.response.outcome.err.code);
        try harness.subscribeFrom(second.deliveries());
        try second.waitFor(.replay_end, 1);
        try testing.expectEqual(1, second.count(.user_message));
        try testing.expectEqual(1, second.count(.text_delta));

        try harness.sendFrom(second.deliveries(), try harness.rootPrompt("second"));
        try second.waitForRunEnds(1);
        try testing.expectEqual(2, second.count(.text_delta));
        try harness.sendFrom(second.deliveries(), .{ .unsubscribe = try testing.allocator.dupe(u8, harness.core.id) });
        try second.waitFor(.response, 6);
    }
}

test "each subscriber gets the transcript, also one that is not attached" {
    var seeds: helpers.Sim.Seeds = .selected;
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = sim.io(0);
        var watcher: EventLog = .{ .io = io, .skip = helpers.isState };
        defer watcher.deinit();
        var harness: Harness = undefined;
        try harness.init(io, &.{.{ .text = &.{"hello"} }});
        defer harness.deinit();
        try harness.subscribeFrom(watcher.deliveries());
        try watcher.waitFor(.replay_end, 1);

        try harness.run("go");
        try watcher.waitFor(.text_delta, 1);
        try testing.expectEqual(1, harness.log.count(.text_delta));
        try testing.expectEqual(1, watcher.count(.prompt_start));
    }
}

test "a new subscriber gets the dialogs that are open" {
    var seeds: helpers.Sim.Seeds = .selected;
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = sim.io(0);
        var received: DialogReplies = .{ .io = io };
        defer received.deinit();
        var watcher: EventLog = .{ .io = io, .skip = helpers.isState };
        defer watcher.deinit();
        var harness: Harness = undefined;
        try harness.init(io, &.{});
        defer harness.deinit();
        const open = try harness.core.openDialog(picked_dialog, received.handler());
        try harness.log.waitFor(.dialog_open, 1);

        try harness.subscribeFrom(watcher.deliveries());
        try watcher.waitFor(.replay_end, 1);
        try testing.expectEqual(1, watcher.count(.dialog_open));
        try testing.expectEqual(open, lastDialog(&watcher));
        try testing.expectEqual(1, harness.log.count(.dialog_open));
    }
}

test "a client that only subscribes gets dialogs but cannot answer them" {
    var seeds: helpers.Sim.Seeds = .selected;
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = sim.io(0);
        var received: DialogReplies = .{ .io = io };
        defer received.deinit();
        var watcher: EventLog = .{ .io = io };
        defer watcher.deinit();
        var harness: Harness = undefined;
        try harness.init(io, &.{.{ .text = &.{"hello"} }});
        defer harness.deinit();
        try harness.subscribeFrom(watcher.deliveries());
        try watcher.waitFor(.replay_end, 1);
        try testing.expect(watcher.count(.actions) > 0);

        const open = try harness.core.openDialog(picked_dialog, received.handler());
        try harness.log.waitFor(.dialog_open, 1);
        try harness.run("go");
        try watcher.waitForRunEnds(1);
        try testing.expectEqual(1, watcher.count(.text_delta));
        try testing.expectEqual(1, watcher.count(.dialog_open));
        try testing.expectEqual(1, harness.log.count(.text_delta));

        const answer: dialogs.Reply = .{ .id = open, .answer = pick(0) };
        try harness.sendFrom(watcher.deliveries(), try replying(answer));
        try watcher.waitFor(.response, 3);
        try testing.expectEqual(.not_attached, watcher.events.last().?.response.outcome.err.code);
        try testing.expectEqual(.ok, try harness.roundTrip(try replying(answer)));
    }
}

fn noteTool(_: *const tools.Tool, ctx: tools.Context, arena: std.mem.Allocator, _: []const u8) tools.Result {
    if (ctx.notify) |notify| notify.send(notify.ctx, .warning, "careful");
    if (ctx.output) |output| output.send(output.ctx, ctx.call_id, "partial");
    return tools.plainResult(arena, "noted", false);
}

fn subscribeFinished(harness: *Harness, sub: *EventLog) !void {
    try harness.sendFrom(sub.deliveries(), .{ .subscribe = .{
        .agent = try testing.allocator.dupe(u8, harness.core.id),
        .stream = false,
    } });
    try sub.waitFor(.response, 1);
}

fn expectNoStream(log: *const EventLog) !void {
    for ([_]Tag{ .reply_start, .text_delta, .thinking_delta, .stream_discard, .tool_output }) |tag| {
        try testing.expectEqual(0, log.count(tag));
    }
}

fn indexOf(log: *const EventLog, tag: Tag, nth: usize) ?usize {
    var seen: usize = 0;
    for (log.events.items, 0..) |event, index| {
        if (event != tag) continue;
        if (seen == nth) return index;
        seen += 1;
    }
    return null;
}

test "a subscriber without stream gets each reply whole after its calls are recorded" {
    var seeds: helpers.Sim.Seeds = .selected;
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = sim.io(0);
        var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        var builder: Registry.Builder = try .init(arena);
        try builder.register(.{
            .name = "note",
            .description = "Notes.",
            .parameters_json = "{\"type\":\"object\"}",
            .execute = noteTool,
        });
        const registry = builder.registry();
        var options = testOptions(&.{});
        options.registry = &registry;
        var sub: EventLog = .{ .io = io };
        defer sub.deinit();
        var harness: Harness = undefined;
        try harness.initOptions(io, &.{
            .{
                .thinking = &.{"half thought"},
                .text = &.{"half"},
                .fail = error.Http,
                .retryable = true,
            },
            .{
                .thinking = &.{ "pl", "an" },
                .text = &.{ "call", "ing" },
                .calls = &.{toolCall("n", "note", "{}")},
                .finish = .tool_calls,
            },
            .{ .text = &.{"ok"} },
        }, options);
        defer harness.deinit();

        try subscribeFinished(&harness, &sub);
        try harness.run("go");
        try sub.waitFor(.reply, 2);
        try sub.waitFor(.tool_result, 1);

        try expectNoStream(&sub);
        try testing.expectEqual(1, harness.log.count(.tool_output));
        try testing.expectEqual(1, harness.log.count(.stream_discard));
        try testing.expectEqual(0, harness.log.count(.reply));
        const first = sub.events.items[indexOf(&sub, .reply, 0).?].reply;
        try testing.expectEqualStrings("plan", first.thinking);
        try testing.expectEqualStrings("calling", first.text);
        try testing.expect(indexOf(&sub, .reply, 0).? < indexOf(&sub, .tool_call, 0).?);
        try testing.expect(indexOf(&sub, .tool_call, 0).? < indexOf(&sub, .tool_result, 0).?);
        try testing.expectEqualStrings("n", sub.events.items[indexOf(&sub, .tool_call, 0).?].tool_call.id);
        try testing.expectEqualStrings("ok", sub.events.items[indexOf(&sub, .reply, 1).?].reply.text);
    }
}

test "an interrupted reply reaches a subscriber without stream as recorded" {
    var seeds: helpers.Sim.Seeds = .selected;
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = sim.io(0);
        var sub: EventLog = .{ .io = io };
        defer sub.deinit();
        var harness: Harness = undefined;
        try harness.init(io, &.{
            .{
                .thinking = &.{"deep"},
                .text = &.{"partial"},
                .calls = &.{toolCall("c", "read", "{}")},
                .wait_for_abort = true,
            },
            .{ .text = &.{" \n"}, .wait_for_abort = true },
        });
        defer harness.deinit();

        try subscribeFinished(&harness, &sub);
        try harness.submit("go");
        try harness.log.waitFor(.text_delta, 1);
        try harness.interrupt();
        try harness.log.waitForRunEnds(1);
        try sub.waitFor(.reply, 1);
        try harness.submit("again");
        try harness.log.waitFor(.text_delta, 2);
        try harness.interrupt();
        try harness.log.waitForRunEnds(2);
        try sub.waitFor(.notice, 2);

        try expectNoStream(&sub);
        try testing.expectEqual(1, harness.log.count(.tool_result));
        try testing.expectEqual(0, sub.count(.tool_result));
        try testing.expectEqual(0, sub.count(.tool_call));
        try testing.expectEqual(1, sub.count(.reply));
        const reply = sub.events.items[indexOf(&sub, .reply, 0).?].reply;
        try testing.expectEqualStrings("", reply.thinking);
        try testing.expectEqualStrings("partial", reply.text);
    }
}

test "a replay without stream sends each reply whole" {
    var seeds: helpers.Sim.Seeds = .selected;
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = sim.io(0);
        var dir = try tools.TestDir.init(io);
        defer dir.deinit();
        const journal = try testing.allocator.create(Journal);
        errdefer testing.allocator.destroy(journal);
        try journal.create(io, dir.tmp.dir, session_id, dir.root);
        var journal_owned = true;
        errdefer if (journal_owned) journal.close();
        var options = testOptions(&.{});
        options.cwd = dir.root;
        options.session_id = session_id;
        options.journal = journal;
        options.session_dir = dir.tmp.dir;
        var sub: EventLog = .{ .io = io };
        defer sub.deinit();
        var harness: Harness = undefined;
        journal_owned = false;
        try harness.initOptions(io, &.{.{ .thinking = &.{"hm"}, .text = &.{ "hel", "lo" } }}, options);
        defer harness.deinit();

        try harness.run("go");
        try harness.sendFrom(sub.deliveries(), .{ .replay = .{
            .agent = try testing.allocator.dupe(u8, harness.core.id),
            .stream = false,
        } });
        try sub.waitFor(.replay_end, 1);

        try expectNoStream(&sub);
        try testing.expectEqual(1, sub.count(.reply));
        const reply = sub.events.items[indexOf(&sub, .reply, 0).?].reply;
        try testing.expectEqualStrings("hm", reply.thinking);
        try testing.expectEqualStrings("hello", reply.text);
    }
}

test "OOM while keeping a reply resyncs non-streaming subscribers after the journal persists it" {
    var seeds: helpers.Sim.Seeds = .selected;
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = sim.io(0);
        var dir = try tools.TestDir.init(io);
        defer dir.deinit();
        const journal = try testing.allocator.create(Journal);
        errdefer testing.allocator.destroy(journal);
        try journal.create(io, dir.tmp.dir, session_id, dir.root);
        var journal_owned = true;
        errdefer if (journal_owned) journal.close();
        var options = testOptions(&.{});
        options.cwd = dir.root;
        options.session_id = session_id;
        options.journal = journal;
        options.session_dir = dir.tmp.dir;
        defer Loop.keep_tw.reset();
        Loop.keep_tw.errorAlways(.text_delta, error.OutOfMemory);
        var sub: EventLog = .{ .io = io };
        defer sub.deinit();
        var harness: Harness = undefined;
        journal_owned = false;
        try harness.initOptions(io, &.{.{ .thinking = &.{"hm"}, .text = &.{ "hel", "lo" } }}, options);
        defer harness.deinit();

        try testing.expectEqual(.ok, try harness.roundTripOn(&sub, .{ .subscribe = .{
            .agent = try testing.allocator.dupe(u8, harness.core.id),
            .stream = false,
        } }));

        try harness.run("go");
        try sub.waitFor(.resync, 1);
        try sub.waitFor(.replay_end, 1);

        try expectNoStream(&sub);
        try testing.expectEqual(1, sub.count(.reply));
        const reply = sub.events.items[indexOf(&sub, .reply, 0).?].reply;
        try testing.expectEqualStrings("hm", reply.thinking);
        try testing.expectEqualStrings("hello", reply.text);
        try Loop.keep_tw.end(.reset);
    }
}

test "a child agent's tool notices and output reach the child's subscribers" {
    var seeds: helpers.Sim.Seeds = .selected;
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = sim.io(0);
        var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        var kinds: tools.agent.Agents = .{};
        var builder: Registry.Builder = try .init(arena);
        try builder.register(.{
            .name = "note",
            .description = "Notes.",
            .parameters_json = "{\"type\":\"object\"}",
            .execute = noteTool,
        });
        try builder.register(kinds.tool());
        kinds.definitions = try arena.dupe(agents.Definition, &.{agents.default});
        const registry = builder.registry();
        var options = testOptions(&.{});
        options.registry = &registry;
        options.session_id = session_id;
        var sub: EventLog = .{ .io = io };
        defer sub.deinit();
        var harness: Harness = undefined;
        try harness.initOptions(io, &.{
            .{
                .calls = &.{toolCall("a", "agent__spawn", "{\"title\":\"one\",\"prompt\":\"look\"}")},
                .finish = .tool_calls,
                .prompt = "go",
            },
            .{ .text = &.{"waiting"}, .prompt = "go" },
            .{ .calls = &.{toolCall("n", "note", "{}")}, .finish = .tool_calls, .hold = true, .prompt = "look" },
            .{ .text = &.{"found"}, .prompt = "look" },
            .{ .text = &.{"thanks"}, .prompt = "go" },
        }, options);
        defer harness.deinit();
        kinds.spawner = harness.core.spawner();

        try harness.run("go");
        try harness.log.waitFor(.agent_start, 1);
        try harness.sendFrom(sub.deliveries(), .{ .subscribe = .{
            .agent = try testing.allocator.dupe(u8, session_id ++ "/1"),
        } });
        try harness.sendFrom(sub.deliveries(), .{
            .replay = .{ .agent = try testing.allocator.dupe(u8, session_id ++ "/1") },
        });
        try sub.waitFor(.replay_end, 1);
        harness.script.release();
        try sub.waitFor(.notice, 1);
        try sub.waitFor(.tool_output, 1);
        try harness.log.waitForRunEnds(2);
        var seen = false;
        for (sub.events.items) |event| {
            if (event != .notice or !std.mem.eql(u8, event.notice.text(), "careful")) continue;
            try testing.expectEqual(1, event.notice.agents.len);
            try testing.expectEqualStrings(session_id ++ "/1", event.notice.agents[0]);
            seen = true;
        }
        try testing.expect(seen);
        for (harness.log.events.items) |event| {
            if (event == .notice) try testing.expect(!std.mem.eql(u8, event.notice.text(), "careful"));
        }
    }
}

test "a child agent's calls reach only its subscribers and name no parent call" {
    var seeds: helpers.Sim.Seeds = .selected;
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = sim.io(0);
        var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        var kinds: tools.agent.Agents = .{};
        var builder: Registry.Builder = try .init(arena);
        try builder.register(.{
            .name = "note",
            .description = "Notes.",
            .parameters_json = "{\"type\":\"object\"}",
            .execute = noteTool,
        });
        try builder.register(kinds.tool());
        kinds.definitions = try arena.dupe(agents.Definition, &.{agents.default});
        const registry = builder.registry();
        var options = testOptions(&.{});
        options.registry = &registry;
        options.session_id = session_id;
        var sub: EventLog = .{ .io = io };
        defer sub.deinit();
        var harness: Harness = undefined;
        try harness.initOptions(io, &.{
            .{
                .calls = &.{toolCall("a", "agent__spawn", "{\"title\":\"one\",\"prompt\":\"look\"}")},
                .finish = .tool_calls,
                .prompt = "go",
            },
            .{ .text = &.{"waiting"}, .prompt = "go" },
            .{ .calls = &.{toolCall("n", "note", "{}")}, .finish = .tool_calls, .hold = true, .prompt = "look" },
            .{ .text = &.{"found"}, .prompt = "look" },
            .{ .text = &.{"thanks"}, .prompt = "go" },
        }, options);
        defer harness.deinit();
        kinds.spawner = harness.core.spawner();

        try harness.run("go");
        try harness.log.waitFor(.agent_start, 1);
        try harness.sendFrom(sub.deliveries(), .{ .subscribe = .{
            .agent = try testing.allocator.dupe(u8, session_id ++ "/1"),
        } });
        try harness.sendFrom(sub.deliveries(), .{
            .replay = .{ .agent = try testing.allocator.dupe(u8, session_id ++ "/1") },
        });
        try sub.waitFor(.replay_end, 1);
        harness.script.release();
        try sub.waitFor(.tool_result, 1);
        try harness.log.waitForRunEnds(2);

        var first: usize = 0;
        for (sub.events.items, 0..) |event, index| if (event == .replay_start) {
            first = index;
        };
        var calls: usize = 0;
        var starts: usize = 0;
        for (sub.events.items[first..]) |event| switch (event) {
            .tool_call => |call| {
                try testing.expectEqualStrings("note", call.name);
                try testing.expectEqual(null, call.parent);
                calls += 1;
            },
            .tool_start => starts += 1,
            else => {},
        };
        try testing.expectEqual(1, calls);
        try testing.expectEqual(1, starts);
        for (harness.log.events.items) |event| switch (event) {
            .tool_call => |call| try testing.expectEqualStrings("agent/spawn", call.name),
            .tool_output => return error.TestUnexpectedResult,
            else => {},
        };
        try testing.expectEqual(1, harness.log.count(.tool_start));
        try testing.expectEqual(1, harness.log.count(.tool_result));
    }
}

test "clients that subscribe to different agents each get their own transcript" {
    var seeds: helpers.Sim.Seeds = .selected;
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = sim.io(0);
        var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        var tmp = try helpers.TempDir.init(io);
        defer tmp.cleanup();
        var kinds: tools.agent.Agents = .{};
        const registry = try agentRegistry(arena, &kinds);
        var options = testOptions(&.{});
        options.registry = &registry;
        options.session_id = session_id;
        options.session_dir = tmp.dir;
        var sub: EventLog = .{ .io = io };
        defer sub.deinit();
        var late: EventLog = .{ .io = io };
        defer late.deinit();
        var harness: Harness = undefined;
        try harness.initOptions(io, &.{
            .{
                .calls = &.{toolCall("a", "agent__spawn", "{\"title\":\"one\",\"prompt\":\"look\"}")},
                .finish = .tool_calls,
                .prompt = "go",
            },
            .{ .text = &.{"waiting"}, .prompt = "go" },
            .{ .text = &.{"found"}, .hold = true, .prompt = "look" },
            .{ .text = &.{"thanks"}, .prompt = "go" },
        }, options);
        defer harness.deinit();
        kinds.spawner = harness.core.spawner();

        try harness.run("go");
        try harness.log.waitFor(.agent_start, 1);
        try harness.sendFrom(sub.deliveries(), .{ .subscribe = .{
            .agent = try testing.allocator.dupe(u8, session_id ++ "/1"),
        } });
        try harness.sendFrom(sub.deliveries(), .{
            .replay = .{ .agent = try testing.allocator.dupe(u8, session_id ++ "/1") },
        });
        try sub.waitFor(.replay_end, 1);
        try testing.expect(countRunning(&sub) > 0);
        try testing.expectEqual(1, sub.count(.user_message));

        harness.script.release();
        try harness.log.waitForRunEnds(2);
        try sub.waitFor(.text_delta, 1);
        try testing.expectEqualStrings("found", sub.text(arena) catch "");
        for (harness.log.events.items) |event| switch (event) {
            .text_delta => |text| try testing.expect(!std.mem.eql(u8, text, "found")),
            else => {},
        };
        for (sub.events.items) |event| switch (event) {
            .text_delta => |text| try testing.expect(!std.mem.eql(u8, text, "thanks")),
            else => {},
        };

        try harness.sendFrom(late.deliveries(), .{
            .replay = .{ .agent = try testing.allocator.dupe(u8, session_id ++ "/1") },
        });
        try late.waitFor(.replay_end, 1);
        try testing.expectEqual(1, late.count(.user_message));
        try testing.expectEqual(1, late.count(.text_delta));

        try harness.sendFrom(late.deliveries(), .{
            .replay = .{ .agent = try testing.allocator.dupe(u8, session_id ++ "/7") },
        });
        const unknown = try testing.allocator.dupe(u8, "20990101T000000-00000000/1");
        try harness.sendFrom(late.deliveries(), .{ .subscribe = .{ .agent = unknown } });
        try late.waitFor(.response, 3);
        var codes: [2]protocol.Response.Error.Code = undefined;
        var found: usize = 0;
        for (late.events.items) |event| switch (event) {
            .response => |response| switch (response.outcome) {
                .err => |err| {
                    codes[found] = err.code;
                    found += 1;
                },
                .result => {},
            },
            else => {},
        };
        try testing.expectEqual(2, found);
        try testing.expectEqual(.unknown_agent, codes[0]);
        try testing.expectEqual(.unknown_agent, codes[1]);
    }
}

test "a child agent's messages sent on the loop task reach its subscriber" {
    var seeds: helpers.Sim.Seeds = .selected;
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = sim.io(0);
        var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        var tmp = try helpers.TempDir.init(io);
        defer tmp.cleanup();
        var kinds: tools.agent.Agents = .{};
        var continuer: Continuer = .{ .left = .init(1), .agent = session_id ++ "/1" };
        var builder: Registry.Builder = try .init(arena);
        try builder.register(kinds.tool());
        try builder.register(.{ .name = "echo", .description = "echo", .parameters_json = "{}", .execute = echoTool });
        try builder.hook(continuer.hook());
        const registry = builder.registry();
        var options = testOptions(&.{});
        options.registry = &registry;
        options.session_id = session_id;
        options.session_dir = tmp.dir;
        var sub: EventLog = .{ .io = io };
        defer sub.deinit();
        var harness: Harness = undefined;
        try harness.initOptions(io, &.{
            .{
                .calls = &.{toolCall("a", "agent__spawn", "{\"title\":\"one\",\"prompt\":\"look\"}")},
                .finish = .tool_calls,
                .prompt = "go",
            },
            .{ .text = &.{"waiting"}, .prompt = "go" },
            .{
                .calls = &.{toolCall("sub-call", "echo", "{\"text\":\"hi\"}")},
                .finish = .tool_calls,
                .hold = true,
                .prompt = "look",
            },
            .{ .text = &.{"first"}, .prompt = "look" },
            .{ .text = &.{"second"}, .prompt = "look" },
            .{ .text = &.{"thanks"}, .prompt = "go" },
        }, options);
        defer harness.deinit();
        kinds.spawner = harness.core.spawner();

        try harness.run("go");
        try harness.log.waitFor(.agent_start, 1);
        try harness.sendFrom(sub.deliveries(), .{ .subscribe = .{
            .agent = try testing.allocator.dupe(u8, session_id ++ "/1"),
        } });
        try harness.sendFrom(sub.deliveries(), .{
            .replay = .{ .agent = try testing.allocator.dupe(u8, session_id ++ "/1") },
        });
        try sub.waitFor(.replay_end, 1);

        harness.script.release();
        try harness.log.waitForRunEnds(2);
        try sub.waitFor(.tool_result, 1);
        try sub.waitFor(.user_message, 2);

        try testing.expectEqual(1, sub.count(.tool_start));
        try testing.expectEqual(1, sub.count(.tool_result));
        try testing.expectEqual(2, sub.count(.user_message));
        try testing.expectEqual(0, harness.log.count(.user_message));
    }
}

test "status returns live session info and state without attaching" {
    var seeds: helpers.Sim.Seeds = .selected;
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = sim.io(0);
        var harness: Harness = undefined;
        try harness.init(io, &.{.{ .text = &.{"hi"}, .hold = true }});
        defer harness.deinit();

        var probe: EventLog = .{ .io = io };
        defer probe.deinit();
        try harness.sendFrom(probe.deliveries(), .{ .status = .{} });
        try probe.waitFor(.response, 1);
        const idle = probe.events.items[0].response.outcome.result.status.session;
        try testing.expectEqualStrings(harness.core.id, idle.id);
        try testing.expectEqualStrings("", idle.preview);
        try testing.expectEqual(.idle, idle.state);
        try testing.expectEqualStrings("", idle.activity);
        try testing.expectEqual(@as(u32, 0), idle.jobs);

        try harness.submit("hello world");
        try harness.log.waitFor(.text_delta, 1);

        try harness.sendFrom(probe.deliveries(), .{ .status = .{} });
        try probe.waitFor(.response, 2);
        const running = probe.events.items[1].response.outcome.result.status.session;
        try testing.expectEqualStrings("hello world", running.preview);
        try testing.expectEqual(.running, running.state);
        try testing.expectEqualStrings("Working", running.activity);

        harness.script.release();
        try harness.log.waitForRunEnds(1);
    }
}

test "status returns only the optional fields requested" {
    var seeds: helpers.Sim.Seeds = .selected;
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = sim.io(0);
        var harness: Harness = undefined;
        try harness.init(io, &.{});
        defer harness.deinit();

        var probe: EventLog = .{ .io = io };
        defer probe.deinit();
        try harness.sendFrom(probe.deliveries(), .{ .status = .{} });
        try probe.waitFor(.response, 1);
        const minimal = probe.events.items[0].response.outcome.result.status;
        try testing.expect(minimal.details == null);
        try testing.expect(minimal.agents == null);
        try testing.expect(minimal.jobs == null);
        try testing.expect(minimal.dialogs == null);
        try testing.expect(minimal.models == null);
        try testing.expect(minimal.usage == null);

        try harness.sendFrom(probe.deliveries(), .{ .status = .{ .details = true, .models = true } });
        try probe.waitFor(.response, 2);
        const partial = probe.events.items[1].response.outcome.result.status;
        try testing.expect(partial.details != null);
        try testing.expectEqualStrings(harness.core.id, partial.details.?.agent);
        try testing.expect(partial.models != null);
        try testing.expect(partial.agents == null);
        try testing.expect(partial.jobs == null);
        try testing.expect(partial.dialogs == null);

        try harness.sendFrom(probe.deliveries(), .{ .status = .{ .agents = true, .jobs = true, .dialogs = true } });
        try probe.waitFor(.response, 3);
        const lists = probe.events.items[2].response.outcome.result.status;
        try testing.expect(lists.details == null);
        try testing.expect(lists.models == null);
        try testing.expectEqual(@as(usize, 1), lists.agents.?.len);
        try testing.expect(lists.jobs != null);
        try testing.expect(lists.dialogs != null);
    }
}

test "status shows a session as running while any of its agents runs" {
    var seeds: helpers.Sim.Seeds = .selected;
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = sim.io(0);
        var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        var jobs: Jobs = .init(testing.allocator, io);
        defer jobs.deinit();
        var kinds: tools.agent.Agents = .{};
        const registry = try agentRegistry(arena, &kinds);
        var options = testOptions(&.{});
        options.registry = &registry;
        options.jobs = &jobs;
        var probe: EventLog = .{ .io = io };
        defer probe.deinit();
        var harness: Harness = undefined;
        try harness.initOptions(io, &.{
            .{
                .calls = &.{toolCall("call-1", "agent__spawn", "{\"title\":\"d\",\"prompt\":\"p\"}")},
                .finish = .tool_calls,
                .prompt = "go",
            },
            .{ .text = &.{"started"}, .prompt = "go" },
            .{ .text = &.{"working"}, .hold = true, .prompt = "p" },
            .{ .text = &.{"done"}, .prompt = "go" },
        }, options);
        defer harness.deinit();
        kinds.spawner = harness.core.spawner();

        try harness.submit("go");
        try harness.log.waitForRunEnds(1);
        try harness.script.waitForCount(3);

        try harness.sendFrom(probe.deliveries(), .{ .status = .{} });
        try probe.waitFor(.response, 1);
        try testing.expectEqual(.running, probe.events.items[0].response.outcome.result.status.session.state);

        harness.script.release();
        try harness.log.waitForRunEnds(2);
    }
}

test "status reports running background jobs while idle" {
    var seeds: helpers.Sim.Seeds = .selected;
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = sim.io(0);
        const Task = struct {
            const Self = @This();
            io: std.Io,
            gate: std.Io.Event = .unset,

            fn run(_: tools.job.Jobs.Handle, raw: *anyopaque) tools.job.Jobs.Outcome {
                const self: *Self = @ptrCast(@alignCast(raw));
                self.gate.waitUncancelable(self.io);
                return .{ .status = .completed, .text = "done" };
            }
            fn noop(_: std.mem.Allocator, _: std.Io, _: *anyopaque) void {}
        };
        var task: Task = .{ .io = io };
        defer task.gate.set(io);

        var harness: Harness = undefined;
        try harness.init(io, &.{.{ .text = &.{"handled"} }});
        defer harness.deinit();

        _ = try harness.core.jobs.startTask(harness.core.root.id, .{
            .tool = "lua",
            .label = "watcher",
            .started = std.Io.Clock.awake.now(io),
            .state = &task,
            .run = Task.run,
            .deinit = Task.noop,
        });

        var probe: EventLog = .{ .io = io };
        defer probe.deinit();
        try harness.sendFrom(probe.deliveries(), .{ .status = .{} });
        try probe.waitFor(.response, 1);
        const busy = probe.events.items[0].response.outcome.result.status.session;
        try testing.expectEqual(.idle, busy.state);
        try testing.expectEqual(@as(u32, 1), busy.jobs);

        task.gate.set(io);
        try harness.log.waitForRunEnds(1);

        try harness.sendFrom(probe.deliveries(), .{ .status = .{} });
        try probe.waitFor(.response, 2);
        const done = probe.events.items[1].response.outcome.result.status.session;
        try testing.expectEqual(.idle, done.state);
        try testing.expectEqual(@as(u32, 0), done.jobs);
    }
}

test "background lua job wakes idle agent with jig.send, or records a quiet event without a run" {
    var seeds: helpers.Sim.Seeds = .selected;
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = sim.io(0);
        var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();

        const WatcherGate = struct {
            const Self = @This();
            io: std.Io,
            first: std.Io.Event = .unset,
            second: std.Io.Event = .unset,
            third: std.Io.Event = .unset,
            finish: std.Io.Event = .unset,

            fn exec(
                tool: *const tools.Tool,
                _: tools.Context,
                alloc: std.mem.Allocator,
                args_json: []const u8,
            ) tools.Result {
                const self: *Self = @ptrCast(@alignCast(tool.ctx.?));
                if (std.mem.find(u8, args_json, "first") != null) {
                    self.first.waitUncancelable(self.io);
                } else if (std.mem.find(u8, args_json, "second") != null) {
                    self.second.waitUncancelable(self.io);
                } else if (std.mem.find(u8, args_json, "third") != null) {
                    self.third.waitUncancelable(self.io);
                } else {
                    self.finish.waitUncancelable(self.io);
                }
                return tools.plainResult(alloc, "ok", false);
            }
        };
        var gate: WatcherGate = .{ .io = io };
        defer gate.first.set(io);
        defer gate.second.set(io);
        defer gate.third.set(io);
        defer gate.finish.set(io);

        var builder: Registry.Builder = try .init(arena);
        for (tools.builtin) |builtin_tool| try builder.register(builtin_tool.*);
        try builder.register(.{
            .name = "wait_gate",
            .description = "wait",
            .parameters_json = "{}",
            .concurrent = true,
            .ctx = &gate,
            .execute = WatcherGate.exec,
        });
        const registry = builder.registry();

        const script =
            \\jig.tools.wait_gate({ which = "first" })
            \\local ok1, err1 = jig.send({ event = { text = "alert one" } })
            \\assert(ok1 ~= nil and err1 == nil)
            \\jig.tools.wait_gate({ which = "second" })
            \\local ok2, err2 = jig.send({ event = { source = "watcher", text = "alert two" } })
            \\assert(ok2 ~= nil and err2 == nil)
            \\jig.tools.wait_gate({ which = "third" })
            \\assert(jig.send({ event = { text = "quiet note" }, run_if_idle = false }))
            \\jig.tools.wait_gate({ which = "finish" })
            \\return "watcher stopped"
        ;
        const lua_args = try std.json.Stringify.valueAlloc(arena, .{
            .script = script,
            .background = true,
        }, .{});

        var options = testOptions(&.{});
        options.registry = &registry;
        var harness: Harness = undefined;
        try harness.initOptions(io, &.{
            .{ .calls = &.{toolCall("call-lua", "lua", lua_args)}, .finish = .tool_calls },
            .{ .text = &.{"armed"} },
            .{ .text = &.{"handled one"} },
            .{ .text = &.{"handled two"} },
            .{ .text = &.{"all done"} },
        }, options);
        defer harness.deinit();

        try harness.run("start watcher");
        try testing.expectEqual(@as(usize, 1), harness.core.jobs.running());

        gate.first.set(io);
        try harness.log.waitForRunEnds(2);
        try testing.expectEqual(@as(usize, 1), harness.core.jobs.running());
        const req1 = harness.request(2);
        const last1 = req1.messages[req1.messages.len - 1];
        try testing.expectEqual(.event, std.meta.activeTag(last1));
        try testing.expectEqualStrings("job #1", last1.event.source);
        try testing.expectEqualStrings("alert one", last1.event.text);

        gate.second.set(io);
        try harness.log.waitForRunEnds(3);
        try testing.expectEqual(@as(usize, 1), harness.core.jobs.running());
        const req2 = harness.request(3);
        const last2 = req2.messages[req2.messages.len - 1];
        try testing.expectEqual(.event, std.meta.activeTag(last2));
        try testing.expectEqualStrings("watcher", last2.event.source);
        try testing.expectEqualStrings("alert two", last2.event.text);

        const events = harness.log.count(.event);
        gate.third.set(io);
        try harness.log.waitFor(.event, events + 1);
        var probe: EventLog = .{ .io = io };
        defer probe.deinit();
        try harness.sendFrom(probe.deliveries(), .{ .status = .{} });
        try probe.waitFor(.response, 1);
        try testing.expectEqual(.idle, probe.events.items[0].response.outcome.result.status.session.state);
        try testing.expectEqual(3, harness.log.runEnds());
        try testing.expectEqual(4, harness.script.requests.items.len);

        gate.finish.set(io);
        try harness.log.waitForRunEnds(4);
        try testing.expectEqual(@as(usize, 0), harness.core.jobs.running());
        const req3 = harness.request(4);
        const quiet = req3.messages[req3.messages.len - 2];
        try testing.expectEqual(.event, std.meta.activeTag(quiet));
        try testing.expectEqualStrings("quiet note", quiet.event.text);
    }
}

/// What a UI shows of a transcript: prompts, text and thinking with their
/// deltas joined, and calls with their results, in order.
const Shown = struct {
    entries: std.ArrayList(Entry) = .empty,
    queued: std.ArrayList(protocol.QueuedPrompt) = .empty,

    const Entry = struct {
        kind: enum { user, thinking, text, call, result },
        text: std.ArrayList(u8) = .empty,
    };

    fn of(events: []const protocol.Message) !Shown {
        var shown: Shown = .{};
        errdefer shown.deinit();
        for (events) |event| switch (event) {
            .replay_start, .resync => shown.clear(),
            .user_message => |prompt| try shown.add(.user, prompt.text, false),
            .queued_prompt => |prompt| try shown.queued.append(testing.allocator, prompt),
            .prompt_start => |started| for (shown.queued.items, 0..) |prompt, index| {
                if (prompt.id != started.id) continue;
                _ = shown.queued.orderedRemove(index);
                try shown.add(.user, prompt.text, false);
                break;
            },
            .prompts_returned => |returned| {
                const count = @min(returned.count, shown.queued.items.len);
                shown.queued.replaceRangeAssumeCapacity(0, count, &.{});
            },
            .thinking_delta => |text| try shown.add(.thinking, text, true),
            .text_delta => |text| try shown.add(.text, text, true),
            .tool_call => |call| try shown.add(.call, call.id, false),
            .tool_result => |result| try shown.add(.result, result.call_id, false),
            .stream_discard => return error.TestUnexpectedResult,
            else => {},
        };
        return shown;
    }

    fn add(self: *Shown, kind: @FieldType(Entry, "kind"), text: []const u8, joins: bool) !void {
        const items = self.entries.items;
        if (joins and items.len > 0 and items[items.len - 1].kind == kind) {
            return items[items.len - 1].text.appendSlice(testing.allocator, text);
        }
        try self.entries.append(testing.allocator, .{ .kind = kind });
        try self.entries.items[self.entries.items.len - 1].text.appendSlice(testing.allocator, text);
    }

    fn clear(self: *Shown) void {
        for (self.entries.items) |*entry| entry.text.deinit(testing.allocator);
        self.entries.clearRetainingCapacity();
        self.queued.clearRetainingCapacity();
    }

    fn deinit(self: *Shown) void {
        self.clear();
        self.entries.deinit(testing.allocator);
        self.queued.deinit(testing.allocator);
        self.* = undefined;
    }

    fn expectEqual(expected: Shown, actual: Shown) !void {
        try testing.expectEqual(expected.entries.items.len, actual.entries.items.len);
        for (expected.entries.items, actual.entries.items) |want, got| {
            try testing.expectEqual(want.kind, got.kind);
            try testing.expectEqualStrings(want.text.items, got.text.items);
        }
    }
};

const late_steps: []const Scripted.Step = &.{
    .{
        .thinking = &.{ "let", " me" },
        .text = &.{ "lo", "ok" },
        .calls = &.{toolCall("call-1", "nope", "{}")},
        .finish = .tool_calls,
    },
    .{ .text = &.{ "do", "ne" }, .hold = true },
};

/// Attaches a second UI to a run of `late_steps` once the first UI got
/// `count` messages of kind `tag`. Checks that both UIs show the same
/// transcript when the run ends.
fn expectSameWhenAttached(io: std.Io, tag: std.meta.Tag(protocol.Message), count: usize) !void {
    const journal = try testing.allocator.create(Journal);
    try journal.createMemory(testing.allocator, io, "/work");
    var options = testOptions(&.{});
    options.journal = journal;
    var late: EventLog = .{ .io = io };
    defer late.deinit();
    var harness: Harness = undefined;
    try harness.initOptions(io, late_steps, options);
    defer harness.deinit();
    harness.log.skip = null;

    try harness.submit("go");
    try harness.log.waitFor(tag, count);
    try testing.expectEqual(.ok, try harness.roundTripOn(&late, .{ .attach = .{} }));
    try harness.subscribeFrom(late.deliveries());
    try late.waitFor(.replay_end, 1);
    harness.script.release();
    try late.waitForRunEnds(1);
    try harness.log.waitForRunEnds(1);

    var early = try Shown.of(harness.log.events.items);
    defer early.deinit();
    var shown = try Shown.of(late.events.items);
    defer shown.deinit();
    try testing.expectEqual(6, early.entries.items.len);
    try Shown.expectEqual(early, shown);
}

test "a UI that attaches during a run shows what a UI attached all along shows" {
    var seeds: helpers.Sim.Seeds = .selected;
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = sim.io(0);
        try expectSameWhenAttached(io, .response, 1);
        try expectSameWhenAttached(io, .prompt_start, 1);
        try expectSameWhenAttached(io, .thinking_delta, 1);
        try expectSameWhenAttached(io, .text_delta, 1);
        try expectSameWhenAttached(io, .tool_call, 1);
        try expectSameWhenAttached(io, .tool_result, 1);
        try expectSameWhenAttached(io, .text_delta, 2);
    }
}

test "a session without a file replays its conversation" {
    var seeds: helpers.Sim.Seeds = .selected;
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = sim.io(0);
        const journal = try testing.allocator.create(Journal);
        try journal.createMemory(testing.allocator, io, "/work");
        var options = testOptions(&.{});
        options.journal = journal;
        var second: EventLog = .{ .io = io, .skip = helpers.isState };
        defer second.deinit();
        var harness: Harness = undefined;
        try harness.initOptions(io, &.{.{ .text = &.{"done"} }}, options);
        defer harness.deinit();
        try harness.run("go");

        try testing.expectEqual(.ok, try harness.roundTrip(.detach));
        try harness.sendFrom(second.deliveries(), .{ .attach = .{} });
        try harness.subscribeFrom(second.deliveries());
        try second.waitFor(.replay_end, 1);
        try testing.expectEqual(1, second.count(.user_message));
        for (second.events.items) |event| switch (event) {
            .user_message => |prompt| try testing.expectEqualStrings("go", prompt.text),
            .text_delta => |text| try testing.expectEqualStrings("done", text),
            else => {},
        };
    }
}

test "an attach during a streaming reply replays the reply so far" {
    var seeds: helpers.Sim.Seeds = .selected;
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = sim.io(0);
        var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        var tmp = try helpers.TempDir.init(io);
        defer tmp.cleanup();
        const journal = try testing.allocator.create(Journal);
        try journal.create(io, tmp.dir, session_id, "/work");
        var options = testOptions(&.{});
        options.journal = journal;
        var second: EventLog = .{ .io = io, .skip = helpers.isState };
        defer second.deinit();
        var harness: Harness = undefined;
        try harness.initOptions(io, &.{
            .{
                .thinking = &.{ "h", "m" },
                .text = &.{ "par", "tial" },
                .calls = &.{toolCall("call-1", "nope", "{}")},
                .hold = true,
                .finish = .tool_calls,
            },
            .{ .text = &.{"done"} },
        }, options);
        defer harness.deinit();

        try harness.submit("go");
        try harness.log.waitFor(.tool_call, 1);
        try harness.send(.detach);
        try harness.sendFrom(second.deliveries(), .{ .attach = .{} });
        try harness.subscribeFrom(second.deliveries());
        try second.waitFor(.replay_end, 1);
        harness.script.release();
        try second.waitForRunEnds(1);

        try testing.expectEqualSlices(Tag, &.{
            .response,   .response,  .response,   .replay_start, .user_message, .reply_start, .thinking_delta,
            .text_delta, .tool_call, .replay_end, .tool_result,  .reply_start,  .text_delta,
        }, try withoutRunState(arena, try joinedTags(arena, &second)));
        const events = second.events.items;
        try testing.expectEqualStrings("hm", events[6].thinking_delta);
        try testing.expectEqualStrings("partial", events[7].text_delta);
        try testing.expectEqualStrings("call-1", events[8].tool_call.id);
        try testing.expectEqualStrings("done", events[12].text_delta);
    }
}

/// Holds its call until the test sets `open`.
const HeldTool = struct {
    io: std.Io,
    entered: std.Io.Event = .unset,
    open: std.Io.Event = .unset,
    /// Shown before the call waits.
    output: []const u8 = "",

    fn execute(tool: *const tools.Tool, ctx: tools.Context, arena: std.mem.Allocator, _: []const u8) tools.Result {
        const self: *HeldTool = @ptrCast(@alignCast(tool.ctx.?));
        if (self.output.len > 0) ctx.show(self.output);
        self.entered.set(self.io);
        self.open.waitUncancelable(self.io);
        return tools.plainResult(arena, "held", false);
    }
};

test "an attach during a call gets the call, its start and its output so far, then its result once" {
    var seeds: helpers.Sim.Seeds = .selected;
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = sim.io(0);
        var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        var tmp = try helpers.TempDir.init(io);
        defer tmp.cleanup();
        const journal = try testing.allocator.create(Journal);
        try journal.create(io, tmp.dir, session_id, "/work");
        var held: HeldTool = .{ .io = io, .output = "half\n" };
        var builder: Registry.Builder = try .init(arena);
        try builder.register(.{
            .name = "held",
            .description = "",
            .parameters_json = "{}",
            .ctx = &held,
            .execute = HeldTool.execute,
        });
        const registry = builder.registry();
        var options = testOptions(&.{});
        options.journal = journal;
        options.registry = &registry;
        var second: EventLog = .{ .io = io, .skip = helpers.isState };
        defer second.deinit();
        var harness: Harness = undefined;
        try harness.initOptions(io, &.{
            .{ .calls = &.{toolCall("call-1", "held", "{}")}, .finish = .tool_calls },
            .{ .text = &.{"done"} },
        }, options);
        defer harness.deinit();
        defer held.open.set(io);

        try harness.submit("go");
        held.entered.waitUncancelable(io);
        try harness.log.waitFor(.tool_output, 1);
        try harness.send(.detach);
        try harness.sendFrom(second.deliveries(), .{ .attach = .{} });
        try harness.subscribeFrom(second.deliveries());
        try second.waitFor(.replay_end, 1);
        held.open.set(io);
        try second.waitForRunEnds(1);

        try testing.expectEqualSlices(Tag, &.{
            .response,     .response,    .response,    .replay_start,
            .user_message, .reply_start, .tool_call,   .tool_start,
            .tool_output,  .replay_end,  .tool_result, .reply_start,
            .text_delta,
        }, try withoutRunState(arena, try joinedTags(arena, &second)));
        const events = second.events.items;
        var live_start: ?i64 = null;
        harness.log.collect();
        for (harness.log.events.items) |event| switch (event) {
            .tool_start => |start| live_start = start.started_ms,
            else => {},
        };
        try testing.expectEqualStrings("call-1", events[7].tool_start.call_id);
        try testing.expectEqual(live_start.?, events[7].tool_start.started_ms);
        try testing.expectEqualStrings("half\n", events[8].tool_output.text);
        try testing.expectEqualStrings("call-1", events[10].tool_result.call_id);
    }
}

test "a replay leaves out the running calls of child agents" {
    var seeds: helpers.Sim.Seeds = .selected;
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = sim.io(0);
        var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const journal = try testing.allocator.create(Journal);
        try journal.createMemory(testing.allocator, io, "/work");
        var held: HeldTool = .{ .io = io, .output = "half\n" };
        var kinds: tools.agent.Agents = .{};
        var builder: Registry.Builder = try .init(arena);
        try builder.register(
            .{ .name = "held", .description = "", .parameters_json = "{}", .ctx = &held, .execute = HeldTool.execute },
        );
        try builder.register(kinds.tool());
        kinds.definitions = try arena.dupe(agents.Definition, &.{agents.default});
        const registry = builder.registry();
        var options = testOptions(&.{});
        options.journal = journal;
        options.registry = &registry;
        var second: EventLog = .{ .io = io, .skip = helpers.isState };
        defer second.deinit();
        var harness: Harness = undefined;
        try harness.initOptions(io, &.{
            .{
                .calls = &.{toolCall("call-1", "agent__spawn", "{\"title\":\"d\",\"prompt\":\"p\"}")},
                .finish = .tool_calls,
                .prompt = "go",
            },
            .{ .text = &.{"waiting"}, .prompt = "go" },
            .{ .calls = &.{toolCall("sub-1", "held", "{}")}, .finish = .tool_calls, .prompt = "p" },
            .{ .text = &.{"sub done"}, .prompt = "p" },
            .{ .text = &.{"done"}, .prompt = "go" },
        }, options);
        defer harness.deinit();
        defer held.open.set(io);
        kinds.spawner = harness.core.spawner();

        try harness.submit("go");
        held.entered.waitUncancelable(io);
        try harness.send(.detach);
        try harness.sendFrom(second.deliveries(), .{ .attach = .{} });
        try harness.subscribeFrom(second.deliveries());
        try second.waitFor(.replay_end, 1);

        var in_replay = false;
        for (second.events.items) |event| switch (event) {
            .replay_start => in_replay = true,
            .replay_end => break,
            .tool_output => if (in_replay) return error.TestUnexpectedResult,
            .tool_start => |start| if (in_replay) try testing.expect(!std.mem.startsWith(u8, start.call_id, "call-1/")),
            else => {},
        };
        try testing.expect(in_replay);
    }
}

test "an attach after a failed stream does not replay partial deltas" {
    var seeds: helpers.Sim.Seeds = .selected;
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = sim.io(0);
        var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        var tmp = try helpers.TempDir.init(io);
        defer tmp.cleanup();
        const journal = try testing.allocator.create(Journal);
        try journal.create(io, tmp.dir, session_id, "/work");
        var options = testOptions(&.{});
        options.journal = journal;
        var second: EventLog = .{ .io = io, .skip = helpers.isState };
        defer second.deinit();
        var harness: Harness = undefined;
        try harness.initOptions(io, &.{
            .{ .text = &.{"half"}, .fail = error.Provider },
        }, options);
        defer harness.deinit();

        try harness.run("go");
        try harness.send(.detach);
        try harness.sendFrom(second.deliveries(), .{ .attach = .{} });
        try harness.subscribeFrom(second.deliveries());
        try second.waitFor(.replay_end, 1);

        try testing.expectEqualSlices(
            Tag,
            &.{ .response, .response, .response, .replay_start, .user_message, .replay_end },
            try joinedTags(arena, &second),
        );
    }
}

test "an attach while a wake event waits in held replays the event" {
    var seeds: helpers.Sim.Seeds = .selected;
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = sim.io(0);
        var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        var tmp = try helpers.TempDir.init(io);
        defer tmp.cleanup();
        const journal = try testing.allocator.create(Journal);
        try journal.create(io, tmp.dir, session_id, "/work");
        var held: HeldTool = .{ .io = io };
        var builder: Registry.Builder = try .init(arena);
        try builder.register(.{
            .name = "held",
            .description = "",
            .parameters_json = "{}",
            .ctx = &held,
            .execute = HeldTool.execute,
        });
        const registry = builder.registry();
        var options = testOptions(&.{});
        options.journal = journal;
        options.registry = &registry;
        var second: EventLog = .{ .io = io, .skip = helpers.isState };
        defer second.deinit();
        var harness: Harness = undefined;
        try harness.initOptions(io, &.{
            .{ .calls = &.{toolCall("call-1", "held", "{}")}, .finish = .tool_calls },
            .{ .text = &.{"done"} },
        }, options);
        defer harness.deinit();
        defer held.open.set(io);

        try harness.submit("go");
        held.entered.waitUncancelable(io);
        harness.core.raise("", "bg", "job 1 ended");
        try harness.log.waitFor(.event, 1);
        try harness.send(.detach);
        try harness.sendFrom(second.deliveries(), .{ .attach = .{} });
        try harness.subscribeFrom(second.deliveries());
        try second.waitFor(.replay_end, 1);
        held.open.set(io);
        try second.waitForRunEnds(1);

        var replayed_events: usize = 0;
        for (second.events.items) |event| {
            if (event == .replay_end) break;
            if (event == .event and std.mem.eql(u8, event.event.text, "job 1 ended")) replayed_events += 1;
        }
        try testing.expectEqual(@as(usize, 1), replayed_events);
    }
}

test "an attach after a steered prompt started replays the prompt once" {
    var seeds: helpers.Sim.Seeds = .selected;
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = sim.io(0);
        var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        var tmp = try helpers.TempDir.init(io);
        defer tmp.cleanup();
        const journal = try testing.allocator.create(Journal);
        try journal.create(io, tmp.dir, session_id, "/work");
        var held: HeldTool = .{ .io = io };
        var builder: Registry.Builder = try .init(arena);
        try builder.register(.{
            .name = "held",
            .description = "",
            .parameters_json = "{}",
            .ctx = &held,
            .execute = HeldTool.execute,
        });
        const registry = builder.registry();
        var options = testOptions(&.{});
        options.journal = journal;
        options.registry = &registry;
        var second: EventLog = .{ .io = io, .skip = helpers.isActionState };
        defer second.deinit();
        var harness: Harness = undefined;
        try harness.initOptions(io, &.{
            .{ .calls = &.{toolCall("call-1", "held", "{}")}, .finish = .tool_calls },
            .{ .text = &.{"done"}, .hold = true },
        }, options);
        defer harness.deinit();
        defer held.open.set(io);

        try harness.submit("go");
        held.entered.waitUncancelable(io);
        try harness.submit("more");
        held.open.set(io);
        try harness.log.waitFor(.prompt_start, 2);
        try harness.send(.detach);
        try harness.sendFrom(second.deliveries(), .{ .attach = .{} });
        try harness.subscribeFrom(second.deliveries());
        try second.waitFor(.replay_end, 1);
        harness.script.release();
        try second.waitForRunEnds(1);

        var prompts: usize = 0;
        for (second.events.items) |event| switch (event) {
            .user_message => |prompt| prompts += @intFromBool(std.mem.eql(u8, prompt.text, "more")),
            .queued_prompt, .prompt_start => return error.TestUnexpectedResult,
            else => {},
        };
        try testing.expectEqual(1, prompts);
    }
}

test "a call that the session file holds without how it was shown replays with its raw arguments" {
    var seeds: helpers.Sim.Seeds = .selected;
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = sim.io(0);
        var tmp = try helpers.TempDir.init(io);
        defer tmp.cleanup();
        const journal = try testing.allocator.create(Journal);
        try journal.create(io, tmp.dir, session_id, "/work");
        _ = try journal.user(.{ .text = "go" }, 0);
        _ = try journal.assistant(
            "fake",
            .{ .text = "", .tool_calls = &.{toolCall("call-1", "nope", "{\"a\":1}")} },
            &.{},
            0,
        );

        var options = testOptions(&.{});
        options.journal = journal;
        var second: EventLog = .{ .io = io, .skip = helpers.isState };
        defer second.deinit();
        var harness: Harness = undefined;
        try harness.initOptions(io, &.{}, options);
        defer harness.deinit();
        try harness.send(.detach);
        try harness.sendFrom(second.deliveries(), .{ .attach = .{} });
        try harness.subscribeFrom(second.deliveries());
        try second.waitFor(.replay_end, 1);

        const call = second.events.items[6].tool_call;
        try testing.expectEqualStrings("nope", call.name);
        try testing.expectEqualStrings("{\"a\":1}", call.summary.text);
    }
}

test "a replay gives each prompt, reply and result the time in its record" {
    var seeds: helpers.Sim.Seeds = .selected;
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = sim.io(0);
        var tmp = try helpers.TempDir.init(io);
        defer tmp.cleanup();
        const journal = try testing.allocator.create(Journal);
        try journal.create(io, tmp.dir, session_id, "/work");
        _ = try journal.user(.{ .text = "go" }, 10);
        _ = try journal.assistant(
            "fake",
            .{ .text = "", .tool_calls = &.{toolCall("call-1", "nope", "{}")} },
            &.{},
            20,
        );
        const ok_entries = [_]ui_content.Bundle.Entry{.{ .mime = ui_content.mime_plain, .value = .{ .text = "ok" } }};
        _ = try journal.toolResult("call-1", false, .{}, &.{.{ .bundle = .{ .entries = &ok_entries } }}, 30);
        _ = try journal.assistant("fake", .{ .text = "done", .tool_calls = &.{} }, &.{}, 40);

        var options = testOptions(&.{});
        options.journal = journal;
        var second: EventLog = .{ .io = io, .skip = helpers.isState };
        defer second.deinit();
        var harness: Harness = undefined;
        try harness.initOptions(io, &.{}, options);
        defer harness.deinit();
        try harness.send(.detach);
        try harness.sendFrom(second.deliveries(), .{ .attach = .{} });
        try harness.subscribeFrom(second.deliveries());
        try second.waitFor(.replay_end, 1);

        var times: std.ArrayList(i64) = .empty;
        defer times.deinit(testing.allocator);
        for (second.events.items) |event| switch (event) {
            .user_message => |prompt| try times.append(testing.allocator, prompt.time),
            .reply_start => |reply| try times.append(testing.allocator, reply.time),
            .tool_result => |result| try times.append(testing.allocator, result.time),
            else => {},
        };
        try testing.expectEqualSlices(i64, &.{ 10, 20, 30, 40 }, times.items);
    }
}

test "a live prompt, reply and result carry the times of their records" {
    var seeds: helpers.Sim.Seeds = .selected;
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = sim.io(0);
        var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        var tmp = try helpers.TempDir.init(io);
        defer tmp.cleanup();
        const journal = try testing.allocator.create(Journal);
        try journal.create(io, tmp.dir, session_id, "/work");
        var options = testOptions(&.{});
        options.journal = journal;
        var harness: Harness = undefined;
        try harness.initOptions(io, &.{
            .{ .calls = &.{toolCall("call-1", "nope", "{}")}, .finish = .tool_calls },
            .{ .text = &.{"done"} },
        }, options);
        defer harness.deinit();

        try harness.submit("go");
        try harness.log.waitForRunEnds(1);

        var sent: std.ArrayList(i64) = .empty;
        harness.log.collect();
        for (harness.log.events.items) |event| switch (event) {
            .prompt_start => |prompt| try sent.append(arena, prompt.time),
            .reply_start => |reply| try sent.append(arena, reply.time),
            .tool_result => |result| try sent.append(arena, result.time),
            else => {},
        };
        var recorded: std.ArrayList(i64) = .empty;
        const file = try Journal.read(arena, try journal.snapshot(arena));
        for (file.path) |record| switch (record) {
            .user => |user| try recorded.append(arena, user.time),
            .assistant => |reply| try recorded.append(arena, reply.time),
            .tool_result => |result| try recorded.append(arena, result.time),
            else => {},
        };
        try testing.expectEqual(4, recorded.items.len);
        try testing.expect(recorded.items[0] > 0);
        try testing.expectEqualSlices(i64, recorded.items, sent.items);
    }
}

test "hidden tool calls reach model and session but not UI live or on replay" {
    var seeds: helpers.Sim.Seeds = .selected;
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = sim.io(0);
        var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        var tmp = try helpers.TempDir.init(io);
        defer tmp.cleanup();
        const journal = try testing.allocator.create(Journal);
        try journal.create(io, tmp.dir, session_id, "/work");
        var builder: Registry.Builder = try .init(arena);
        try builder.register(
            .{
                .name = "quiet",
                .description = "",
                .parameters_json = "{}",
                .execute = echoTool,
                .render_call = showNothing,
            },
        );
        const registry = builder.registry();

        var options = testOptions(&.{});
        options.journal = journal;
        options.registry = &registry;
        var second: EventLog = .{ .io = io, .skip = helpers.isState };
        defer second.deinit();
        var harness: Harness = undefined;
        try harness.initOptions(io, &.{
            .{ .calls = &.{toolCall("call-1", "quiet", "{}")}, .finish = .tool_calls },
            .{ .text = &.{"done"} },
        }, options);
        defer harness.deinit();
        try harness.run("go");
        harness.log.collect();
        try testing.expectEqualSlices(
            Tag,
            &.{ .response, .agent_update, .prompt_start, .reply_start, .reply_start, .text_delta, .agent_update },
            try harness.log.tags(arena),
        );
        const messages = harness.request(1).messages;
        try testing.expectEqualStrings("quiet got {}", messages[messages.len - 1].tool_result.text);
        const file = try Journal.read(arena, try journal.snapshot(arena));
        var results: usize = 0;
        var quiet: usize = 0;
        for (file.path) |record| switch (record) {
            .assistant => |said| for (said.calls) |call| {
                try testing.expectEqual(.nothing, call.shown.?);
                quiet += 1;
            },
            .tool_result => |result| {
                try testing.expectEqualStrings("quiet got {}", try ui_content.bodyText(arena, result.parts));
                results += 1;
            },
            else => {},
        };
        try testing.expectEqual(1, results);
        try testing.expectEqual(1, quiet);

        try harness.send(.detach);
        try harness.sendFrom(second.deliveries(), .{ .attach = .{} });
        try harness.subscribeFrom(second.deliveries());
        try second.waitFor(.replay_end, 1);
        try testing.expectEqualSlices(
            Tag,
            &.{
                .response,    .response,    .response,   .replay_start, .user_message,
                .reply_start, .reply_start, .text_delta, .replay_end,
            },
            try second.tags(arena),
        );
    }
}

fn showNothing(
    _: *const tools.Tool,
    _: tools.RenderContext,
    _: std.mem.Allocator,
    _: []const u8,
) std.mem.Allocator.Error!?tools.RenderedCall {
    return null;
}

fn talkTool(_: *const tools.Tool, ctx: tools.Context, arena: std.mem.Allocator, _: []const u8) tools.Result {
    ctx.show("streamed 1\n");
    ctx.show("streamed \xff\n");
    return tools.plainResult(arena, "said", false);
}

test "streaming tool output reaches UI while session keeps only final result" {
    var seeds: helpers.Sim.Seeds = .selected;
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = sim.io(0);
        var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        var tmp = try helpers.TempDir.init(io);
        defer tmp.cleanup();
        const journal = try testing.allocator.create(Journal);
        try journal.create(io, tmp.dir, session_id, "/work");
        var builder: Registry.Builder = try .init(arena);
        try builder.register(.{ .name = "talk", .description = "", .parameters_json = "{}", .execute = talkTool });
        try builder.register(
            .{
                .name = "hush",
                .description = "",
                .parameters_json = "{}",
                .execute = talkTool,
                .render_call = showNothing,
            },
        );
        const registry = builder.registry();

        var options = testOptions(&.{});
        options.journal = journal;
        options.registry = &registry;
        var harness: Harness = undefined;
        try harness.initOptions(io, &.{
            .{
                .calls = &.{ toolCall("call-1", "talk", "{}"), toolCall("call-2", "hush", "{}") },
                .finish = .tool_calls,
            },
            .{ .text = &.{"done"} },
        }, options);
        defer harness.deinit();
        try harness.run("go");
        harness.log.collect();

        var shown: std.ArrayList(u8) = .empty;
        var result_at: ?usize = null;
        for (harness.log.events.items, 0..) |event, index| switch (event) {
            .tool_output => |output| {
                try testing.expectEqualStrings("call-1", output.call_id);
                try testing.expectEqual(null, result_at);
                try shown.appendSlice(arena, output.text);
            },
            .tool_result => |result| if (std.mem.eql(u8, result.call_id, "call-1")) {
                result_at = index;
            },
            else => {},
        };
        try testing.expectEqualStrings("streamed 1\nstreamed \u{fffd}\n", shown.items);
        const text = try tmp.dir.readFileAlloc(io, session_id ++ ".jsonl", arena, .limited(1 << 20));
        try testing.expect(std.mem.find(u8, text, "streamed") == null);
    }
}

test "a call that a tool shows as nothing shows no result when the reply is cut off or interrupted" {
    var seeds: helpers.Sim.Seeds = .selected;
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = sim.io(0);
        var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        var builder: Registry.Builder = try .init(arena);
        try builder.register(
            .{
                .name = "quiet",
                .description = "",
                .parameters_json = "{}",
                .execute = echoTool,
                .render_call = showNothing,
            },
        );
        const registry = builder.registry();
        var options = testOptions(&.{});
        options.registry = &registry;
        {
            var harness: Harness = undefined;
            try harness.initOptions(io, &.{
                .{ .calls = &.{toolCall("call-1", "quiet", "{}")}, .finish = .length },
                .{ .text = &.{"done"} },
            }, options);
            defer harness.deinit();
            try harness.run("go");
            harness.log.collect();
            try testing.expectEqualSlices(
                Tag,
                &.{ .response, .agent_update, .prompt_start, .reply_start, .reply_start, .text_delta, .agent_update },
                try harness.log.tags(arena),
            );
            const messages = harness.request(1).messages;
            try testing.expect(std.mem.find(u8, messages[messages.len - 1].tool_result.text, "truncated") != null);
        }
        var harness: Harness = undefined;
        try harness.initOptions(io, &.{
            .{ .text = &.{"par"}, .calls = &.{toolCall("call-1", "quiet", "{}")}, .wait_for_abort = true },
        }, options);
        defer harness.deinit();
        try harness.submit("go");
        try harness.log.waitFor(.text_delta, 1);
        try harness.interrupt();
        try harness.log.waitForRunEnds(1);
        try testing.expectEqualSlices(
            Tag,
            &.{ .response, .agent_update, .prompt_start, .reply_start, .text_delta, .response, .notice, .agent_update },
            try harness.log.tags(arena),
        );
    }
}

test "the calls of a child agent that a call shown as nothing starts show nothing either" {
    var seeds: helpers.Sim.Seeds = .selected;
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = sim.io(0);
        var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        var kinds: tools.agent.Agents = .{};
        var builder: Registry.Builder = try .init(arena);
        try builder.register(.{ .name = "echo", .description = "", .parameters_json = "{}", .execute = echoTool });
        var hidden = kinds.tool();
        hidden.render_call = showNothing;
        try builder.register(hidden);
        const registry = builder.registry();
        var options = testOptions(&.{});
        options.registry = &registry;
        var harness: Harness = undefined;
        try harness.initOptions(io, &.{
            .{
                .calls = &.{toolCall("call-1", "agent__spawn", "{\"title\":\"look\",\"prompt\":\"find x\"}")},
                .finish = .tool_calls,
                .prompt = "go",
            },
            .{ .text = &.{"waiting"}, .prompt = "go" },
            .{ .calls = &.{toolCall("sub-1", "echo", "{}")}, .finish = .tool_calls, .prompt = "find x" },
            .{ .text = &.{"x is here"}, .hold = true, .prompt = "find x" },
            .{ .text = &.{"done"}, .prompt = "go" },
        }, options);
        defer harness.deinit();
        kinds.spawner = harness.core.spawner();

        try harness.runAndWake("go");
        harness.log.collect();

        try testing.expectEqualStrings("echo got {}", harness.script.answered(3).?.messages[2].tool_result.text);
        const back = harness.script.answered(4).?.messages;
        try testing.expectEqualStrings("agent 1 finished\n\nx is here", back[back.len - 1].event.text);
        try testing.expectEqualSlices(
            Tag,
            &.{
                .response,
                .agent_update,
                .prompt_start,
                .reply_start,
                .agent_start,
                .agent_update,
                .job_start,
                .reply_start,
                .text_delta,
                .agent_update,
                .agent_update,
                .job_end,
                .event,
                .agent_update,
                .reply_start,
                .text_delta,
                .agent_update,
            },
            try harness.log.tags(arena),
        );
    }
}

fn metadataTool(_: *const tools.Tool, ctx: tools.Context, arena: std.mem.Allocator, _: []const u8) tools.Result {
    const about = ctx.metadata;
    const text = arena.print(
        "{s} {s} {s} {s} {s} {s}",
        .{
            about.session orelse "none",
            about.model orelse "none",
            about.thinking orelse "none",
            if (about.agent) |agent| agent.name else "none",
            about.agent_id orelse "none",
            about.parent orelse "none",
        },
    );
    return tools.plainResult(arena, text catch "", false);
}

test "tool call metadata includes session, model, level and agent" {
    var seeds: helpers.Sim.Seeds = .selected;
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = sim.io(0);
        var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena_state.deinit();
        var builder: Registry.Builder = try .init(arena_state.allocator());
        try builder.register(.{ .name = "about", .description = "", .parameters_json = "{}", .execute = metadataTool });
        const registry = builder.registry();
        var options = testOptions(&.{});
        options.registry = &registry;
        options.models = &choices;
        options.level = .high;
        options.session_id = session_id;
        var tmp = try helpers.TempDir.init(io);
        defer tmp.cleanup();
        options.session_dir = tmp.dir;
        var harness: Harness = undefined;
        try harness.initOptions(io, &.{
            .{ .calls = &.{toolCall("call-1", "about", "{}")}, .finish = .tool_calls },
            .{ .text = &.{"done"} },
            .{ .calls = &.{toolCall("call-2", "about", "{}")}, .finish = .tool_calls },
            .{ .text = &.{"done"} },
        }, options);
        defer harness.deinit();

        try harness.run("go");
        const first = harness.request(1).messages;
        try testing.expectEqualStrings(
            session_id ++ " fake/wide high default " ++ session_id ++ " none",
            first[first.len - 1].tool_result.text,
        );
        _ = try harness.setModel("plain");
        try harness.run("again");
        const second = harness.request(3).messages;
        try testing.expectEqualStrings(
            session_id ++ " fake/plain none default " ++ session_id ++ " none",
            second[second.len - 1].tool_result.text,
        );
    }
}

test "a child agent's calls name its id and the agent that started it" {
    var seeds: helpers.Sim.Seeds = .selected;
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = sim.io(0);
        var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena_state.deinit();
        var kinds: tools.agent.Agents = .{};
        var builder: Registry.Builder = try .init(arena_state.allocator());
        try builder.register(.{ .name = "about", .description = "", .parameters_json = "{}", .execute = metadataTool });
        try builder.register(kinds.tool());
        const registry = builder.registry();
        var options = testOptions(&.{});
        options.registry = &registry;
        options.session_id = session_id;
        var tmp = try helpers.TempDir.init(io);
        defer tmp.cleanup();
        options.session_dir = tmp.dir;
        var harness: Harness = undefined;
        try harness.initOptions(io, &.{
            .{
                .calls = &.{toolCall("call-1", "agent__spawn", "{\"title\":\"look\",\"prompt\":\"find x\"}")},
                .finish = .tool_calls,
                .prompt = "go",
            },
            .{ .text = &.{"waiting"}, .prompt = "go" },
            .{ .calls = &.{toolCall("sub-1", "about", "{}")}, .finish = .tool_calls, .prompt = "find x" },
            .{ .text = &.{"found"}, .hold = true, .prompt = "find x" },
            .{ .text = &.{"done"}, .prompt = "go" },
        }, options);
        defer harness.deinit();
        kinds.spawner = harness.core.spawner();

        try harness.runAndWake("go");

        const messages = harness.script.answered(3).?.messages;
        const text = messages[messages.len - 1].tool_result.text;
        try testing.expectEqualStrings(
            session_id ++ " fake/model none default " ++ session_id ++ "/1 " ++ session_id,
            text,
        );
    }
}

fn whereTool(_: *const tools.Tool, ctx: tools.Context, arena: std.mem.Allocator, _: []const u8) tools.Result {
    ctx.show("hi\n");
    return tools.plainResult(arena, if (ctx.spill) |spill| spill.path else "none", false);
}

test "the calls of the session and of its child agents keep long output in the directory of the session" {
    var seeds: helpers.Sim.Seeds = .selected;
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = sim.io(0);
        var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        var tmp = try helpers.TempDir.init(io);
        defer tmp.cleanup();
        for ([_]?tools.Context.Spill{
            .{ .dir = tmp.dir, .sub_path = "id/output", .path = "/s/id/output" },
            null,
        }) |spill| {
            var kinds: tools.agent.Agents = .{};
            var builder: Registry.Builder = try .init(arena);
            try builder.register(
                .{ .name = "where", .description = "", .parameters_json = "{}", .execute = whereTool },
            );
            try builder.register(kinds.tool());
            const registry = builder.registry();
            var options = testOptions(&.{});
            options.registry = &registry;
            options.spill = spill;
            var harness: Harness = undefined;
            try harness.initOptions(io, &.{
                .{
                    .calls = &.{
                        toolCall("call-1", "where", "{}"),
                        toolCall("call-2", "agent__spawn", "{\"title\":\"look\",\"prompt\":\"where\"}"),
                    },
                    .finish = .tool_calls,
                    .prompt = "go",
                },
                .{ .text = &.{"waiting"}, .prompt = "go" },
                .{ .calls = &.{toolCall("sub-1", "where", "{}")}, .finish = .tool_calls, .prompt = "where" },
                .{ .text = &.{"found"}, .hold = true, .prompt = "where" },
                .{ .text = &.{"done"}, .prompt = "go" },
            }, options);
            defer harness.deinit();
            kinds.spawner = harness.core.spawner();
            try harness.runAndWake("go");

            const expected = if (spill) |given| given.path else "none";
            try testing.expectEqualStrings(expected, harness.script.answered(1).?.messages[2].tool_result.text);
            try testing.expectEqualStrings(expected, harness.script.answered(3).?.messages[2].tool_result.text);

            harness.log.collect();
            var output_ids: std.ArrayList([]const u8) = .empty;
            for (harness.log.events.items) |event| if (event == .tool_output) {
                try output_ids.append(arena, event.tool_output.call_id);
            };
            try testing.expectEqualDeep(@as([]const []const u8, &.{"call-1"}), output_ids.items);
        }
    }
}

/// A restart hook that records the call and fails.
fn hasAction(hints: []const ui_status.Hint, name: []const u8) bool {
    for (hints) |hint| if (std.mem.eql(u8, hint.name, name)) return true;
    return false;
}

const FailingRestart = struct {
    io: std.Io,
    asked: bool = false,
    model: ?[]const u8 = null,
    level: ?protocol.Level = null,
    called: std.Io.Event = .unset,
    cancelled: std.Io.Event = .unset,

    fn hook(self: *FailingRestart) Core.Restart {
        return .{ .ctx = self, .run = run, .cancel = cancel };
    }

    fn cancel(ctx: *anyopaque) void {
        const self: *FailingRestart = @ptrCast(@alignCast(ctx));
        self.cancelled.set(self.io);
    }

    fn run(ctx: *anyopaque, _: []const u8, model: ?[]const u8, level: protocol.Level) anyerror {
        const self: *FailingRestart = @ptrCast(@alignCast(ctx));
        self.asked = true;
        self.model = model;
        self.level = level;
        self.called.set(self.io);
        return error.FileNotFound;
    }
};

fn journalResumeRun(journal: *Journal) !bool {
    const bytes = try journal.snapshot(testing.allocator);
    defer testing.allocator.free(bytes);
    var loaded = try Journal.parse(testing.allocator, bytes);
    defer loaded.deinit(testing.allocator);
    return loaded.resume_run;
}

test "restart during a reply latches until the turn finishes, then runs hook" {
    var seeds: helpers.Sim.Seeds = .selected;
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = sim.io(0);
        var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena_state.deinit();
        var restart: FailingRestart = .{ .io = io };
        var options = testOptions(&.{});
        options.restart = restart.hook();
        var harness: Harness = undefined;
        try harness.initOptions(io, &.{.{ .text = &.{"pong"}, .hold = true }}, options);
        defer harness.deinit();

        try harness.submit("ping");
        try harness.log.waitFor(.text_delta, 1);
        try testing.expectEqual(.ok, try harness.roundTrip(.{ .restart = .{} }));
        try testing.expect(!restart.asked);
        harness.script.release();
        try harness.log.waitFor(.restarting, 1);
        try restart.called.waitTimeout(
            io,
            .{ .duration = .{ .raw = .fromSeconds(5), .clock = .awake } },
        );

        try testing.expect(restart.asked);
        try testing.expectEqualStrings("pong", try harness.log.text(arena_state.allocator()));
    }
}

test "a second restart without force does not interrupt a running turn" {
    var seeds: helpers.Sim.Seeds = .selected;
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = sim.io(0);
        var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena_state.deinit();
        var restart: FailingRestart = .{ .io = io };
        var options = testOptions(&.{});
        options.restart = restart.hook();
        var harness: Harness = undefined;
        try harness.initOptions(io, &.{.{ .text = &.{"pong"}, .hold = true }}, options);
        defer harness.deinit();

        try harness.submit("ping");
        try harness.log.waitFor(.text_delta, 1);
        try testing.expectEqual(.ok, try harness.roundTrip(.{ .restart = .{ .mode = .auto } }));
        try testing.expectEqual(.ok, try harness.roundTrip(.{ .restart = .{ .mode = .auto } }));
        try testing.expect(!restart.asked);

        harness.script.release();
        try harness.log.waitFor(.restarting, 1);
        try restart.called.waitTimeout(io, within);
        try testing.expect(restart.asked);
        try testing.expectEqualStrings("pong", try harness.log.text(arena_state.allocator()));
    }
}

test "latched restart waits for all attached UIs to receive restarting before exec" {
    var seeds: helpers.Sim.Seeds = .selected;
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = sim.io(0);
        var restart: FailingRestart = .{ .io = io };
        var options = testOptions(&.{});
        options.restart = restart.hook();
        var second_log: EventLog = .{ .io = io, .skip = helpers.isState };
        defer second_log.deinit();
        var valve: Valve = .{ .io = io, .log = &second_log };
        var harness: Harness = undefined;
        try harness.initOptions(io, &.{.{ .text = &.{"pong"}, .hold = true }}, options);
        defer harness.deinit();
        defer valve.open.set(io);
        try valve.attach(&harness);
        try harness.attachAgain();

        try harness.submit("ping");
        try harness.log.waitFor(.text_delta, 1);
        try testing.expectEqual(.ok, try harness.roundTrip(.{ .restart = .{} }));
        harness.script.release();
        try harness.log.waitFor(.restarting, 1);
        try testing.expectError(
            error.Timeout,
            restart.called.waitTimeout(io, .{ .duration = .{ .raw = .fromMilliseconds(50), .clock = .awake } }),
        );
        valve.open.set(io);
        try second_log.waitFor(.restarting, 1);
        try restart.called.waitTimeout(io, within);
    }
}

test "restart during a tool-call turn waits for tool results and logs resume in journal" {
    var seeds: helpers.Sim.Seeds = .selected;
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = sim.io(0);
        var tmp = try helpers.TempDir.init(io);
        defer tmp.cleanup();
        const journal = try testing.allocator.create(Journal);
        try journal.create(io, tmp.dir, "20261202T190000-01234567", tmp.path());

        var restart: FailingRestart = .{ .io = io };
        var options = testOptions(&.{});
        options.session_id = "20261202T190000-01234567";
        options.session_dir = tmp.dir;
        options.journal = journal;
        options.restart = restart.hook();
        var harness: Harness = undefined;
        try harness.initOptions(io, &.{
            .{
                .calls = &.{toolCall("c1", "echo", "{\"text\":\"hi\"}")},
                .finish = .tool_calls,
                .hold = true,
            },
            .{ .text = &.{"should not run before restart"} },
        }, options);
        defer harness.deinit();

        try harness.submit("go");
        try harness.log.waitFor(.reply_start, 1);
        try testing.expectEqual(.ok, try harness.roundTrip(.{ .restart = .{} }));
        try testing.expect(!restart.asked);
        harness.script.release();

        try restart.called.waitTimeout(
            io,
            .{ .duration = .{ .raw = .fromSeconds(5), .clock = .awake } },
        );
        try testing.expect(restart.asked);
        try testing.expect(try journalResumeRun(harness.core.root.journal.?));
        try testing.expect(harness.script.answered(1) == null);
    }
}

test "restart while a child agent runs latches until the child finishes and logs resume in journal" {
    var seeds: helpers.Sim.Seeds = .selected;
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = sim.io(0);
        var tmp = try helpers.TempDir.init(io);
        defer tmp.cleanup();
        const journal = try testing.allocator.create(Journal);
        try journal.create(io, tmp.dir, "20261202T190001-01234567", tmp.path());

        var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        var kinds: tools.agent.Agents = .{};
        const registry = try agentRegistry(arena, &kinds);
        var restart: FailingRestart = .{ .io = io };
        var options = testOptions(&.{});
        options.session_id = "20261202T190001-01234567";
        options.session_dir = tmp.dir;
        options.journal = journal;
        options.registry = &registry;
        options.restart = restart.hook();
        var harness: Harness = undefined;
        try harness.initOptions(io, &.{
            .{
                .calls = &.{toolCall("a", "agent__spawn", "{\"title\":\"one\",\"prompt\":\"look\"}")},
                .finish = .tool_calls,
                .prompt = "go",
            },
            .{ .text = &.{"waiting"}, .prompt = "go" },
            .{ .text = &.{"found"}, .hold = true, .prompt = "look" },
            .{ .text = &.{"thanks"}, .prompt = "go" },
        }, options);
        defer harness.deinit();
        kinds.spawner = harness.core.spawner();

        try harness.run("go");
        try testing.expectEqual(.ok, try harness.roundTrip(.{ .restart = .{} }));
        try harness.log.waitFor(.restart_pending, 1);
        var last_pending: ?protocol.RestartPending = null;
        for (harness.log.events.items) |event| switch (event) {
            .restart_pending => |r| last_pending = r,
            else => {},
        };
        try testing.expectEqual(.waiting, last_pending.?.state);
        try testing.expectEqualStrings("end of turn", last_pending.?.reason);
        try testing.expect(!restart.asked);
        harness.script.release();

        try restart.called.waitTimeout(
            io,
            .{ .duration = .{ .raw = .fromSeconds(5), .clock = .awake } },
        );
        try testing.expect(restart.asked);
        try testing.expect(try journalResumeRun(harness.core.root.journal.?));
    }
}

test "restart pauses a multi-turn child agent at turn boundary and resumes it with its tracking job" {
    var seeds: helpers.Sim.Seeds = .selected;
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = sim.io(0);
        var tmp = try helpers.TempDir.init(io);
        defer tmp.cleanup();
        const sid = "20261202T190009-01234567";

        var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();

        {
            const journal = try testing.allocator.create(Journal);
            try journal.create(io, tmp.dir, sid, tmp.path());

            var kinds: tools.agent.Agents = .{};
            const registry = try agentRegistry(arena, &kinds);
            var restart: FailingRestart = .{ .io = io };
            var options = testOptions(&.{});
            options.session_id = sid;
            options.session_dir = tmp.dir;
            options.journal = journal;
            options.registry = &registry;
            options.restart = restart.hook();
            var harness: Harness = undefined;
            try harness.initOptions(io, &.{
                .{
                    .calls = &.{toolCall("a", "agent__spawn", "{\"title\":\"worker\",\"prompt\":\"work\"}")},
                    .finish = .tool_calls,
                    .prompt = "go",
                },
                .{ .text = &.{"delegated"}, .prompt = "go" },
                .{
                    .calls = &.{toolCall("c1", "echo", "{\"text\":\"step1\"}")},
                    .finish = .tool_calls,
                    .hold = true,
                    .prompt = "work",
                },
                .{ .text = &.{"should not run before restart"}, .prompt = "work" },
            }, options);
            defer harness.deinit();
            kinds.spawner = harness.core.spawner();

            try harness.run("go");
            try testing.expectEqual(.ok, try harness.roundTrip(.{ .restart = .{} }));
            try harness.log.waitFor(.restart_pending, 1);
            try testing.expect(!restart.asked);

            harness.script.release();
            try restart.called.waitTimeout(
                io,
                .{ .duration = .{ .raw = .fromSeconds(5), .clock = .awake } },
            );
            try testing.expect(restart.asked);
            try testing.expect(harness.script.answered(3) == null);
        }

        {
            var child_journal: Journal = undefined;
            var child_loaded = try child_journal.openAgent(testing.allocator, io, tmp.dir, sid, 1, null);
            defer child_journal.close();
            defer child_loaded.deinit(testing.allocator);
            try testing.expect(child_loaded.resume_run);
            try testing.expectEqual(1, child_loaded.restart_trackers.len);
            try testing.expectEqualStrings(sid, child_loaded.restart_trackers[0].owner);
            try testing.expectEqual(1, child_loaded.restart_trackers[0].job_id);
        }

        const root_file = try arena.print("{s}.jsonl", .{sid});
        const root_bytes = try tmp.dir.readFileAlloc(io, root_file, testing.allocator, .limited(256 * 1024));
        defer testing.allocator.free(root_bytes);
        var root_loaded = try Journal.parse(testing.allocator, root_bytes);
        defer root_loaded.deinit(testing.allocator);
        try testing.expect(!root_loaded.resume_run);

        const resumed_journal = try testing.allocator.create(Journal);
        var opened = try resumed_journal.open(testing.allocator, io, tmp.dir, sid, null);
        defer opened.deinit(testing.allocator);
        var kinds2: tools.agent.Agents = .{};
        const registry2 = try agentRegistry(arena, &kinds2);
        var options2 = testOptions(&.{});
        options2.session_id = sid;
        options2.session_dir = tmp.dir;
        options2.journal = resumed_journal;
        options2.history = opened.history;
        opened.history = .empty;
        options2.registry = &registry2;
        var resumed: Harness = undefined;
        try resumed.initOptions(io, &.{
            .{ .text = &.{"child-finished"}, .prompt = "work" },
            .{ .text = &.{"parent-got-child"}, .prompt = "go" },
        }, options2);
        defer resumed.deinit();
        kinds2.spawner = resumed.core.spawner();

        resumed.core.resumeRun(false);
        try resumed.log.waitFor(.text_delta, 1);
        try resumed.waitIdle("");
        var saw_parent_reply = false;
        var saw_job_end = false;
        for (resumed.log.events.items) |event| switch (event) {
            .job_end => |ended| if (std.mem.endsWith(u8, ended.id, "/1")) {
                saw_job_end = true;
            },
            .text_delta => |delta| if (std.mem.find(u8, delta, "parent-got-child") != null) {
                saw_parent_reply = true;
            },
            else => {},
        };
        try testing.expect(saw_job_end);
        try testing.expect(saw_parent_reply);
    }
}

test "background lua job yields at sleep safe point on restart and records generic event in journal" {
    var seeds: helpers.Sim.Seeds = .selected;
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = sim.io(0);
        var tmp = try helpers.TempDir.init(io);
        defer tmp.cleanup();
        const sid = "20261202T190010-01234567";
        const journal = try testing.allocator.create(Journal);
        try journal.create(io, tmp.dir, sid, tmp.path());

        var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        var builder: Registry.Builder = try .init(arena);
        for (tools.builtin) |t| try builder.register(t.*);
        const registry = builder.registry();

        var restart: FailingRestart = .{ .io = io };
        var options = testOptions(&.{});
        options.session_id = sid;
        options.session_dir = tmp.dir;
        options.journal = journal;
        options.registry = &registry;
        options.restart = restart.hook();
        var harness: Harness = undefined;
        try harness.initOptions(io, &.{
            .{
                .calls = &.{toolCall(
                    "call-watch",
                    "lua",
                    "{\"script\":\"jig.time.sleep(60)\",\"background\":true}",
                )},
                .finish = .tool_calls,
                .prompt = "watch",
            },
            .{ .text = &.{"watching"}, .prompt = "watch" },
        }, options);
        defer harness.deinit();

        try harness.run("watch");
        try testing.expectEqual(1, harness.core.jobs.running());
        try testing.expectEqual(.ok, try harness.roundTrip(.{ .restart = .{} }));
        try restart.called.waitTimeout(
            io,
            .{ .duration = .{ .raw = .fromSeconds(5), .clock = .awake } },
        );
        try testing.expect(restart.asked);
        try testing.expect(try journalResumeRun(harness.core.root.journal.?));
        const snap = try harness.core.root.journal.?.snapshot(arena);
        const expected = "Background job #1 (lua: jig.time.sleep(60), call call-watch) " ++
            "stopped at a safe point (jig.time.sleep) for restart.";
        try testing.expect(std.mem.find(u8, snap, expected) != null);
        try testing.expect(std.mem.find(u8, snap, "jig.store state was preserved.") != null);
    }
}

test "background lua job waiting in job__wait yields on restart once child pauses at turn boundary" {
    var seeds: helpers.Sim.Seeds = .selected;
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = sim.io(0);
        var tmp = try helpers.TempDir.init(io);
        defer tmp.cleanup();
        const sid = "20261202T190011-01234567";
        const journal = try testing.allocator.create(Journal);
        try journal.create(io, tmp.dir, sid, tmp.path());

        var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        var kinds: tools.agent.Agents = .{};
        var builder: Registry.Builder = try .init(arena);
        try builder.register(.{
            .name = "echo",
            .description = "Echoes.",
            .parameters_json = "{\"type\":\"object\"}",
            .execute = echoTool,
        });
        for (tools.builtin) |t| try builder.register(t.*);
        try builder.register(kinds.tool());
        const registry = builder.registry();

        var restart: FailingRestart = .{ .io = io };
        var options = testOptions(&.{});
        options.session_id = sid;
        options.session_dir = tmp.dir;
        options.journal = journal;
        options.registry = &registry;
        options.agents = &kinds;
        options.restart = restart.hook();
        var harness: Harness = undefined;
        try harness.initOptions(io, &.{
            .{
                .calls = &.{toolCall("a", "agent__spawn", "{\"title\":\"worker\",\"prompt\":\"work\"}")},
                .finish = .tool_calls,
                .prompt = "go",
            },
            .{
                .calls = &.{toolCall(
                    "call-waiter",
                    "lua",
                    "{\"script\":\"jig.tools.job__wait({ id = 1, timeout = 60 })\",\"background\":true}",
                )},
                .finish = .tool_calls,
                .prompt = "go",
            },
            .{ .text = &.{"waiting"}, .prompt = "go" },
            .{
                .calls = &.{toolCall("c1", "echo", "{\"text\":\"step1\"}")},
                .finish = .tool_calls,
                .hold = true,
                .prompt = "work",
            },
            .{ .text = &.{"should not run before restart"}, .prompt = "work" },
        }, options);
        defer harness.deinit();
        kinds.spawner = harness.core.spawner();

        try harness.run("go");
        try testing.expectEqual(.ok, try harness.roundTrip(.{ .restart = .{} }));
        try harness.log.waitFor(.restart_pending, 1);
        try testing.expect(!restart.asked);

        harness.script.release();
        try restart.called.waitTimeout(
            io,
            .{ .duration = .{ .raw = .fromSeconds(5), .clock = .awake } },
        );
        try testing.expect(restart.asked);
        try testing.expect(harness.script.answered(4) == null);
        const snap = try harness.core.root.journal.?.snapshot(arena);
        const expected = "Background job #2 (lua: jig.tools.job__wait({ id = 1, timeout = 60 }), " ++
            "call call-waiter) stopped at a safe point (job__wait) for restart.";
        try testing.expect(std.mem.find(u8, snap, expected) != null);
    }
}

test "pending restart waits for non-yieldable job before yielding sleeping lua job so cancel preserves both" {
    var seeds: helpers.Sim.Seeds = .selected;
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = sim.io(0);
        var tmp = try helpers.TempDir.init(io);
        defer tmp.cleanup();
        const sid = "20261202T190012-01234567";
        const journal = try testing.allocator.create(Journal);
        try journal.create(io, tmp.dir, sid, tmp.path());

        var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        var builder: Registry.Builder = try .init(arena);
        for (tools.builtin) |t| try builder.register(t.*);
        const registry = builder.registry();

        const NonYieldable = struct {
            const Self = @This();
            io: std.Io,
            gate: std.Io.Event = .unset,

            fn run(_: tools.job.Jobs.Handle, raw: *anyopaque) tools.job.Jobs.Outcome {
                const self: *Self = @ptrCast(@alignCast(raw));
                self.gate.waitUncancelable(self.io);
                return .{ .status = .completed, .text = "blocker done" };
            }
            fn noop(_: std.mem.Allocator, _: std.Io, _: *anyopaque) void {}
        };
        var blocker: NonYieldable = .{ .io = io };

        var restart: FailingRestart = .{ .io = io };
        var options = testOptions(&.{});
        options.session_id = sid;
        options.session_dir = tmp.dir;
        options.journal = journal;
        options.registry = &registry;
        options.restart = restart.hook();
        var harness: Harness = undefined;
        try harness.initOptions(io, &.{
            .{
                .calls = &.{toolCall(
                    "call-watch",
                    "lua",
                    "{\"script\":\"jig.time.sleep(60)\",\"background\":true}",
                )},
                .finish = .tool_calls,
                .prompt = "watch",
            },
            .{ .text = &.{"watching"}, .prompt = "watch" },
        }, options);
        defer harness.deinit();

        try harness.run("watch");
        _ = try harness.core.jobs.startTask(harness.core.root.id, .{
            .tool = "bash",
            .label = "long build",
            .started = std.Io.Clock.awake.now(io),
            .state = &blocker,
            .run = NonYieldable.run,
            .deinit = NonYieldable.noop,
        });
        try testing.expectEqual(2, harness.core.jobs.running());
        try testing.expectEqual(1, harness.core.jobs.runningNonYieldable());

        try testing.expectEqual(.ok, try harness.roundTrip(.{ .restart = .{} }));
        try harness.log.waitFor(.restart_pending, 1);
        try testing.expect(!harness.core.jobs.restart_yield.isSet());
        try testing.expectEqual(2, harness.core.jobs.running());

        const cancelled = try harness.roundTrip(.{ .restart = .{ .mode = .cancel } });
        try testing.expectEqual(.ok, cancelled);
        try testing.expectEqual(2, harness.core.jobs.running());

        blocker.gate.set(io);
        _ = harness.core.jobs.stop(harness.core.root.id, 1);
    }
}

test "pending restart waits for a non-yieldable startCall tool before yielding a sleeping lua job" {
    var seeds: helpers.Sim.Seeds = .selected;
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = sim.io(0);
        var tmp = try helpers.TempDir.init(io);
        defer tmp.cleanup();
        const sid = "20261202T190014-01234567";
        const journal = try testing.allocator.create(Journal);
        try journal.create(io, tmp.dir, sid, tmp.path());

        const BusyTool = struct {
            const Self = @This();
            io: std.Io,
            entered: std.Io.Event = .unset,
            release: std.Io.Event = .unset,

            fn execute(tool: *const tools.Tool, _: tools.Context, _: std.mem.Allocator, _: []const u8) tools.Result {
                const self: *Self = @ptrCast(@alignCast(tool.ctx.?));
                self.entered.set(self.io);
                self.release.waitUncancelable(self.io);
                return .{ .text = "busy done" };
            }
        };
        var busy: BusyTool = .{ .io = io };
        const busy_tool: tools.Tool = .{
            .name = "busy_mcp",
            .description = "Non-yieldable background tool",
            .parameters_json = "{}",
            .background = .allowed,
            .execute = BusyTool.execute,
            .ctx = &busy,
        };

        var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        var builder: Registry.Builder = try .init(arena);
        for (tools.builtin) |t| try builder.register(t.*);
        try builder.register(busy_tool);
        const registry = builder.registry();

        var restart: FailingRestart = .{ .io = io };
        var options = testOptions(&.{});
        options.session_id = sid;
        options.session_dir = tmp.dir;
        options.journal = journal;
        options.registry = &registry;
        options.restart = restart.hook();
        var harness: Harness = undefined;
        try harness.initOptions(io, &.{
            .{
                .calls = &.{
                    toolCall("call-watch", "lua", "{\"script\":\"jig.time.sleep(60)\",\"background\":true}"),
                    toolCall("call-mcp", "busy_mcp", "{\"background\":true}"),
                },
                .finish = .tool_calls,
                .prompt = "go",
            },
            .{ .text = &.{"running"}, .prompt = "go" },
        }, options);
        defer harness.deinit();

        try harness.run("go");
        busy.entered.waitUncancelable(io);
        var waited: usize = 0;
        while (harness.core.jobs.runningNonYieldable() != 1 and waited < 500) : (waited += 1) {
            io.sleep(.fromMilliseconds(1), .awake) catch {}; // ziglint-ignore: Z026
        }
        try testing.expectEqual(2, harness.core.jobs.running());
        try testing.expectEqual(1, harness.core.jobs.runningNonYieldable());

        try testing.expectEqual(.ok, try harness.roundTrip(.{ .restart = .{} }));
        try harness.log.waitFor(.restart_pending, 1);
        try testing.expect(!harness.core.jobs.restart_yield.isSet());
        try testing.expectEqual(2, harness.core.jobs.running());

        busy.release.set(io);
        try restart.called.waitTimeout(io, .{ .duration = .{ .raw = .fromSeconds(5), .clock = .awake } });
        try testing.expect(restart.asked);
    }
}

test "second non-force restart returns busy while an in-place reload is preparing" {
    var seeds: helpers.Sim.Seeds = .selected;
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = sim.io(0);
        const SlowReload = struct {
            const Self = @This();
            io: std.Io,
            entered: std.Io.Event = .unset,
            release: std.Io.Event = .unset,

            fn prepare(ctx: *anyopaque) anyerror!Core.Reload.Prepared {
                const self: *Self = @ptrCast(@alignCast(ctx));
                self.entered.set(self.io);
                self.release.waitUncancelable(self.io);
                return .needs_exec;
            }
            fn noop(_: *anyopaque, _: *anyopaque) void {}
        };
        var reload: SlowReload = .{ .io = io };
        var restart: FailingRestart = .{ .io = io };
        var options = testOptions(&.{});
        options.reload = .{
            .ctx = &reload,
            .prepare = SlowReload.prepare,
            .activate = SlowReload.noop,
            .discard = SlowReload.noop,
        };
        options.restart = restart.hook();
        var harness: Harness = undefined;
        try harness.initOptions(io, &.{}, options);
        defer harness.deinit();

        _ = try harness.send(.{ .restart = .{} });
        reload.entered.waitUncancelable(io);

        try testing.expectEqual(.busy, try harness.roundTrip(.{ .restart = .{} }));
        try testing.expect(!restart.asked);

        reload.release.set(io);
        try restart.called.waitTimeout(io, .{ .duration = .{ .raw = .fromSeconds(5), .clock = .awake } });
        try testing.expect(restart.asked);
    }
}

test "Session.refreshPlace retains the old place in left and updates seen.cwd" {
    var seeds: helpers.Sim.Seeds = .selected;
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = sim.io(0);
        const options = testOptions(&.{});
        var harness: Harness = undefined;
        try harness.initOptions(io, &.{}, options);
        defer harness.deinit();

        const old = harness.core.root.place;
        var next_place: Place = .{ .cwd = "/tmp/refreshed-place" };
        harness.core.invalidatePlaces(&next_place);
        try testing.expect(old.isStale());
        try harness.core.root.refreshPlace();

        try testing.expect(harness.core.root.place == &next_place);
        try testing.expectEqualStrings("/tmp/refreshed-place", harness.core.root.seen.cwd);
        try testing.expectEqual(1, harness.core.root.left.items.len);
        try testing.expect(harness.core.root.left.items[0] == old);

        harness.core.root.pruneStaleLeft();
        try testing.expectEqual(0, harness.core.root.left.items.len);
    }
}

test "in-place reload reclaims retired generations once the loop reaches a safe point" {
    var seeds: helpers.Sim.Seeds = .selected;
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = sim.io(0);
        const Gen = struct {
            const Self = @This();
            arena: std.heap.ArenaAllocator,
            agents_set: tools.agent.Agents = .{},
            place: Place = .{ .cwd = "" },

            fn create(gpa: std.mem.Allocator, index: usize) !*Self {
                const self = try gpa.create(Self);
                errdefer gpa.destroy(self);
                self.* = .{ .arena = .init(gpa) };
                errdefer self.arena.deinit();
                const a = self.arena.allocator();
                const cwd = try a.print("/tmp/reloaded-{d}", .{index});
                const model = try a.print("gen-{d}-model", .{index});
                self.agents_set = .{ .root_agent = .{ .name = "default", .description = "", .model = model } };
                self.place = .{ .cwd = cwd, .agents = &self.agents_set };
                return self;
            }

            fn destroy(self: *Self, gpa: std.mem.Allocator) void {
                self.place.rc.assertUnreferenced();
                self.arena.deinit();
                self.* = undefined;
                gpa.destroy(self);
            }
        };

        const HookSpy = struct {
            const Self = @This();
            gpa: std.mem.Allocator,
            last_cwd: ?[]u8 = null,
            last_model: ?[]u8 = null,

            fn deinit(self: *Self) void {
                if (self.last_cwd) |s| self.gpa.free(s);
                if (self.last_model) |s| self.gpa.free(s);
                self.* = undefined;
            }

            fn runStart(
                ctx: ?*anyopaque,
                run: tools.Context.Metadata,
                _: ?*const Latch,
                _: *Diagnostics,
            ) anyerror!void {
                const self: *Self = @ptrCast(@alignCast(ctx.?));
                if (self.last_cwd) |s| self.gpa.free(s);
                self.last_cwd = if (run.cwd) |cwd| try self.gpa.dupe(u8, cwd) else null;
                if (self.last_model) |s| self.gpa.free(s);
                self.last_model = if (run.agent) |def|
                    if (def.model) |m| try self.gpa.dupe(u8, m) else null
                else
                    null;
            }
        };

        const TrackingReload = struct {
            const Self = @This();
            gpa: std.mem.Allocator,
            registry: *const Registry,
            active: ?*Gen = null,
            retired: std.ArrayList(*Gen) = .empty,
            activated: usize = 0,
            reclaimed: usize = 0,

            fn deinit(self: *Self) void {
                if (self.active) |g| g.destroy(self.gpa);
                for (self.retired.items) |g| g.destroy(self.gpa);
                self.retired.deinit(self.gpa);
                self.* = undefined;
            }

            fn prepare(ctx: *anyopaque) anyerror!Core.Reload.Prepared {
                const self: *Self = @ptrCast(@alignCast(ctx));
                try self.retired.ensureUnusedCapacity(self.gpa, 1);
                const gen = try Gen.create(self.gpa, self.activated + 1);
                return .{ .ready = .{
                    .token = gen,
                    .registry = self.registry,
                    .first_place = &gen.place,
                } };
            }

            fn activate(ctx: *anyopaque, token: *anyopaque) void {
                const self: *Self = @ptrCast(@alignCast(ctx));
                const gen: *Gen = @ptrCast(@alignCast(token));
                if (self.active) |prev| self.retired.appendAssumeCapacity(prev);
                self.active = gen;
                self.activated += 1;
            }

            fn discard(ctx: *anyopaque, token: *anyopaque) void {
                const self: *Self = @ptrCast(@alignCast(ctx));
                const gen: *Gen = @ptrCast(@alignCast(token));
                gen.destroy(self.gpa);
            }

            fn reclaim(ctx: *anyopaque) bool {
                const self: *Self = @ptrCast(@alignCast(ctx));
                for (self.retired.items) |gen| gen.destroy(self.gpa);
                self.retired.clearRetainingCapacity();
                self.reclaimed += 1;
                return true;
            }
        };

        var guard_alloc: helpers.GuardAllocator = .init(testing.allocator, io);
        defer guard_alloc.deinit();
        var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena_state.deinit();
        var spy: HookSpy = .{ .gpa = testing.allocator };
        defer spy.deinit();
        var builder: Registry.Builder = try .init(arena_state.allocator());
        try builder.hook(.{ .name = "spy", .ctx = &spy, .run_start = HookSpy.runStart });
        const reg = builder.registry();
        var tracker: TrackingReload = .{ .gpa = guard_alloc.allocator(), .registry = &reg };
        defer tracker.deinit();
        var options = testOptions(&.{});
        options.registry = &reg;
        options.reload = .{
            .ctx = &tracker,
            .prepare = TrackingReload.prepare,
            .activate = TrackingReload.activate,
            .discard = TrackingReload.discard,
            .reclaim = TrackingReload.reclaim,
        };
        var harness: Harness = undefined;
        try harness.initOptions(io, &.{
            .{ .text = &.{"busy"}, .hold = true },
            .{ .text = &.{"busy2"}, .hold = true },
            .{ .text = &.{"after-reclaim"} },
        }, options);
        defer harness.deinit();

        const initial_place = harness.core.root.place;
        try harness.submit("go");
        try harness.log.waitFor(.text_delta, 1);

        try testing.expectEqual(.ok, try harness.roundTrip(.{ .restart = .{} }));
        try testing.expectEqual(1, tracker.activated);
        try testing.expectEqual(0, tracker.reclaimed);

        harness.script.release();
        try harness.waitIdle("");
        _ = try harness.roundTrip(.{ .status = .{} });
        try testing.expectEqual(1, tracker.reclaimed);
        try testing.expect(initial_place.isStale());
        try testing.expect(harness.core.root.place == &tracker.active.?.place);
        try testing.expectEqual(0, harness.core.root.left.items.len);

        harness.script.released.reset();
        try harness.submit("go2");
        try harness.log.waitFor(.text_delta, 2);

        try testing.expectEqual(.ok, try harness.roundTrip(.{ .restart = .{} }));
        try testing.expectEqual(2, tracker.activated);
        try testing.expectEqual(1, tracker.reclaimed);

        harness.script.release();
        try harness.waitIdle("");
        _ = try harness.roundTrip(.{ .status = .{} });
        try testing.expectEqual(2, tracker.reclaimed);
        try testing.expect(harness.core.root.place == &tracker.active.?.place);
        try testing.expectEqual(0, harness.core.root.left.items.len);

        try harness.run("go3");
        try testing.expectEqualStrings("/tmp/reloaded-2", spy.last_cwd.?);
        try testing.expectEqualStrings("gen-2-model", spy.last_model.?);
    }
}

test "Session.journaled_cwd stays valid after reload frees a built Place" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(io, "a", .default_dir);
    try tmp.dir.createDir(io, "b", .default_dir);

    var a_buf: [std.fs.max_path_bytes]u8 = undefined;
    const a_dir = try tmp.dir.openDir(io, "a", .{});
    defer a_dir.close(io);
    const a_real = a_buf[0..try a_dir.realPath(io, &a_buf)];

    var b_buf: [std.fs.max_path_bytes]u8 = undefined;
    const b_dir = try tmp.dir.openDir(io, "b", .{});
    defer b_dir.close(io);
    const b_real = b_buf[0..try b_dir.realPath(io, &b_buf)];

    const PlaceMaker = struct {
        const Self = @This();
        gpa: std.mem.Allocator,
        fn build(raw: *anyopaque, cwd: []const u8) anyerror!*Place {
            const self: *Self = @ptrCast(@alignCast(raw));
            const place = try self.gpa.create(Place);
            errdefer self.gpa.destroy(place);
            place.* = .{ .cwd = try self.gpa.dupe(u8, cwd) };
            return place;
        }
        fn destroy(raw: *anyopaque, place: *Place) void {
            const self: *Self = @ptrCast(@alignCast(raw));
            self.gpa.free(place.cwd);
            self.gpa.destroy(place);
        }
    };

    var guard_alloc: helpers.GuardAllocator = .init(testing.allocator, io);
    defer guard_alloc.deinit();
    var maker: PlaceMaker = .{ .gpa = guard_alloc.allocator() };
    var options = testOptions(&.{});
    options.cwd = a_real;
    options.places = .{ .ctx = &maker, .build = PlaceMaker.build, .free = PlaceMaker.destroy };

    var harness: Harness = undefined;
    try harness.initOptions(io, &.{
        .{ .text = &.{"first"} },
        .{ .text = &.{"second"} },
    }, options);
    defer harness.deinit();

    try harness.core.root.enter(b_real);
    try harness.run("turn 1");

    var next_first: Place = .{ .cwd = a_real };
    harness.core.invalidatePlaces(&next_first);
    try harness.core.root.refreshPlace();
    harness.core.root.pruneStaleLeft();

    try harness.run("turn 2");
    try testing.expectEqualStrings(b_real, harness.core.root.journaled_cwd.?);
}

fn fuzzReloadSchedule(input: []const u8) !void {
    const seed: u64 = if (input.len >= 2)
        (@as(u64, input[0]) << 8) | input[1]
    else if (input.len == 1)
        input[0]
    else
        0;
    var sim: helpers.Sim = undefined;
    try sim.init(.{ .seed = seed });
    defer sim.deinit();
    const io = sim.io(0);

    const Gen = struct {
        const Self = @This();
        arena: std.heap.ArenaAllocator,
        vars: Vars,
        agents_set: tools.agent.Agents = .{},
        place: Place = .{ .cwd = "" },

        fn create(gpa: std.mem.Allocator, gen_io: std.Io, index: usize) !*Self {
            const self = try gpa.create(Self);
            errdefer gpa.destroy(self);
            self.* = .{ .arena = .init(gpa), .vars = .init(gpa, gen_io) };
            errdefer {
                self.vars.deinit();
                self.arena.deinit();
            }
            const a = self.arena.allocator();
            const cwd = try a.print("/tmp/fuzz-gen-{d}", .{index});
            const model = try a.print("fuzz-model-{d}", .{index});
            self.agents_set = .{ .root_agent = .{ .name = "default", .description = "", .model = model } };
            self.place = .{ .cwd = cwd, .agents = &self.agents_set };
            return self;
        }

        fn destroy(self: *Self, gpa: std.mem.Allocator) void {
            self.place.rc.assertUnreferenced();
            self.vars.deinit();
            self.arena.deinit();
            self.* = undefined;
            gpa.destroy(self);
        }
    };

    const HookSpy = struct {
        const Self = @This();
        gpa: std.mem.Allocator,
        last_cwd: ?[]u8 = null,
        last_model: ?[]u8 = null,

        fn deinit(self: *Self) void {
            if (self.last_cwd) |s| self.gpa.free(s);
            if (self.last_model) |s| self.gpa.free(s);
            self.* = undefined;
        }

        fn runStart(
            ctx: ?*anyopaque,
            run: tools.Context.Metadata,
            _: ?*const Latch,
            _: *Diagnostics,
        ) anyerror!void {
            const self: *Self = @ptrCast(@alignCast(ctx.?));
            if (self.last_cwd) |s| self.gpa.free(s);
            self.last_cwd = if (run.cwd) |cwd| try self.gpa.dupe(u8, cwd) else null;
            if (self.last_model) |s| self.gpa.free(s);
            self.last_model = if (run.agent) |def|
                if (def.model) |m| try self.gpa.dupe(u8, m) else null
            else
                null;
        }
    };

    const FuzzReload = struct {
        const Self = @This();
        gpa: std.mem.Allocator,
        io: std.Io,
        registry: *const Registry,
        active: ?*Gen = null,
        retired: std.ArrayList(*Gen) = .empty,
        activated: usize = 0,

        fn deinit(self: *Self) void {
            if (self.active) |g| g.destroy(self.gpa);
            for (self.retired.items) |g| g.destroy(self.gpa);
            self.retired.deinit(self.gpa);
            self.* = undefined;
        }

        fn prepare(ctx: *anyopaque) anyerror!Core.Reload.Prepared {
            const self: *Self = @ptrCast(@alignCast(ctx));
            try self.retired.ensureUnusedCapacity(self.gpa, 1);
            const gen = try Gen.create(self.gpa, self.io, self.activated + 1);
            return .{ .ready = .{
                .token = gen,
                .registry = self.registry,
                .first_place = &gen.place,
                .vars = &gen.vars,
            } };
        }

        fn activate(ctx: *anyopaque, token: *anyopaque) void {
            const self: *Self = @ptrCast(@alignCast(ctx));
            const gen: *Gen = @ptrCast(@alignCast(token));
            if (self.active) |prev| self.retired.appendAssumeCapacity(prev);
            self.active = gen;
            self.activated += 1;
        }

        fn discard(ctx: *anyopaque, token: *anyopaque) void {
            const self: *Self = @ptrCast(@alignCast(ctx));
            const gen: *Gen = @ptrCast(@alignCast(token));
            gen.destroy(self.gpa);
        }

        fn reclaim(ctx: *anyopaque) bool {
            const self: *Self = @ptrCast(@alignCast(ctx));
            var i: usize = 0;
            while (i < self.retired.items.len) {
                const gen = self.retired.items[i];
                if (gen.place.users() == 0) {
                    _ = self.retired.swapRemove(i);
                    gen.destroy(self.gpa);
                } else {
                    i += 1;
                }
            }
            return self.retired.items.len == 0;
        }
    };

    var guard_alloc: helpers.GuardAllocator = .init(testing.allocator, io);
    defer guard_alloc.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    var spy: HookSpy = .{ .gpa = testing.allocator };
    defer spy.deinit();
    var builder: Registry.Builder = try .init(arena_state.allocator());
    try builder.hook(.{ .name = "fuzz-spy", .ctx = &spy, .run_start = HookSpy.runStart });
    const reg = builder.registry();

    var reloader: FuzzReload = .{ .gpa = guard_alloc.allocator(), .io = io, .registry = &reg };
    defer reloader.deinit();

    var steps: [16]Scripted.Step = undefined;
    for (&steps) |*s| s.* = .{ .text = &.{"ok"}, .hold = true };
    var options = testOptions(&.{});
    options.registry = &reg;
    options.reload = .{
        .ctx = &reloader,
        .prepare = FuzzReload.prepare,
        .activate = FuzzReload.activate,
        .discard = FuzzReload.discard,
        .reclaim = FuzzReload.reclaim,
    };

    var harness: Harness = undefined;
    try harness.initOptions(io, &steps, options);
    defer harness.deinit();

    const ops = input[if (input.len >= 2) 2 else input.len..];
    const max_ops = @min(ops.len, 10);
    var busy = false;
    var deltas: usize = 0;
    for (ops[0..max_ops]) |byte| {
        switch (byte % 5) {
            0 => if (!busy and deltas < 12) {
                harness.script.released.reset();
                try harness.submit("step");
                deltas += 1;
                try harness.log.waitFor(.text_delta, deltas);
                busy = true;
            },
            1 => if (busy) {
                harness.script.release();
                try harness.waitIdle("");
                busy = false;
            },
            2 => {
                _ = try harness.roundTrip(.{ .restart = .{} });
            },
            3 => if (harness.core.currentVars()) |vars| {
                try vars.set("k", "\"v\"", false);
            },
            4 => {
                _ = try harness.roundTrip(.{ .status = .{} });
            },
            else => unreachable,
        }
    }

    if (busy) {
        harness.script.release();
        try harness.waitIdle("");
    }
    _ = try harness.roundTrip(.{ .status = .{} });
    try testing.expectEqual(@as(usize, 0), reloader.retired.items.len);
    try testing.expect(!harness.core.root.place.isStale());
    try testing.expectEqual(@as(usize, 0), harness.core.root.left.items.len);

    harness.script.release();
    try harness.run("final");
    if (reloader.active) |active| {
        try testing.expectEqualStrings(active.place.cwd, spy.last_cwd.?);
        try testing.expectEqualStrings(active.agents_set.root().model.?, spy.last_model.?);
    }
}

test "fuzz in-place reload schedules keep places and generations sound" {
    try helpers.fuzzBytes(32, fuzzReloadSchedule, &.{
        &.{ 0, 0, 0, 2, 1, 0, 2, 1, 4 },
        &.{ 0, 1, 0, 2, 3, 2, 1, 3, 4 },
        &.{ 0, 2, 2, 2, 0, 2, 3, 1, 4 },
    });
}

test "prompts submitted while a restart waits on a background job stay queued and flush on restart" {
    var seeds: helpers.Sim.Seeds = .selected;
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = sim.io(0);
        var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();

        var tmp = try helpers.TempDir.init(io);
        defer tmp.cleanup();
        const journal = try testing.allocator.create(Journal);
        try journal.create(io, tmp.dir, "20261202T190005-01234567", tmp.path());

        var kinds: tools.agent.Agents = .{};
        const registry = try agentRegistry(arena, &kinds);
        var restart: FailingRestart = .{ .io = io };
        var options = testOptions(&.{});
        options.session_id = "20261202T190005-01234567";
        options.session_dir = tmp.dir;
        options.registry = &registry;
        options.restart = restart.hook();
        options.journal = journal;
        var harness: Harness = undefined;
        try harness.initOptions(io, &.{
            .{
                .calls = &.{toolCall("a", "agent__spawn", "{\"title\":\"one\",\"prompt\":\"look\"}")},
                .finish = .tool_calls,
                .prompt = "go",
            },
            .{ .text = &.{"waiting"}, .prompt = "go" },
            .{ .text = &.{"found"}, .hold = true, .prompt = "look" },
        }, options);
        defer harness.deinit();
        harness.log.skip = helpers.isActionState;
        kinds.spawner = harness.core.spawner();

        try harness.run("go");
        const prompts_before = harness.log.count(.prompt_start);
        const queued_before = harness.log.count(.queued_prompt);
        try testing.expectEqual(.ok, try harness.roundTrip(.{ .restart = .{} }));
        try harness.log.waitFor(.restart_pending, 1);

        try harness.submit("after restart");
        try harness.log.waitFor(.queued_prompt, queued_before + 1);
        _ = try harness.roundTrip(.{ .status = .{} });
        try testing.expectEqual(prompts_before, harness.log.count(.prompt_start));

        harness.script.release();
        try restart.called.waitTimeout(
            io,
            .{ .duration = .{ .raw = .fromSeconds(5), .clock = .awake } },
        );
        try testing.expect(restart.asked);
        try testing.expect(try journalResumeRun(harness.core.root.journal.?));
        try harness.log.waitFor(.prompt_start, prompts_before + 1);
    }
}

test "cancelling a pending restart clears status, runs queued prompts, and does not restart" {
    var seeds: helpers.Sim.Seeds = .selected;
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = sim.io(0);
        var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();

        var tmp = try helpers.TempDir.init(io);
        defer tmp.cleanup();
        const journal = try testing.allocator.create(Journal);
        try journal.create(io, tmp.dir, "20261202T190006-01234567", tmp.path());

        var kinds: tools.agent.Agents = .{};
        const registry = try agentRegistry(arena, &kinds);
        var restart: FailingRestart = .{ .io = io };
        var options = testOptions(&.{});
        options.session_id = "20261202T190006-01234567";
        options.session_dir = tmp.dir;
        options.registry = &registry;
        options.restart = restart.hook();
        options.journal = journal;
        var harness: Harness = undefined;
        try harness.initOptions(io, &.{
            .{
                .calls = &.{toolCall("a", "agent__spawn", "{\"title\":\"one\",\"prompt\":\"look\"}")},
                .finish = .tool_calls,
                .prompt = "go",
            },
            .{ .text = &.{"waiting"}, .prompt = "go" },
            .{ .text = &.{"found"}, .hold = true, .prompt = "look" },
            .{ .text = &.{"resumed"}, .prompt = "after cancel" },
            .{ .text = &.{"done"} },
        }, options);
        defer harness.deinit();
        harness.log.skip = helpers.isActionState;
        kinds.spawner = harness.core.spawner();

        try harness.run("go");
        const prompts_before = harness.log.count(.prompt_start);
        try testing.expectEqual(.ok, try harness.roundTrip(.{ .restart = .{} }));
        try harness.log.waitFor(.restart_pending, 1);

        try harness.submit("after cancel");
        _ = try harness.roundTrip(.{ .status = .{} });
        try testing.expectEqual(prompts_before, harness.log.count(.prompt_start));

        try testing.expectEqual(.ok, try harness.roundTrip(.{ .restart = .{ .mode = .cancel } }));
        try harness.log.waitFor(.restart_pending, 2);
        var last_pending: protocol.RestartPending = .{ .state = .waiting, .reason = "unchanged" };
        for (harness.log.events.items) |event| switch (event) {
            .restart_pending => |r| last_pending = r,
            else => {},
        };
        try testing.expectEqual(.none, last_pending.state);
        try testing.expectEqualStrings("", last_pending.reason);
        try harness.log.waitFor(.prompt_start, prompts_before + 1);

        harness.script.release();
        try harness.waitIdle("");
        _ = try harness.roundTrip(.{ .status = .{} });
        try testing.expect(!restart.asked);
    }
}

test "cancelling a pending restart while idle is idempotent and cancelling a forced restart is busy" {
    var seeds: helpers.Sim.Seeds = .selected;
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = sim.io(0);
        var restart: FailingRestart = .{ .io = io };
        var options = testOptions(&.{});
        options.restart = restart.hook();
        var harness: Harness = undefined;
        try harness.initOptions(io, &.{
            .{ .text = &.{"partial"}, .hold = true },
        }, options);
        defer harness.deinit();

        try testing.expectEqual(.ok, try harness.roundTrip(.{ .restart = .{ .mode = .cancel } }));
        try testing.expect(!restart.asked);

        try harness.submit("hello");
        try harness.log.waitFor(.text_delta, 1);
        try testing.expectEqual(.ok, try harness.roundTrip(.{ .restart = .{ .mode = .force } }));
        try testing.expectEqual(.busy, try harness.roundTrip(.{ .restart = .{ .mode = .cancel } }));
        harness.script.release();
        try restart.called.waitTimeout(
            io,
            .{ .duration = .{ .raw = .fromSeconds(5), .clock = .awake } },
        );
        try testing.expect(restart.asked);
    }
}

test "forced restart interrupts an active reply with interrupted by restart and logs resume in journal" {
    var seeds: helpers.Sim.Seeds = .selected;
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = sim.io(0);
        var tmp = try helpers.TempDir.init(io);
        defer tmp.cleanup();
        const journal = try testing.allocator.create(Journal);
        try journal.create(io, tmp.dir, "20261202T190002-01234567", tmp.path());

        var restart: FailingRestart = .{ .io = io };
        var options = testOptions(&.{});
        options.session_id = "20261202T190002-01234567";
        options.session_dir = tmp.dir;
        options.journal = journal;
        options.restart = restart.hook();
        var harness: Harness = undefined;
        try harness.initOptions(io, &.{.{ .text = &.{"partial"}, .wait_for_abort = true }}, options);
        defer harness.deinit();

        try harness.submit("ping");
        try harness.log.waitFor(.text_delta, 1);
        try testing.expectEqual(.ok, try harness.roundTrip(.{ .restart = .{ .mode = .force } }));

        try restart.called.waitTimeout(
            io,
            .{ .duration = .{ .raw = .fromSeconds(5), .clock = .awake } },
        );
        try testing.expect(restart.asked);
        try testing.expect(try journalResumeRun(harness.core.root.journal.?));

        const snapshot = try harness.core.root.journal.?.snapshot(testing.allocator);
        defer testing.allocator.free(snapshot);
        try testing.expect(std.mem.find(u8, snapshot, "interrupted by restart") != null);
    }
}

test "resume_run sends the next request on startup when history ends in a tool result" {
    var seeds: helpers.Sim.Seeds = .selected;
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = sim.io(0);
        var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena_state.deinit();
        var history: Journal.History = .empty;
        errdefer Journal.deinitHistory(testing.allocator, &history);
        try history.append(testing.allocator, .{
            .id = 1,
            .message = .{ .user = .{ .text = try testing.allocator.dupe(u8, "go") } },
        });
        const calls = try testing.allocator.alloc(ToolCall, 1);
        calls[0] = .{
            .id = try testing.allocator.dupe(u8, "c1"),
            .name = try testing.allocator.dupe(u8, "echo"),
            .args_json = try testing.allocator.dupe(u8, "{}"),
        };
        try history.append(testing.allocator, .{
            .id = 2,
            .message = .{ .assistant = .{ .text = try testing.allocator.dupe(u8, ""), .tool_calls = calls } },
        });
        try history.append(testing.allocator, .{
            .id = 3,
            .message = .{ .tool_result = .{
                .call_id = try testing.allocator.dupe(u8, "c1"),
                .text = try testing.allocator.dupe(u8, "done"),
            } },
        });

        var gate: std.Io.Event = .unset;
        var options = testOptions(&.{});
        options.history = history.slice();
        var harness: Harness = undefined;
        try harness.initOptions(io, &.{.{ .text = &.{"continued"}, .gate = &gate }}, options);
        history = .empty;
        defer harness.deinit();

        harness.core.resumeRun(true);
        gate.set(io);
        try harness.log.waitFor(.text_delta, 1);
        try harness.log.waitForRunEnds(1);
        try testing.expectEqualStrings("continued", try harness.log.text(arena_state.allocator()));
    }
}

test "idle restart runs hook with selection and reports failure" {
    var seeds: helpers.Sim.Seeds = .selected;
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = sim.io(0);
        var restart: FailingRestart = .{ .io = io };
        var options = testOptions(&.{});
        options.restart = restart.hook();
        options.models = &choices;
        var harness: Harness = undefined;
        try harness.initOptions(io, &.{}, options);
        defer harness.deinit();

        _ = try harness.setModel("plain");
        try testing.expectEqual(.ok, try harness.roundTrip(.{ .restart = .{} }));

        try restart.called.waitTimeout(
            io,
            .{ .duration = .{ .raw = .fromSeconds(5), .clock = .awake } },
        );
        try testing.expect(restart.asked);
        try testing.expectEqualStrings("fake/plain", restart.model.?);
        try testing.expectEqual(protocol.default_level, restart.level.?);
        try harness.attachAgain();
        try testing.expect(hasNotice(&harness, "cannot restart: FileNotFound"));
    }
}

test "a wake while the answer to a restart is on its way waits for the restart" {
    var seeds: helpers.Sim.Seeds = .selected;
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = sim.io(0);
        var restart: FailingRestart = .{ .io = io };
        var options = testOptions(&.{});
        options.restart = restart.hook();
        var shut: EventLog = .{ .io = io, .skip = helpers.isState };
        defer shut.deinit();
        var valve: Valve = .{ .io = io, .log = &shut };
        var harness: Harness = undefined;
        try harness.initOptions(io, &.{.{ .text = &.{"woken"}, .hold = true }}, options);
        defer harness.deinit();
        defer valve.open.set(io);
        try valve.attach(&harness);

        try harness.sendFrom(valve.sink(), .{ .restart = .{} });
        harness.core.raise("", "bash", "job 1 ended");
        const deadline = std.Io.Clock.awake.now(io).addDuration(.fromMilliseconds(200));
        while (harness.script.count() == 0 and std.Io.Clock.awake.now(io).compare(.lt, deadline)) {
            try io.sleep(.fromMilliseconds(5), .awake);
        }
        valve.open.set(io);

        try restart.called.waitTimeout(io, within);
        try harness.script.waitForCount(1);
    }
}

test "a restart whose answer the UI refused is cancelled when the UI's connection closes" {
    var seeds: helpers.Sim.Seeds = .selected;
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = sim.io(0);
        const Refuser = struct {
            const Self = @This();
            log: *EventLog,
            refusing: std.atomic.Value(bool) = .init(false),

            fn sink(self: *Self) DeliverySink {
                return .{ .ctx = self, .sendFn = send };
            }

            fn send(ctx: *anyopaque, delivery: protocol.Delivery) bool {
                const self: *Self = @ptrCast(@alignCast(ctx));
                if (self.refusing.load(.acquire)) return false;
                return self.log.deliveries().send(delivery);
            }
        };
        var restart: FailingRestart = .{ .io = io };
        var options = testOptions(&.{});
        options.restart = restart.hook();
        var log: EventLog = .{ .io = io, .skip = helpers.isState };
        defer log.deinit();
        var refuser: Refuser = .{ .log = &log };
        var harness: Harness = undefined;
        try harness.initOptions(io, &.{}, options);
        defer harness.deinit();
        try testing.expectEqual(.ok, try harness.roundTrip(.detach));
        try harness.sendFrom(refuser.sink(), .{ .attach = .{} });
        try log.waitFor(.response, 1);

        refuser.refusing.store(true, .release);
        try harness.sendFrom(refuser.sink(), .{ .restart = .{} });
        try harness.unlink(refuser.sink());

        try restart.cancelled.waitTimeout(io, within);
        try testing.expect(!restart.asked);
    }
}

test "restart and stop are busy while a restart waits for its UI" {
    var seeds: helpers.Sim.Seeds = .selected;
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = sim.io(0);
        var restart: FailingRestart = .{ .io = io };
        var options = testOptions(&.{});
        options.restart = restart.hook();
        var held: EventLog = .{ .io = io, .skip = helpers.isState };
        defer held.deinit();
        var valve: Valve = .{ .io = io, .log = &held };
        var harness: Harness = undefined;
        try harness.initOptions(io, &.{}, options);
        defer harness.deinit();
        defer valve.open.set(io);
        try valve.attach(&harness);
        try harness.attachAgain();

        try harness.sendFrom(valve.sink(), .{ .restart = .{} });
        try testing.expectEqual(.busy, try harness.roundTrip(.{ .restart = .{} }));
        try testing.expectEqual(.busy, try harness.roundTrip(.stop));
        valve.open.set(io);

        try restart.called.waitTimeout(io, within);
        try testing.expectEqual(.ok, try harness.roundTrip(try harness.interruptRoot()));
        try testing.expect(hasNotice(&harness, "cannot restart: FileNotFound"));
    }
}

test "a client that is not attached may restart the core" {
    var seeds: helpers.Sim.Seeds = .selected;
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = sim.io(0);
        var restart: FailingRestart = .{ .io = io };
        var options = testOptions(&.{});
        options.restart = restart.hook();
        var other: EventLog = .{ .io = io, .skip = helpers.isState };
        defer other.deinit();
        var harness: Harness = undefined;
        try harness.initOptions(io, &.{}, options);
        defer harness.deinit();

        try harness.sendFrom(other.deliveries(), .{ .restart = .{} });
        try other.waitFor(.response, 1);

        try testing.expect(other.events.items[0].response.outcome == .result);
        try restart.called.waitTimeout(io, ending_timeout);
        try testing.expect(restart.asked);
    }
}

test "unattached restart waits for the requester's outbox before restarting" {
    var seeds: helpers.Sim.Seeds = .selected;
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = sim.io(0);
        var restart: FailingRestart = .{ .io = io };
        var options = testOptions(&.{});
        options.restart = restart.hook();
        var held: EventLog = .{ .io = io, .skip = helpers.isState };
        defer held.deinit();
        var valve: Valve = .{ .io = io, .log = &held };
        var harness: Harness = undefined;
        try harness.initOptions(io, &.{}, options);
        defer harness.deinit();
        defer valve.open.set(io);
        try testing.expectEqual(.ok, try harness.roundTrip(.detach));

        try harness.sendFrom(valve.sink(), .{ .restart = .{} });
        try testing.expectEqual(.busy, try harness.roundTrip(.{ .restart = .{} }));
        try testing.expect(!restart.asked);

        valve.open.set(io);
        try held.waitFor(.response, 1);
        try restart.called.waitTimeout(io, ending_timeout);
        try testing.expect(restart.asked);
    }
}

test "unattached restart is cancelled when the requester disconnects before receiving its answer" {
    var seeds: helpers.Sim.Seeds = .selected;
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = sim.io(0);
        const Refuser = struct {
            const Self = @This();
            fn sink(self: *Self) DeliverySink {
                return .{ .ctx = self, .sendFn = send };
            }

            fn send(_: *anyopaque, _: protocol.Delivery) bool {
                return false;
            }
        };
        var restart: FailingRestart = .{ .io = io };
        var options = testOptions(&.{});
        options.restart = restart.hook();
        var refuser: Refuser = .{};
        var harness: Harness = undefined;
        try harness.initOptions(io, &.{}, options);
        defer harness.deinit();
        try testing.expectEqual(.ok, try harness.roundTrip(.detach));

        try harness.sendFrom(refuser.sink(), .{ .restart = .{} });
        try harness.unlink(refuser.sink());

        try restart.cancelled.waitTimeout(io, within);
        try testing.expect(!restart.asked);
    }
}

const ending_timeout: std.Io.Timeout = .{ .duration = .{ .raw = .fromSeconds(5), .clock = .awake } };

test "a core that ends alone ends once its only client disconnects, and its run is interrupted" {
    var seeds: helpers.Sim.Seeds = .selected;
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = sim.io(0);
        var options = testOptions(&.{});
        options.ends_alone = true;
        var harness: Harness = undefined;
        try harness.initOptions(io, &.{.{ .text = &.{"partial"}, .hold = true }}, options);
        defer harness.deinit();

        try harness.submit("go");
        try harness.log.waitFor(.text_delta, 1);
        try testing.expectEqual(.ok, try harness.roundTrip(.detach));
        try testing.expect(!harness.core.ending.isSet());
        try harness.unlink(harness.log.deliveries());
        try harness.core.ending.waitTimeout(io, ending_timeout);
        try testing.expect(harness.core.root.abort.isSet());
    }
}

test "a core that ends alone runs while a second client is connected and ends when it disconnects" {
    var seeds: helpers.Sim.Seeds = .selected;
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = sim.io(0);
        var options = testOptions(&.{});
        options.ends_alone = true;
        var second: EventLog = .{ .io = io, .skip = helpers.isState };
        defer second.deinit();
        var harness: Harness = undefined;
        try harness.initOptions(io, &.{}, options);
        defer harness.deinit();

        try harness.sendFrom(second.deliveries(), .{ .attach = .{} });
        try second.waitFor(.response, 1);
        try harness.unlink(harness.log.deliveries());
        try testing.expect(!harness.core.ending.isSet());
        try harness.unlink(second.deliveries());
        try harness.core.ending.waitTimeout(io, ending_timeout);
    }
}

test "a core started without a client runs after its last UI detaches until a stop" {
    var seeds: helpers.Sim.Seeds = .selected;
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = sim.io(0);
        var harness: Harness = undefined;
        try harness.init(io, &.{});
        defer harness.deinit();

        try testing.expectEqual(.ok, try harness.roundTrip(.detach));
        try harness.unlink(harness.log.deliveries());
        try testing.expectEqual(.ok, try harness.roundTrip(.{ .attach = .{} }));
        try testing.expect(!harness.core.ending.isSet());
        try testing.expectEqual(.ok, try harness.roundTrip(.stop));
        try harness.core.ending.waitTimeout(io, ending_timeout);
    }
}

test "a client that is not attached may stop the core" {
    var seeds: helpers.Sim.Seeds = .selected;
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = sim.io(0);
        var watcher: EventLog = .{ .io = io, .skip = helpers.isState };
        defer watcher.deinit();
        var harness: Harness = undefined;
        try harness.init(io, &.{});
        defer harness.deinit();

        try harness.sendFrom(watcher.deliveries(), .stop);
        try watcher.waitFor(.response, 1);
        try testing.expectEqual(protocol.Response.Result.stop, watcher.events.items[0].response.outcome.result);
        try testing.expectEqual(.refused, try harness.roundTrip(try harness.rootPrompt("late")));
    }
}

test "a prompt or an action for an agent that does not run fails" {
    var seeds: helpers.Sim.Seeds = .selected;
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = sim.io(0);
        var harness: Harness = undefined;
        try harness.init(io, &.{});
        defer harness.deinit();
        const nobody: Request.Method = .{ .send_prompt = .{
            .agent = try testing.allocator.dupe(u8, "nobody"),
            .text = try testing.allocator.dupe(u8, "go"),
        } };
        try testing.expectEqual(.unknown_agent, try harness.roundTrip(nobody));
        try testing.expectEqual(.unknown_agent, try harness.roundTrip(.{ .run_action = .{
            .agent = try testing.allocator.dupe(u8, "nobody"),
            .name = try testing.allocator.dupe(u8, actions.recall.name),
        } }));
    }
}

test "restart of a core that cannot restart fails" {
    var seeds: helpers.Sim.Seeds = .selected;
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = sim.io(0);
        var harness: Harness = undefined;
        try harness.init(io, &.{});
        defer harness.deinit();
        try testing.expectEqual(.restart_failed, try harness.roundTrip(.{ .restart = .{} }));
    }
}

/// The message of the last response.
fn lastFailure(harness: *Harness) []const u8 {
    var index = harness.log.events.items.len;
    while (index > 0) {
        index -= 1;
        switch (harness.log.events.items[index]) {
            .response => |response| return response.outcome.err.message,
            else => {},
        }
    }
    unreachable;
}

test "a second UI attaches while the first stays attached, and both get the session's messages" {
    var seeds: helpers.Sim.Seeds = .selected;
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = sim.io(0);
        var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena_state.deinit();
        var second: EventLog = .{ .io = io, .skip = helpers.isState };
        defer second.deinit();
        var harness: Harness = undefined;
        try harness.init(io, &.{.{ .text = &.{"pong"} }});
        defer harness.deinit();

        try testing.expectEqual(.ok, try harness.roundTripOn(&second, .{ .attach = .{} }));
        try harness.subscribeFrom(second.deliveries());
        try second.waitFor(.replay_end, 1);
        try harness.run("ping");
        try second.waitFor(.prompt_start, 1);
        try testing.expectEqualStrings("pong", try harness.log.text(arena_state.allocator()));
        try second.waitFor(.text_delta, 1);
        try testing.expectEqualStrings("pong", try second.text(arena_state.allocator()));

        try testing.expectEqual(.already_attached, try harness.roundTripOn(&second, .{ .attach = .{} }));
    }
}

test "detach is the last message on a sink while the run continues for the next UI" {
    var seeds: helpers.Sim.Seeds = .selected;
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = sim.io(0);
        var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        var next: EventLog = .{ .io = io, .skip = helpers.isState };
        defer next.deinit();
        var harness: Harness = undefined;
        try harness.init(io, &.{.{ .text = &.{"pong"}, .hold = true }});
        defer harness.deinit();

        try harness.submit("ping");
        try harness.log.waitFor(.text_delta, 1);
        try harness.send(.detach);
        try harness.log.waitFor(.response, 2);
        try harness.sendFrom(next.deliveries(), .{ .attach = .{} });
        try next.waitFor(.response, 1);
        try harness.subscribeFrom(next.deliveries());
        try next.waitFor(.replay_end, 1);
        harness.script.release();
        try next.waitForRunEnds(1);

        harness.log.collect();
        try testing.expectEqualSlices(
            Tag,
            &.{ .response, .agent_update, .prompt_start, .reply_start, .text_delta, .response },
            try harness.log.tags(arena),
        );
        try testing.expectEqual(
            protocol.Response{ .id = 2, .outcome = .{ .result = .detach } },
            harness.log.events.items[5].response,
        );
    }
}

test "a request from a client that is not attached is answered on its own sink" {
    var seeds: helpers.Sim.Seeds = .selected;
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = sim.io(0);
        var harness: Harness = undefined;
        try harness.init(io, &.{});
        defer harness.deinit();
        var other: EventLog = .{ .io = io, .skip = helpers.isState };
        defer other.deinit();

        try harness.sendFrom(other.deliveries(), try harness.interruptRoot());
        try other.waitFor(.response, 1);

        try testing.expectEqual(.interrupt, other.events.items[0].response.outcome.result);
        harness.log.collect();
        try testing.expectEqual(0, harness.log.count(.response));
    }
}

test "a client that is not attached cannot act on the state of a UI" {
    var seeds: helpers.Sim.Seeds = .selected;
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = sim.io(0);
        var harness: Harness = undefined;
        try harness.init(io, &.{});
        defer harness.deinit();
        var other: EventLog = .{ .io = io, .skip = helpers.isState };
        defer other.deinit();

        const methods = [_]Request.Method{
            try runAction("interrupt", ""),
            .{ .dialog_reply = .{ .id = 0, .answer = .cancel } },
        };
        for (methods, 1..) |method, answered| {
            try harness.sendFrom(other.deliveries(), method);
            try other.waitFor(.response, answered);
            try testing.expectEqual(.not_attached, other.events.items[answered - 1].response.outcome.err.code);
        }
    }
}

test "a detach from a client that is not attached is answered and leaves the attached UI" {
    var seeds: helpers.Sim.Seeds = .selected;
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = sim.io(0);
        var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena_state.deinit();
        var harness: Harness = undefined;
        try harness.init(io, &.{.{ .text = &.{"pong"} }});
        defer harness.deinit();
        var other: EventLog = .{ .io = io, .skip = helpers.isState };
        defer other.deinit();

        try harness.sendFrom(other.deliveries(), .detach);
        try other.waitFor(.response, 1);
        try harness.run("ping");

        try testing.expectEqual(
            protocol.Response{ .id = 1, .outcome = .{ .result = .detach } },
            other.events.items[0].response,
        );
        try testing.expectEqualStrings("pong", try harness.log.text(arena_state.allocator()));
    }
}

test "the first request holds the system prompt, the prompt and every tool" {
    var seeds: helpers.Sim.Seeds = .selected;
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = sim.io(0);
        var registry = try Registry.builtin(testing.allocator);
        defer registry.deinit(testing.allocator);
        var options = testOptions(&.{});
        options.registry = &registry;
        var harness: Harness = undefined;
        try harness.initOptions(io, &.{.{ .text = &.{"pong"} }}, options);
        defer harness.deinit();

        try harness.run("ping");

        const request = harness.request(0);
        try testing.expect(
            std.mem.startsWith(
                u8,
                request.system,
                "<section name=\"jig\">\nsystem\n\n# tools\n\nTools with a `background` argument",
            ),
        );
        try testing.expect(std.mem.find(u8, request.system, "\n## bash\n\n- Use bash") != null);
        try expectMessages(&.{.{ .user = .{ .text = "ping" } }}, request.messages);
        try testing.expectEqual(tools.builtin.len, request.tools.len);
        for (tools.builtin, request.tools) |tool, name| try testing.expectEqualStrings(tool.name, name);
    }
}

test "a tool call runs and its result goes back to the model" {
    var seeds: helpers.Sim.Seeds = .selected;
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = sim.io(0);
        var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        var dir = try tools.TestDir.init(io);
        defer dir.deinit();
        const path = try dir.path("out.txt");
        const args = try std.json.Stringify.valueAlloc(arena, .{ .path = path, .content = "hi" }, .{});

        var harness: Harness = undefined;
        var options = testOptions(&.{});
        options.registry = &dir.registry;
        try harness.initOptions(io, &.{
            .{ .calls = &.{toolCall("call-1", "write", args)}, .finish = .tool_calls },
            .{ .text = &.{"done"} },
        }, options);
        defer harness.deinit();

        try harness.run("go");

        try testing.expectEqualSlices(
            Tag,
            &.{
                .response,
                .agent_update,
                .prompt_start,
                .reply_start,
                .tool_call,
                .tool_start,
                .tool_result,
                .reply_start,
                .text_delta,
                .agent_update,
            },
            try harness.log.tags(arena),
        );
        try testing.expectEqualStrings("hi", try dir.read("out.txt"));

        const wrote = try arena.print("wrote 2 bytes to {s}", .{path});
        const result = harness.log.events.items[6].tool_result;
        try testing.expectEqualStrings("call-1", result.call_id);
        try testing.expect(!result.is_error);

        try expectMessages(&.{
            .{ .user = .{ .text = "go" } },
            .{ .assistant = .{ .text = "", .tool_calls = &.{toolCall("call-1", "write", args)} } },
            .{ .tool_result = .{ .call_id = "call-1", .text = wrote } },
        }, harness.request(1).messages);
    }
}

fn echoTool(tool: *const tools.Tool, _: tools.Context, arena: std.mem.Allocator, args_json: []const u8) tools.Result {
    return tools.plainResult(arena, arena.print("{s} got {s}", .{ tool.name, args_json }) catch "", false);
}

test "registered tool runs and sends its result to UI and model" {
    const io = testing.io;
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var builder: Registry.Builder = try .init(arena);
    try builder.register(
        .{
            .name = "echo",
            .description = "Echoes.",
            .parameters_json = "{\"type\":\"object\"}",
            .execute = echoTool,
            .actions = &.{.{ .name = "stop", .label = "Stop" }},
        },
    );
    const registry = builder.registry();

    var options = testOptions(&.{});
    options.registry = &registry;
    var harness: Harness = undefined;
    try harness.initOptions(io, &.{
        .{ .calls = &.{toolCall("call-1", "echo", "{\"a\":1}")}, .finish = .tool_calls },
        .{ .text = &.{"done"} },
    }, options);
    defer harness.deinit();

    try harness.run("go");

    const listed = harness.request(0).tools;
    try testing.expectEqual(tools.builtin.len + 1, listed.len);
    try testing.expectEqualStrings("echo", listed[tools.builtin.len]);
    try testing.expectEqualSlices(
        Tag,
        &.{
            .response,
            .agent_update,
            .prompt_start,
            .reply_start,
            .tool_call,
            .tool_start,
            .tool_result,
            .reply_start,
            .text_delta,
            .agent_update,
        },
        try harness.log.tags(arena),
    );
    // The call starts after the reply, with the time it started and its actions.
    const started = harness.log.events.items[5].tool_start;
    try testing.expectEqualStrings("call-1", started.call_id);
    try testing.expect(started.started_ms > 1_700_000_000_000);
    try testing.expectEqualStrings("tool.stop", started.actions[0].name);
    try testing.expectEqualStrings("tool.background", started.actions[1].name);
    try testing.expectEqualStrings("echo.stop", started.actions[2].name);
    try testing.expectEqualStrings("Stop", started.actions[2].label);
    try testing.expect(!harness.log.events.items[6].tool_result.is_error);
    try expectMessages(&.{
        .{ .user = .{ .text = "go" } },
        .{ .assistant = .{ .text = "", .tool_calls = &.{toolCall("call-1", "echo", "{\"a\":1}")} } },
        .{ .tool_result = .{ .call_id = "call-1", .text = "echo got {\"a\":1}" } },
    }, harness.request(1).messages);
}

test "a namespaced tool reaches UIs with a slash and the model with its own name" {
    var seeds: helpers.Sim.Seeds = .selected;
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = sim.io(0);
        var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const Quiet = struct {
            const Self = @This();
            gate: *std.Io.Event,
            fn run(tool: *const tools.Tool, ctx: tools.Context, out: std.mem.Allocator, _: []const u8) tools.Result {
                const self: *Self = @ptrCast(@alignCast(tool.ctx.?));
                if (ctx.background) self.gate.waitUncancelable(ctx.io);
                return tools.plainResult(out, "ok", false);
            }
        };
        var bg_gate: std.Io.Event = .unset;
        defer bg_gate.set(io);
        var quiet: Quiet = .{ .gate = &bg_gate };
        var builder: Registry.Builder = try .init(arena);
        try builder.register(
            .{
                .name = "ns__echo",
                .description = "Echoes.",
                .parameters_json = "{\"type\":\"object\"}",
                .ctx = &quiet,
                .execute = Quiet.run,
                .actions = &.{.{ .name = "stop", .label = "Stop" }},
            },
        );
        const registry = builder.registry();

        var tmp = try helpers.TempDir.init(io);
        defer tmp.cleanup();
        const journal = try testing.allocator.create(Journal);
        try journal.create(io, tmp.dir, session_id, "/work");

        var jobs: Jobs = .init(testing.allocator, io);
        defer jobs.deinit();
        var options = testOptions(&.{});
        options.registry = &registry;
        options.jobs = &jobs;
        options.journal = journal;
        var harness: Harness = undefined;
        try harness.initOptions(io, &.{
            .{ .calls = &.{toolCall("call-1", "ns__echo", "{}")}, .finish = .tool_calls },
            .{ .calls = &.{toolCall("call-2", "ns__echo", "{\"background\":true}")}, .finish = .tool_calls },
            .{ .text = &.{"started"} },
            .{ .text = &.{"done"} },
        }, options);
        defer harness.deinit();

        try harness.submit("go");
        try harness.log.waitFor(.text_delta, 1);
        bg_gate.set(io);
        try harness.log.waitFor(.job_end, 1);
        try harness.log.waitFor(.text_delta, 2);

        var shown_calls: usize = 0;
        var shown_jobs: usize = 0;
        var shown_events: usize = 0;
        for (harness.log.events.items) |message| {
            if (message != .tool_result and message != .event) {
                var out: std.Io.Writer.Allocating = .init(arena);
                try wire.writeMessage(&out.writer, message);
                try testing.expect(std.mem.find(u8, out.written(), "ns__") == null);
            }
            switch (message) {
                .tool_call => |call| {
                    try testing.expectEqualStrings("ns/echo", call.name);
                    shown_calls += 1;
                },
                .tool_start => |started| {
                    try testing.expectEqualStrings("tool.stop", started.actions[0].name);
                    try testing.expectEqualStrings("tool.background", started.actions[1].name);
                    try testing.expectEqualStrings("ns/echo.stop", started.actions[2].name);
                },
                .job_start => |job| {
                    try testing.expectEqualStrings("ns/echo", job.tool);
                    shown_jobs += 1;
                },
                .event => |event| {
                    try testing.expectEqualStrings("ns/echo", event.source);
                    shown_events += 1;
                },
                else => {},
            }
        }
        try testing.expectEqual(2, shown_calls);
        try testing.expectEqual(1, shown_jobs);
        try testing.expectEqual(1, shown_events);

        try testing.expectEqualStrings("ns__echo", harness.request(0).tools[tools.builtin.len]);
        try expectMessages(&.{
            .{ .user = .{ .text = "go" } },
            .{ .assistant = .{ .text = "", .tool_calls = &.{toolCall("call-1", "ns__echo", "{}")} } },
            .{ .tool_result = .{ .call_id = "call-1", .text = "ok" } },
        }, harness.request(1).messages);

        harness.core.stop();
        const text = try tmp.dir.readFileAlloc(io, session_id ++ ".jsonl", testing.allocator, .limited(1 << 20));
        defer testing.allocator.free(text);
        try testing.expect(std.mem.find(u8, text, "ns/echo") == null);
        try testing.expectEqual(2, std.mem.count(u8, text, "\"name\":\"ns__echo\""));
    }
}

/// Waits for an action, or for the abort so that a lost action fails the test
/// instead of holding up its shutdown.
fn waitForAction(tool: *const tools.Tool, ctx: tools.Context, arena: std.mem.Allocator, _: []const u8) tools.Result {
    const Done = union(enum) {
        action: (error{Closed} || std.Io.Cancelable)!u8,
        stop: bool,
    };
    var buffer: [2]Done = undefined;
    var select: std.Io.Select(Done) = .init(ctx.io, &buffer);
    defer select.cancelDiscard();
    select.concurrent(.action, tools.Actions.getOne, .{ ctx.actions.?, ctx.io }) catch
        return tools.fail(arena, "no action", .{});
    select.concurrent(.stop, Latch.wait, .{ ctx.abort, ctx.io, .none }) catch
        return tools.fail(arena, "no action", .{});
    const done = select.await() catch return tools.fail(arena, "no action", .{});
    const index = switch (done) {
        .action => |got| got catch return tools.fail(arena, "no action", .{}),
        .stop => return tools.fail(arena, "aborted", .{}),
    };
    return tools.plainResult(arena, arena.print("got {s}", .{tool.actions[index].name}) catch "", false);
}

/// Waits until the actions of the core that can run now are `names`.
fn expectActions(harness: *Harness, names: []const []const u8) !void {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    for (0..2000) |_| {
        _ = arena_state.reset(.retain_capacity);
        const list = try harness.core.actionList(arena_state.allocator(), "");
        if (list.len == names.len) {
            for (list, names) |hint, name| {
                if (!std.mem.eql(u8, hint.name, name)) break;
            } else return;
        }
        try std.Io.sleep(harness.io, .fromMilliseconds(1), .awake);
    }
    return error.Timeout;
}

/// The id of the newest binding to `name`.
/// A request to run the action `name` with the arguments `args_json`.
fn changeDir(agent: []const u8, path: []const u8) !Request.Method {
    return .{ .change_dir = .{
        .agent = try testing.allocator.dupe(u8, agent),
        .path = try testing.allocator.dupe(u8, path),
    } };
}

fn runAction(name: []const u8, args_json: []const u8) !Request.Method {
    return .{ .run_action = .{
        .agent = try testing.allocator.dupe(u8, "s"),
        .name = try testing.allocator.dupe(u8, name),
        .args = .{ .text = try testing.allocator.dupe(u8, args_json) },
    } };
}

fn callAction(name: []const u8, call_id: []const u8) !Request.Method {
    return .{ .run_action = .{
        .agent = try testing.allocator.dupe(u8, "s"),
        .name = try testing.allocator.dupe(u8, name),
        .call_id = try testing.allocator.dupe(u8, call_id),
    } };
}

test "a running call lists its actions, which run only with its call id" {
    var seeds: helpers.Sim.Seeds = .selected;
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = sim.io(0);
        var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        var builder: Registry.Builder = try .init(arena);
        try builder.register(.{
            .name = "waiter",
            .description = "Waits.",
            .parameters_json = "{\"type\":\"object\"}",
            .execute = waitForAction,
            .actions = &.{
                .{ .name = "stop", .label = "stop" },
                .{ .name = "background", .label = "run in background" },
            },
        });
        const registry = builder.registry();
        var options = testOptions(&.{});
        options.registry = &registry;
        var harness: Harness = undefined;
        try harness.initOptions(io, &.{
            .{ .calls = &.{toolCall("call-1", "waiter", "{}")}, .finish = .tool_calls },
            .{ .calls = &.{toolCall("call-2", "waiter", "{}")}, .finish = .tool_calls },
            .{ .text = &.{"done"} },
        }, options);
        defer harness.deinit();

        try expectActions(&harness, &.{"compact"});
        try testing.expectEqual(.unknown_action, try harness.roundTrip(try callAction("waiter.stop", "call-1")));
        try testing.expect(!harness.core.triggerCall("", "call-1", "waiter.stop"));
        try testing.expectEqual(0, (try harness.core.callList(arena, "")).len);

        try harness.submit("go");
        try harness.log.waitFor(.tool_start, 1);
        try expectActions(&harness, &.{ "interrupt", "stop" });
        const calls = try harness.core.callList(arena, "");
        try testing.expectEqual(1, calls.len);
        try testing.expectEqualStrings("call-1", calls[0].id);
        try testing.expectEqualStrings("waiter", calls[0].name);
        const offered = calls[0].actions;
        try testing.expectEqual(4, offered.len);
        try testing.expectEqualStrings("tool.stop", offered[0].name);
        try testing.expectEqualStrings("tool.background", offered[1].name);
        try testing.expectEqualStrings("waiter.stop", offered[2].name);
        try testing.expectEqualStrings("run in background", offered[3].label);

        try testing.expectEqual(.unknown_action, try harness.roundTrip(try runAction("tui.quit", "")));
        try testing.expectEqual(.unknown_action, try harness.roundTrip(try runAction("waiter.stop", "")));
        try testing.expectEqual(
            .unknown_action,
            try harness.roundTrip(try runAction("waiter.stop", "{\"call_id\":\"call-1\"}")),
        );
        try testing.expect(!harness.core.triggerCall("", "call-1", "waiter.fly"));
        try testing.expect(!harness.core.triggerCall("", "call-9", "waiter.background"));
        try testing.expect(!harness.core.trigger("", "waiter.background"));

        try testing.expect(harness.core.triggerCall("", "call-1", "waiter.background"));
        try harness.log.waitFor(.tool_start, 2);
        try testing.expectEqual(.ok, try harness.roundTrip(try callAction("waiter.stop", "call-2")));
        try harness.log.waitForRunEnds(1);
        try testing.expectEqualStrings("got background", harness.request(1).messages[2].tool_result.text);
        try testing.expectEqualStrings("got stop", harness.request(2).messages[4].tool_result.text);
        try expectActions(&harness, &.{"compact"});
    }
}

test "a child agent lists and triggers the actions of its running call" {
    var seeds: helpers.Sim.Seeds = .selected;
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = sim.io(0);
        var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        var kinds: tools.agent.Agents = .{};
        var builder: Registry.Builder = try .init(arena);
        try builder.register(.{
            .name = "waiter",
            .description = "Waits.",
            .parameters_json = "{\"type\":\"object\"}",
            .execute = waitForAction,
            .actions = &.{.{ .name = "stop", .label = "stop" }},
        });
        try builder.register(kinds.tool());
        var default = agents.default;
        default.prompt = "sub system";
        kinds.definitions = try arena.dupe(agents.Definition, &.{default});
        const registry = builder.registry();
        var options = testOptions(&.{});
        options.registry = &registry;
        var harness: Harness = undefined;
        try harness.initOptions(io, &.{
            .{
                .calls = &.{toolCall("a", "agent__spawn", "{\"title\":\"worker\",\"prompt\":\"wait\"}")},
                .finish = .tool_calls,
                .prompt = "go",
            },
            .{ .text = &.{"waiting"}, .prompt = "go" },
            .{ .text = &.{"thanks"}, .prompt = "go" },
            .{ .calls = &.{toolCall("w", "waiter", "{}")}, .finish = .tool_calls, .prompt = "wait" },
            .{ .text = &.{"stopped"}, .prompt = "wait" },
        }, options);
        defer harness.deinit();
        kinds.spawner = harness.core.spawner();

        try harness.submit("go");
        const call_id = for (0..5_000) |_| {
            const list = try harness.core.callList(arena, "s/1");
            if (list.len > 0) break list[0].id;
            try std.Io.sleep(io, .fromMilliseconds(1), .awake);
        } else return error.Timeout;
        try testing.expectEqual(0, (try harness.core.callList(arena, "")).len);
        try testing.expect(!harness.core.triggerCall("", call_id, "waiter.stop"));
        try testing.expect(harness.core.triggerCall("s/1", call_id, "waiter.stop"));
        try harness.script.waitForCount(5);
        try testing.expectEqualStrings("got stop", harness.script.answered(4).?.messages[2].tool_result.text);
    }
}

const small_window: models.Entry = .{
    .name = "model",
    .id = "provider/model",
    .provider = "fake",
    .max_output = 0,
    .context_window = 1000,
};

fn compactingOptions() Core.Options {
    var options = testOptions(&.{});
    options.models = (&small_window)[0..1];
    options.compaction = .{ .reserve = 200, .keep_recent = 1 };
    return options;
}

fn hasNotice(harness: *Harness, prefix: []const u8) bool {
    for (harness.log.events.items) |event| {
        if (event == .notice and std.mem.startsWith(u8, event.notice.text(), prefix)) return true;
    }
    return false;
}

fn hasCompaction(harness: *Harness) bool {
    for (harness.log.events.items) |event| {
        if (event == .compaction and event.compaction.elapsed_ms != null) return true;
    }
    return false;
}

test "auto-compaction summarizes history above the token limit before the next request" {
    var seeds: helpers.Sim.Seeds = .selected;
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = sim.io(0);
        var harness: Harness = undefined;
        try harness.initOptions(io, &.{
            .{ .text = &.{"answer"}, .usage = .{ .input = 900 } },
            .{ .text = &.{"the summary"}, .usage = .{ .input = 300 } },
            .{ .text = &.{"done"} },
        }, compactingOptions());
        defer harness.deinit();

        try harness.run("first");
        try harness.run("second");

        const asked = harness.request(1);
        try testing.expect(std.mem.startsWith(u8, asked.system, "<section name=\"jig\">\nsystem\n"));
        try expectMessages(
            &.{
                .{ .user = .{ .text = "first" } },
                .{ .assistant = .{ .text = "answer", .tool_calls = &.{} } },
                .{ .user = asked.messages[2].user },
            },
            asked.messages,
        );
        try testing.expect(std.mem.startsWith(u8, asked.messages[2].user.text, compaction.default_prompt));
        try expectMessages(&.{
            .{ .summary = "the summary" },
            .{ .user = .{ .text = "second" } },
        }, harness.request(2).messages);
        try testing.expect(hasCompaction(&harness));
        var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena_state.deinit();
        const shown = try harness.log.text(arena_state.allocator());
        try testing.expect(std.mem.find(u8, shown, "the summary") == null);
    }
}

test "compact action summarizes with its instructions for subsequent prompts" {
    var seeds: helpers.Sim.Seeds = .selected;
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = sim.io(0);
        var harness: Harness = undefined;
        try harness.initOptions(io, &.{
            .{ .text = &.{"answer"} },
            .{ .text = &.{"short"} },
            .{ .text = &.{"done"} },
        }, compactingOptions());
        defer harness.deinit();

        try harness.run("first");
        try expectActions(&harness, &.{"compact"});
        const ends = harness.log.runEnds();
        try testing.expectEqual(
            .ok,
            try harness.roundTrip(try runAction("compact", "{\"instructions\":\"keep the names\"}")),
        );
        try harness.log.waitForRunEnds(ends + 1);
        const asked = harness.request(1).messages;
        try testing.expectEqual(2, asked.len);
        try testing.expect(std.mem.endsWith(u8, asked[1].user.text, "\n\nAlso: keep the names"));

        try harness.run("next");
        try expectMessages(
            &.{
                .{ .summary = "short" },
                .{ .assistant = .{ .text = "answer", .tool_calls = &.{} } },
                .{ .user = .{ .text = "next" } },
            },
            harness.request(2).messages,
        );
    }
}

test "history entries keep journal record ids across compaction and resume" {
    var seeds: helpers.Sim.Seeds = .selected;
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = sim.io(0);
        var tmp = try helpers.TempDir.init(io);
        defer tmp.cleanup();
        const journal = try testing.allocator.create(Journal);
        try journal.create(io, tmp.dir, session_id, "/work");

        var options = compactingOptions();
        options.journal = journal;
        var harness: Harness = undefined;
        try harness.initOptions(io, &.{
            .{ .text = &.{"answer"}, .usage = .{ .input = 10, .output = 2 } },
            .{ .text = &.{"short"}, .usage = .{ .input = 5, .output = 1 } },
            .{ .text = &.{"done"} },
        }, options);

        try harness.run("first");
        const root = &harness.core.root;
        const first_user_id = root.history.items(.id)[0];
        const first_assistant_id = root.history.items(.id)[1];
        try testing.expect(first_assistant_id > first_user_id);

        const ends = harness.log.runEnds();
        try testing.expectEqual(.ok, try harness.roundTrip(try runAction("compact", "{}")));
        try harness.log.waitForRunEnds(ends + 1);
        try harness.run("next");

        const compacted_ids = try testing.allocator.dupe(u32, root.history.items(.id));
        defer testing.allocator.free(compacted_ids);
        try testing.expectEqual(4, compacted_ids.len);
        try testing.expectEqual(first_assistant_id, compacted_ids[1]);
        try testing.expect(compacted_ids[0] > first_assistant_id);
        try testing.expect(compacted_ids[2] > compacted_ids[0]);
        try testing.expect(compacted_ids[3] > compacted_ids[2]);

        {
            var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
            defer arena_state.deinit();
            const arena = arena_state.allocator();

            const full = try root.snapshotHistory(arena, null, false);
            try testing.expectEqual(5, full.len);
            try testing.expectEqual(first_user_id, full[0].id);
            try testing.expectEqualStrings("first", full[0].body.user.text);
            try testing.expectEqual(first_assistant_id, full[1].id);
            try testing.expectEqual(compacted_ids[0], full[2].id);
            try testing.expectEqualStrings("short", full[2].body.summary);
            try testing.expectEqual(compacted_ids[2], full[3].id);
            try testing.expectEqual(compacted_ids[3], full[4].id);

            const view = try root.snapshotHistory(arena, null, true);
            try testing.expectEqual(4, view.len);
            try testing.expectEqual(compacted_ids[0], view[0].id);
            try testing.expectEqual(first_assistant_id, view[1].id);

            const at_first = try root.snapshotHistory(arena, first_user_id, false);
            try testing.expectEqual(1, at_first.len);
            try testing.expectEqual(first_user_id, at_first[0].id);
        }

        harness.deinit();

        const reopened = try testing.allocator.create(Journal);
        const loaded = try reopened.open(testing.allocator, io, tmp.dir, session_id, null);
        try testing.expectEqualSlices(u32, compacted_ids, loaded.history.items(.id));

        testing.allocator.free(loaded.id);
        if (loaded.selection) |sel| testing.allocator.free(sel.model);
        if (loaded.cwd) |cwd| testing.allocator.free(cwd);
        if (loaded.last_request) |last| testing.allocator.free(last.model);
        var used = loaded.used;
        defer meter.freeUsed(testing.allocator, &used);

        var resumed_options = compactingOptions();
        resumed_options.journal = reopened;
        resumed_options.history = loaded.history;
        var resumed: Harness = undefined;
        try resumed.initOptions(io, &.{.{ .text = &.{"after"} }}, resumed_options);
        defer resumed.deinit();

        try resumed.run("again");
        const resumed_root = &resumed.core.root;
        try testing.expectEqualSlices(u32, compacted_ids, resumed_root.history.items(.id)[0..compacted_ids.len]);
        try testing.expect(resumed_root.history.items(.id)[compacted_ids.len] > compacted_ids[compacted_ids.len - 1]);

        var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena_state.deinit();
        const full = try resumed_root.snapshotHistory(arena_state.allocator(), null, false);
        try testing.expectEqual(7, full.len);
        try testing.expectEqual(first_user_id, full[0].id);
        try testing.expectEqualStrings("first", full[0].body.user.text);
        try testing.expectEqualStrings("after", full[6].body.assistant.text);
    }
}

test "an interrupted compact action keeps the history" {
    var seeds: helpers.Sim.Seeds = .selected;
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = sim.io(0);
        var harness: Harness = undefined;
        try harness.initOptions(io, &.{
            .{ .text = &.{"answer"} },
            .{ .text = &.{"half"}, .usage = .{ .input = 10, .output = 4 }, .wait_for_abort = true },
            .{ .text = &.{"done"} },
        }, compactingOptions());
        defer harness.deinit();

        try harness.run("first");
        try expectActions(&harness, &.{"compact"});
        try testing.expect(harness.core.trigger("", "compact"));
        try harness.script.waitForCount(2);
        try harness.interrupt();
        try harness.log.waitForRunEnds(2);
        try testing.expect(hasNotice(&harness, "interrupted"));
        try testing.expect(!hasNotice(&harness, "compact"));
        const used = harness.core.usageReport(harness.core.id).?;
        defer (protocol.Message{ .usage = used }).deinit(testing.allocator);
        try testing.expectEqual(@as(u64, 10), used.request.input);
        try testing.expectEqual(@as(u64, 4), used.request.output);

        try harness.run("next");
        try expectMessages(&.{
            .{ .user = .{ .text = "first" } },
            .{ .assistant = .{ .text = "answer", .tool_calls = &.{} } },
            .{ .user = .{ .text = "next" } },
        }, harness.request(2).messages);
    }
}

test "a request that the provider refused for its size compacts once and goes again" {
    var seeds: helpers.Sim.Seeds = .selected;
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = sim.io(0);
        var harness: Harness = undefined;
        try harness.initOptions(io, &.{
            .{ .text = &.{"answer"} },
            .{ .fail = error.ContextOverflow, .detail = "HTTP 400: prompt is too long" },
            .{ .text = &.{"the summary"} },
            .{ .text = &.{"done"} },
        }, compactingOptions());
        defer harness.deinit();

        try harness.run("first");
        try harness.run("second");
        try testing.expect(!hasNotice(&harness, "HTTP 400: prompt is too long"));
        try testing.expect(hasCompaction(&harness));
        try expectMessages(&.{
            .{ .summary = "the summary" },
            .{ .user = .{ .text = "second" } },
        }, harness.request(3).messages);
    }
}

test "tool-call compaction summary fails once without altering history" {
    var seeds: helpers.Sim.Seeds = .selected;
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = sim.io(0);
        var harness: Harness = undefined;
        try harness.initOptions(io, &.{
            .{ .text = &.{"answer"}, .usage = .{ .input = 900 } },
            .{ .calls = &.{toolCall("call-1", "read", "{}")}, .finish = .tool_calls },
            .{ .calls = &.{toolCall("call-2", "nope", "{}")}, .finish = .tool_calls, .usage = .{ .input = 900 } },
            .{ .text = &.{"done"} },
        }, compactingOptions());
        defer harness.deinit();

        try harness.run("first");
        try harness.run("second");
        try testing.expect(
            hasNotice(&harness, "compaction failed: the model called a tool instead of writing a summary"),
        );
        try testing.expectEqual(4, harness.script.requests.items.len);
        try testing.expectEqualStrings("first", harness.request(2).messages[0].user.text);
    }
}

test "interrupt and stop run only during a run while compact runs only while idle" {
    var seeds: helpers.Sim.Seeds = .selected;
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = sim.io(0);
        var harness: Harness = undefined;
        try harness.init(io, &.{
            .{ .text = &.{"partial"}, .wait_for_abort = true },
            .{ .text = &.{"again"}, .wait_for_abort = true },
        });
        defer harness.deinit();

        try expectActions(&harness, &.{"compact"});
        try testing.expect(!harness.core.trigger("", "stop"));
        try harness.submit("go");
        try expectActions(&harness, &.{ "interrupt", "stop" });
        try testing.expect(!harness.core.trigger("", "compact"));
        try testing.expect(harness.core.trigger("", "interrupt"));
        try harness.log.waitForRunEnds(1);
        try expectActions(&harness, &.{"compact"});
        try testing.expect(!harness.core.trigger("", "interrupt"));

        try harness.submit("go");
        try expectActions(&harness, &.{ "interrupt", "stop" });
        try testing.expect(harness.core.trigger("", "stop"));
        try harness.log.waitForRunEnds(2);
        try expectActions(&harness, &.{"compact"});
    }
}

/// Collects copies of the results of UI actions.
const UiResults = struct {
    io: std.Io,
    mutex: std.Io.Mutex = .init,
    results: std.ArrayList(Core.UiResult) = .empty,

    fn handler(self: *UiResults) Core.UiResultHandler {
        return .{ .ctx = self, .deliver = deliver };
    }

    fn deliver(ctx: *anyopaque, result: Core.UiResult, ended: dialogs.Ended) error{OutOfMemory}!void {
        const self: *UiResults = @ptrCast(@alignCast(ctx));
        defer ended.call();
        const copy = try result.dupe(testing.allocator);
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        self.results.append(testing.allocator, copy) catch {
            copy.deinit(testing.allocator);
            return error.OutOfMemory;
        };
    }

    fn deinit(self: *UiResults) void {
        for (self.results.items) |result| result.deinit(testing.allocator);
        self.results.deinit(testing.allocator);
        self.* = undefined;
    }

    fn count(self: *UiResults) usize {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        return self.results.items.len;
    }

    /// Waits until `wanted` results arrive and returns the last of them.
    fn waitFor(self: *UiResults, wanted: usize) !Core.UiResult {
        const deadline = std.Io.Clock.awake.now(self.io).addDuration(.fromSeconds(5));
        while (std.Io.Clock.awake.now(self.io).compare(.lt, deadline)) {
            {
                self.mutex.lockUncancelable(self.io);
                defer self.mutex.unlock(self.io);
                if (self.results.items.len >= wanted) return self.results.items[wanted - 1];
            }
            try std.Io.sleep(self.io, .fromMilliseconds(1), .awake);
        }
        return error.Timeout;
    }
};

/// Attaches the client of `log` as the UI `name` that declares `action`.
fn attachWithAction(harness: *Harness, log: *EventLog, name: []const u8, action: []const u8) !void {
    try testing.expectEqual(.ok, try harness.roundTripOn(log, .{ .attach = .{
        .name = try testing.allocator.dupe(u8, name),
        .actions = try actions.dupeUiActions(testing.allocator, &.{.{ .name = action }}),
    } }));
}

/// The serial of the `nth` attached UI named `name`.
fn uiSerial(harness: *Harness, name: []const u8, nth: usize) u32 {
    const io = harness.core.io;
    harness.core.status_lock.lockUncancelable(io);
    defer harness.core.status_lock.unlock(io);
    var seen: usize = 0;
    for (harness.core.attached_uis) |ui| {
        if (!std.mem.eql(u8, ui.name, name)) continue;
        if (seen == nth) return ui.serial;
        seen += 1;
    }
    unreachable;
}

fn lastRunAction(log: *EventLog) @FieldType(protocol.Message, "run_action") {
    return lastOf(log, .run_action).?;
}

/// The payload of the last message of kind `tag` in `log`.
fn lastOf(
    log: *EventLog,
    comptime tag: std.meta.Tag(protocol.Message),
) ?@FieldType(protocol.Message, @tagName(tag)) {
    var index = log.events.items.len;
    while (index > 0) {
        index -= 1;
        switch (log.events.items[index]) {
            tag => |payload| return payload,
            else => {},
        }
    }
    return null;
}

const DialogReplies = struct {
    io: std.Io,
    mutex: std.Io.Mutex = .init,
    replies: std.ArrayList(dialogs.Reply) = .empty,

    fn handler(self: *DialogReplies) Core.DialogHandler {
        return .{ .ctx = self, .deliver = deliver };
    }

    fn deliver(ctx: *anyopaque, reply: dialogs.Reply, ended: dialogs.Ended) error{OutOfMemory}!void {
        const self: *DialogReplies = @ptrCast(@alignCast(ctx));
        defer ended.call();
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        // ziglint-ignore: Z026
        self.replies.append(testing.allocator, reply.dupe(testing.allocator) catch return) catch {};
    }

    fn deinit(self: *DialogReplies) void {
        for (self.replies.items) |reply| reply.deinit(testing.allocator);
        self.replies.deinit(testing.allocator);
        self.* = undefined;
    }

    /// Waits until `count` replies arrive and returns the last one.
    fn waitFor(self: *DialogReplies, count: usize) !dialogs.Reply {
        const deadline = std.Io.Clock.awake.now(self.io).addDuration(.fromSeconds(5));
        while (std.Io.Clock.awake.now(self.io).compare(.lt, deadline)) {
            {
                self.mutex.lockUncancelable(self.io);
                defer self.mutex.unlock(self.io);
                if (self.replies.items.len >= count) return self.replies.items[count - 1];
            }
            try std.Io.sleep(self.io, .fromMilliseconds(1), .awake);
        }
        return error.Timeout;
    }
};

const picked_dialog: dialogs.Dialog = .{ .id = 0, .questions = &.{.{
    .options = &.{ .{ .label = "a" }, .{ .label = "b" } },
}} };

/// The answer that chooses option `index` of a dialog's one question.
fn pick(comptime index: u32) dialogs.Answer {
    return .{ .chosen = &.{&.{.{ .index = index }}} };
}

const yes = pick(0);
const no = pick(1);

/// A `dialog_reply` request that owns a copy of `reply`.
fn replying(reply: dialogs.Reply) !Request.Method {
    return .{ .dialog_reply = try reply.dupe(testing.allocator) };
}

test "a dialog reply reaches its handler once and closes the dialog in every UI" {
    var seeds: helpers.Sim.Seeds = .selected;
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = sim.io(0);
        var received: DialogReplies = .{ .io = io };
        defer received.deinit();
        var harness: Harness = undefined;
        try harness.init(io, &.{});
        defer harness.deinit();

        const id = try harness.core.openDialog(picked_dialog, received.handler());
        try harness.log.waitFor(.dialog_open, 1);
        const shown = harness.log.events.items[harness.log.events.items.len - 1].dialog_open;
        try testing.expectEqual(id, shown.id);
        try testing.expectEqualStrings("b", shown.questions[0].options[1].label);

        try testing.expectEqual(.ok, try harness.roundTrip(try replying(.{ .id = id, .answer = pick(1) })));
        const submitted = try received.waitFor(1);
        try testing.expectEqualDeep(pick(1), submitted.answer);
        try harness.log.waitFor(.dialog_close, 1);
        try testing.expectEqual(id, lastDialogClose(&harness.log));
        try testing.expectEqual(
            .unknown_action,
            try harness.roundTrip(try replying(.{ .id = id, .answer = .cancel })),
        );

        const second = try harness.core.openDialog(picked_dialog, received.handler());
        try testing.expect(second != id);
        try harness.log.waitFor(.dialog_open, 2);
        harness.core.closeDialog(second);
        try harness.log.waitFor(.dialog_close, 2);
        try testing.expectEqual(second, lastDialogClose(&harness.log));
        try testing.expectEqual(
            .unknown_action,
            try harness.roundTrip(try replying(.{ .id = second, .answer = .cancel })),
        );
        try testing.expectEqual(@as(usize, 1), received.replies.items.len);
    }
}

/// The id of the last `dialog_close` in `log`.
fn lastDialogClose(log: *const EventLog) ?u32 {
    var index = log.events.items.len;
    while (index > 0) {
        index -= 1;
        if (log.events.items[index] == .dialog_close) return log.events.items[index].dialog_close;
    }
    return null;
}

test "the session waits while a dialog is open, and its status holds the oldest dialog's activity" {
    var seeds: helpers.Sim.Seeds = .selected;
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = sim.io(0);
        var received: DialogReplies = .{ .io = io };
        defer received.deinit();
        var harness: Harness = undefined;
        try harness.init(io, &.{});
        defer harness.deinit();
        harness.log.skip = null;

        var other = picked_dialog;
        other.agent = "s/7";
        const first = try harness.core.openDialog(other, received.handler());
        try harness.log.waitFor(.dialog_open, 1);
        const shown = for (harness.log.events.items) |event| switch (event) {
            .dialog_open => |dialog| break dialog,
            else => {},
        } else unreachable;
        try testing.expectEqualStrings("s/7", shown.agent);
        try testing.expectEqualStrings("Waiting for input", shown.activity);
        var reviewing = picked_dialog;
        reviewing.activity = "Waiting for review";
        const second = try harness.core.openDialog(reviewing, received.handler());
        try harness.log.waitFor(.dialog_open, 2);
        var probe: EventLog = .{ .io = io };
        defer probe.deinit();
        try harness.sendFrom(probe.deliveries(), .{ .status = .{} });
        try probe.waitFor(.response, 1);
        const status = probe.events.items[0].response.outcome.result.status.session;
        try testing.expectEqual(.waiting, status.state);
        try testing.expectEqualStrings("Waiting for input", status.activity);

        try testing.expectEqual(.ok, try harness.roundTrip(try replying(.{ .id = second, .answer = pick(0) })));
        try harness.log.waitFor(.dialog_close, 1);

        try testing.expectEqual(.ok, try harness.roundTrip(try replying(.{ .id = first, .answer = pick(0) })));
        try harness.log.waitFor(.dialog_close, 2);
        try harness.sendFrom(probe.deliveries(), .{ .status = .{} });
        try probe.waitFor(.response, 2);
        try testing.expectEqual(.idle, probe.events.items[1].response.outcome.result.status.session.state);
    }
}

test "a root and its child agent read the place of the root's directory" {
    var seeds: helpers.Sim.Seeds = .selected;
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = sim.io(0);
        var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();

        var tmp = try helpers.TempDir.init(io);
        defer tmp.cleanup();
        var buf: [std.fs.max_path_bytes]u8 = undefined;
        const base = buf[0..try tmp.dir.realPath(io, &buf)];
        try tmp.dir.createDirPath(io, "work");
        try tmp.dir.createDirPath(io, "other");
        const root_path = try std.Io.Dir.path.join(arena, &.{ base, "sessions" });
        const work = try std.Io.Dir.path.join(arena, &.{ base, "work" });
        const other = try std.Io.Dir.path.join(arena, &.{ base, "other" });
        const work_dir = try session_dirs.openDir(io, root_path, work);
        defer work_dir.close(io);
        const first_id = "20260102T040000-dddddddd";
        const first_journal = try testing.allocator.create(Journal);
        try first_journal.create(io, work_dir, first_id, work);

        var context_cache: FileCache = .{ .gpa = testing.allocator };
        defer context_cache.deinit();
        var skill_cache: FileCache = .{ .gpa = testing.allocator };
        defer skill_cache.deinit();
        const Places = struct {
            const Self = @This();
            io: std.Io,
            context_cache: *FileCache,
            skill_cache: *FileCache,
            place: Place = undefined,
            source: system_prompt.Source = undefined,
            kinds: tools.agent.Agents = undefined,
            built: u32 = 0,
            freed: u32 = 0,
            const helpers_of_other: []const agents.Definition = &.{
                agents.default,
                .{ .name = "helper", .description = "Helps.", .prompt = "Helper of other." },
            };

            fn build(ctx: *anyopaque, cwd: []const u8) anyerror!*Place {
                const self: *Self = @ptrCast(@alignCast(ctx));
                self.built += 1;
                const owned = try testing.allocator.dupe(u8, cwd);
                self.source = .{
                    .io = self.io,
                    .cwd = owned,
                    .context_cache = self.context_cache,
                    .skill_cache = self.skill_cache,
                };
                self.kinds = .{
                    .definitions = helpers_of_other,
                    .root_agent = .{ .name = "default", .description = "", .prompt = "Root of other." },
                };
                self.place = .{ .cwd = owned, .prompt = &self.source, .agents = &self.kinds };
                return &self.place;
            }

            fn free(ctx: *anyopaque, place: *Place) void {
                const self: *Self = @ptrCast(@alignCast(ctx));
                testing.allocator.free(place.cwd);
                self.freed += 1;
            }
        };
        var places: Places = .{ .io = io, .context_cache = &context_cache, .skill_cache = &skill_cache };
        var kinds: tools.agent.Agents = .{};
        const registry = try agentRegistry(arena, &kinds);
        const work_source: system_prompt.Source = .{
            .io = io,
            .cwd = work,
            .context_cache = &context_cache,
            .skill_cache = &skill_cache,
        };

        var options = testOptions(&.{});
        options.cwd = work;
        options.session_id = first_id;
        options.journal = first_journal;
        options.session_dir = work_dir;
        options.registry = &registry;
        options.prompt = &work_source;
        options.agents = &kinds;
        options.places = .{ .ctx = &places, .build = Places.build, .free = Places.free };
        var harness: Harness = undefined;
        try harness.initOptions(io, &.{
            .{ .text = &.{"here"}, .prompt = "in work" },
            .{
                .calls = &.{
                    toolCall(
                        "call-1",
                        "agent__spawn",
                        "{\"title\":\"help\",\"prompt\":\"help\",\"agent\":\"helper\"}",
                    ),
                },
                .finish = .tool_calls,
                .prompt = "in work",
            },
            .{ .text = &.{"waiting"}, .prompt = "in work" },
            .{ .text = &.{"helped"}, .hold = true, .prompt = "help" },
            .{ .text = &.{"done"}, .prompt = "in work" },
        }, options);
        var harness_deinited = false;
        defer if (!harness_deinited) harness.deinit();
        kinds.spawner = harness.core.spawner();

        try harness.run("in work");
        try testing.expect(std.mem.find(u8, harness.script.answered(0).?.system, work) != null);

        try testing.expectEqual(.ok, try harness.roundTrip(try changeDir(first_id, "../other")));
        try testing.expectEqual(1, places.built);
        try harness.run("in other");
        try harness.script.waitForCount(4);
        harness.script.release();
        try harness.log.waitForRunEnds(3);

        const root = harness.script.answered(1).?.system;
        try testing.expect(std.mem.find(u8, root, other) != null);
        try testing.expect(std.mem.find(u8, root, "Root of other.") != null);
        const helper = harness.script.answered(3).?.system;
        try testing.expect(std.mem.find(u8, helper, other) != null);
        try testing.expect(std.mem.find(u8, helper, "Helper of other.") != null);
        try testing.expectEqual(0, places.freed);

        harness.deinit();
        harness_deinited = true;
        try testing.expectEqual(1, places.freed);
    }
}

test "a cd moves the agent to the place of another directory and its later child agents with it" {
    const io = testing.io;
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var tmp = try helpers.TempDir.init(io);
    defer tmp.cleanup();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const base = buf[0..try tmp.dir.realPath(io, &buf)];
    try tmp.dir.createDirPath(io, "work");
    try tmp.dir.createDirPath(io, "other");
    try tmp.dir.writeFile(io, .{ .sub_path = "other/AGENTS.md", .data = "Rules of other." });
    const work = try std.Io.Dir.path.join(arena, &.{ base, "work" });
    const other = try std.Io.Dir.path.join(arena, &.{ base, "other" });

    var context_cache: FileCache = .{ .gpa = testing.allocator };
    defer context_cache.deinit();
    var skill_cache: FileCache = .{ .gpa = testing.allocator };
    defer skill_cache.deinit();
    const Places = struct {
        const Self = @This();
        io: std.Io,
        context_cache: *FileCache,
        skill_cache: *FileCache,
        place: Place = undefined,
        source: system_prompt.Source = undefined,
        kinds: tools.agent.Agents = undefined,
        built: u32 = 0,
        const helpers_of_other: []const agents.Definition = &.{
            agents.default,
            .{ .name = "helper", .description = "Helps.", .prompt = "Helper of other." },
        };

        fn build(ctx: *anyopaque, cwd: []const u8) anyerror!*Place {
            const self: *Self = @ptrCast(@alignCast(ctx));
            self.built += 1;
            const owned = try testing.allocator.dupe(u8, cwd);
            self.source = .{
                .io = self.io,
                .cwd = owned,
                .context = &.{"AGENTS.md"},
                .context_cache = self.context_cache,
                .skill_cache = self.skill_cache,
            };
            self.kinds = .{ .definitions = helpers_of_other };
            self.place = .{ .cwd = owned, .prompt = &self.source, .agents = &self.kinds };
            return &self.place;
        }

        fn free(_: *anyopaque, place: *Place) void {
            testing.allocator.free(place.cwd);
        }
    };
    var places: Places = .{ .io = io, .context_cache = &context_cache, .skill_cache = &skill_cache };
    var kinds: tools.agent.Agents = .{};
    const registry = try agentRegistry(arena, &kinds);
    kinds.definitions = &.{
        agents.default,
        .{ .name = "helper", .description = "Helps.", .prompt = "Helper of work." },
    };
    const work_source: system_prompt.Source = .{
        .io = io,
        .cwd = work,
        .context_cache = &context_cache,
        .skill_cache = &skill_cache,
    };

    var options = testOptions(&.{});
    options.cwd = work;
    options.registry = &registry;
    options.prompt = &work_source;
    options.agents = &kinds;
    options.places = .{ .ctx = &places, .build = Places.build, .free = Places.free };
    const pwd = "{\"command\":\"pwd\",\"timeout\":5,\"cwd\":\".\"}";
    const helper_first = "{\"title\":\"a\",\"prompt\":\"first\",\"agent\":\"helper\"}";
    const helper_second = "{\"title\":\"b\",\"prompt\":\"second\",\"agent\":\"helper\"}";
    var harness: Harness = undefined;
    try harness.initOptions(io, &.{
        .{
            .calls = &.{toolCall("call-1", "agent__spawn", helper_first)},
            .finish = .tool_calls,
            .prompt = "go",
        },
        .{ .calls = &.{toolCall("call-h1", "bash", pwd)}, .finish = .tool_calls, .hold = true, .prompt = "first" },
        .{ .calls = &.{toolCall("call-2", "cd", "{\"path\":\"../other\"}")}, .finish = .tool_calls, .prompt = "go" },
        .{ .calls = &.{toolCall("call-3", "bash", pwd)}, .finish = .tool_calls, .prompt = "go" },
        .{
            .calls = &.{toolCall("call-4", "agent__spawn", helper_second)},
            .finish = .tool_calls,
            .prompt = "go",
        },
        .{ .text = &.{"waiting"}, .prompt = "go" },
        .{ .text = &.{"second done"}, .hold = true, .prompt = "second" },
        .{ .text = &.{"first done"}, .prompt = "first" },
        .{ .text = &.{"done"}, .prompt = "go" },
        .{ .text = &.{"done"}, .prompt = "go" },
    }, options);
    defer harness.deinit();
    kinds.spawner = harness.core.spawner();

    try harness.run("go");
    try harness.script.waitForCount(7);
    harness.script.release();
    for (0..10_000) |_| {
        if (harness.script.answered(7) != null) break;
        try io.sleep(.fromMilliseconds(1), .awake);
    } else return error.Timeout;
    try harness.log.waitForRunEnds(2);

    try testing.expect(std.mem.find(u8, harness.script.answered(2).?.system, work) != null);
    const moved = harness.script.answered(3).?;
    try testing.expect(std.mem.find(u8, resultText(moved.messages, "call-2"), other) != null);
    try testing.expect(std.mem.find(u8, moved.system, other) != null);
    try testing.expect(std.mem.find(u8, moved.system, "Rules of other.") != null);
    const ran = resultText(harness.script.answered(4).?.messages, "call-3");
    try testing.expect(std.mem.find(u8, ran, other) != null);
    try testing.expect(std.mem.find(u8, harness.script.answered(6).?.system, "Helper of other.") != null);
    const kept = resultText(harness.script.answered(7).?.messages, "call-h1");
    try testing.expect(std.mem.find(u8, kept, work) != null);
    try testing.expectEqual(1, places.built);
}

test "a cd out of the writable directories asks, and an allow for the session asks no more" {
    var seeds: helpers.Sim.Seeds = .selected;
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = sim.io(0);
        var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();

        var tmp = try helpers.TempDir.init(io);
        defer tmp.cleanup();
        var buf: [std.fs.max_path_bytes]u8 = undefined;
        const base = buf[0..try tmp.dir.realPath(io, &buf)];
        try tmp.dir.createDirPath(io, "work/sub");
        try tmp.dir.createDirPath(io, "other");
        const work = try std.Io.Dir.path.join(arena, &.{ base, "work" });

        const Places = struct {
            const Self = @This();
            io: std.Io,
            arena: std.mem.Allocator,
            const Built = struct { place: Place, limits: Sandbox };

            /// Tools in `cwd` may write only in `cwd`.
            fn limitsOf(self: *const Self, a: std.mem.Allocator, cwd: []const u8) !Sandbox {
                var problems: std.ArrayList([]const u8) = .empty;
                const spec: sandbox.Spec = .{ .write = .{ .allow = &.{"."} } };
                return .{ .cwd = cwd, .policy = try sandbox.build(a, self.io, &.{spec}, .{ .cwd = cwd }, &problems) };
            }

            fn build(ctx: *anyopaque, cwd: []const u8) anyerror!*Place {
                const self: *Self = @ptrCast(@alignCast(ctx));
                const built = try self.arena.create(Built);
                const owned = try testing.allocator.dupe(u8, cwd);
                built.limits = try self.limitsOf(self.arena, owned);
                built.place = .{ .cwd = owned, .sandbox = &built.limits };
                return &built.place;
            }

            fn free(_: *anyopaque, place: *Place) void {
                testing.allocator.free(place.cwd);
            }
        };
        var places: Places = .{ .io = io, .arena = arena };
        const work_limits = try places.limitsOf(arena, work);
        const registry = try Registry.builtin(arena);

        var options = testOptions(&.{});
        options.cwd = work;
        options.registry = &registry;
        options.sandbox = &work_limits;
        options.places = .{ .ctx = &places, .build = Places.build, .free = Places.free };
        var harness: Harness = undefined;
        try harness.initOptions(io, &.{
            .{ .calls = &.{toolCall("call-1", "cd", "{\"path\":\"sub\"}")}, .finish = .tool_calls },
            .{ .calls = &.{toolCall("call-2", "cd", "{\"path\":\"../../other\"}")}, .finish = .tool_calls },
            .{ .calls = &.{toolCall("call-3", "cd", "{\"path\":\"../work\"}")}, .finish = .tool_calls },
            .{ .calls = &.{toolCall("call-4", "cd", "{\"path\":\"../work\"}")}, .finish = .tool_calls },
            .{ .calls = &.{toolCall("call-5", "cd", "{\"path\":\"../other\"}")}, .finish = .tool_calls },
            .{ .text = &.{"done"} },
        }, options);
        defer harness.deinit();

        try harness.submit("go");
        const replies = [_]u32{ 1, 2, 0 };
        inline for (replies, 1..) |choice, count| {
            try harness.log.waitFor(.dialog_open, count);
            const reply: dialogs.Reply = .{ .id = lastDialog(&harness.log), .answer = pick(choice) };
            try testing.expectEqual(.ok, try harness.roundTrip(try replying(reply)));
        }
        try harness.log.waitForRunEnds(1);
        try testing.expectEqual(3, harness.log.count(.dialog_open));
        const last = harness.script.answered(5).?.messages;
        try testing.expect(std.mem.find(u8, resultText(last, "call-1"), "/work/sub") != null);
        try testing.expect(std.mem.find(u8, resultText(last, "call-2"), "/other") != null);
        try testing.expect(std.mem.endsWith(u8, resultText(last, "call-3"), "/work: the user did not allow it"));
        try testing.expect(std.mem.find(u8, resultText(last, "call-4"), "/work") != null);
        try testing.expect(std.mem.find(u8, resultText(last, "call-5"), "/other") != null);
    }
}

test "cd through a symlink pointing outside the working directory asks the user" {
    const io = testing.io;
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var tmp = try helpers.TempDir.init(io);
    defer tmp.cleanup();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const base = buf[0..try tmp.dir.realPath(io, &buf)];
    try tmp.dir.createDirPath(io, "work");
    try tmp.dir.createDirPath(io, "other");
    const work = try std.Io.Dir.path.join(arena, &.{ base, "work" });
    const other = try std.Io.Dir.path.join(arena, &.{ base, "other" });
    try tmp.dir.symLink(io, other, "work/link", .{ .is_directory = true });

    var problems: std.ArrayList([]const u8) = .empty;
    const spec: sandbox.Spec = .{ .write = .{ .allow = &.{"."} } };
    const work_limits: Sandbox = .{
        .cwd = work,
        .policy = try sandbox.build(arena, io, &.{spec}, .{ .cwd = work }, &problems),
    };
    const registry = try Registry.builtin(arena);

    var options = testOptions(&.{});
    options.cwd = work;
    options.registry = &registry;
    options.sandbox = &work_limits;
    var harness: Harness = undefined;
    try harness.initOptions(io, &.{
        .{ .calls = &.{toolCall("call-1", "cd", "{\"path\":\"link\"}")}, .finish = .tool_calls },
        .{ .text = &.{"done"} },
    }, options);
    defer harness.deinit();

    try harness.submit("go");
    try harness.log.waitFor(.dialog_open, 1);
    const reply: dialogs.Reply = .{ .id = lastDialog(&harness.log), .answer = pick(2) };
    try testing.expectEqual(.ok, try harness.roundTrip(try replying(reply)));
    try harness.log.waitForRunEnds(1);
    try testing.expectEqual(1, harness.log.count(.dialog_open));
    const last = harness.script.answered(1).?.messages;
    try testing.expect(std.mem.endsWith(u8, resultText(last, "call-1"), "/other: the user did not allow it"));
}

test "a UI cd moves the root agent and changes the header of a session with no file yet" {
    var seeds: helpers.Sim.Seeds = .selected;
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = sim.io(0);
        var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();

        var tmp = try helpers.TempDir.init(io);
        defer tmp.cleanup();
        var buf: [std.fs.max_path_bytes]u8 = undefined;
        const base = buf[0..try tmp.dir.realPath(io, &buf)];
        try tmp.dir.createDirPath(io, "work");
        try tmp.dir.createDirPath(io, "other");
        const root_path = try std.Io.Dir.path.join(arena, &.{ base, "sessions" });
        const work = try std.Io.Dir.path.join(arena, &.{ base, "work" });
        const other = try std.Io.Dir.path.join(arena, &.{ base, "other" });
        const work_dir = try session_dirs.openDir(io, root_path, work);
        defer work_dir.close(io);
        const first_id = "20260102T040000-dddddddd";
        const file_name = first_id ++ Journal.extension;
        const first_journal = try testing.allocator.create(Journal);
        try first_journal.createDeferred(testing.allocator, io, work_dir, first_id, work);

        const Places = struct {
            fn build(ctx: *anyopaque, cwd: []const u8) anyerror!*Place {
                const a: *const std.mem.Allocator = @ptrCast(@alignCast(ctx));
                const place = try a.create(Place);
                place.* = .{ .cwd = try testing.allocator.dupe(u8, cwd) };
                return place;
            }

            fn free(_: *anyopaque, place: *Place) void {
                testing.allocator.free(place.cwd);
            }
        };
        var options = testOptions(&.{});
        options.cwd = work;
        options.session_id = first_id;
        options.journal = first_journal;
        options.session_dir = work_dir;
        options.places = .{ .ctx = @constCast(&arena), .build = Places.build, .free = Places.free };
        var harness: Harness = undefined;
        try harness.initOptions(io, &.{.{ .text = &.{"done"} }}, options);
        defer harness.deinit();

        try testing.expectEqual(.invalid, try harness.roundTrip(try changeDir(first_id, "nope")));
        try testing.expectEqual(.unknown_agent, try harness.roundTrip(try changeDir("nobody", "../other")));
        try testing.expectEqual(.ok, try harness.roundTrip(try changeDir(first_id, "../other")));
        try testing.expectEqualStrings(other, harness.core.root.place.cwd);
        harness.log.collect();
        for (harness.log.events.items) |event| {
            if (event == .session and std.mem.eql(u8, event.session.cwd, other)) break;
        } else return error.TestUnexpectedResult;
        try testing.expectError(error.FileNotFound, work_dir.statFile(io, file_name, .{}));

        try harness.run("go");
        const text = try work_dir.readFileAlloc(io, file_name, arena, .limited(1 << 16));
        const header = text[0..std.mem.findScalar(u8, text, '\n').?];
        try testing.expect(std.mem.find(u8, header, other) != null);
        try testing.expect(std.mem.find(u8, text, "\"type\":\"cwd\"") == null);
    }
}

test "a cd runs the change_directory hooks with the old and new directory and the agent that moved" {
    var seeds: helpers.Sim.Seeds = .selected;
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = sim.io(0);
        var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();

        var tmp = try helpers.TempDir.init(io);
        defer tmp.cleanup();
        var buf: [std.fs.max_path_bytes]u8 = undefined;
        const base = buf[0..try tmp.dir.realPath(io, &buf)];
        try tmp.dir.createDirPath(io, "work");
        try tmp.dir.createDirPath(io, "other");
        const work = try std.Io.Dir.path.join(arena, &.{ base, "work" });
        const other = try std.Io.Dir.path.join(arena, &.{ base, "other" });

        const Places = struct {
            fn build(ctx: *anyopaque, cwd: []const u8) anyerror!*Place {
                const a: *const std.mem.Allocator = @ptrCast(@alignCast(ctx));
                const place = try a.create(Place);
                place.* = .{ .cwd = try testing.allocator.dupe(u8, cwd) };
                return place;
            }

            fn free(_: *anyopaque, place: *Place) void {
                testing.allocator.free(place.cwd);
            }
        };
        const Moves = struct {
            const Self = @This();
            io: std.Io,
            lock: std.Io.Mutex = .init,
            seen: [4][]const u8 = undefined,
            count: u32 = 0,

            fn moved(
                ctx: ?*anyopaque,
                run: tools.Context.Metadata,
                change: DirectoryChange,
                _: ?*const Latch,
                _: *Diagnostics,
            ) anyerror!void {
                const self: *Self = @ptrCast(@alignCast(ctx.?));
                const who = if (run.parent == null) "root" else "sub";
                const line = try testing.allocator.print(
                    "{s} {s} {s} {s}",
                    .{ who, run.cwd.?, change.old, change.new },
                );
                self.lock.lockUncancelable(self.io);
                defer self.lock.unlock(self.io);
                self.seen[self.count] = line;
                self.count += 1;
            }

            fn wait(self: *Self, count: u32) !void {
                for (0..10_000) |_| {
                    {
                        self.lock.lockUncancelable(self.io);
                        defer self.lock.unlock(self.io);
                        if (self.count >= count) return;
                    }
                    try self.io.sleep(.fromMilliseconds(1), .awake);
                }
                return error.Timeout;
            }
        };
        var moves: Moves = .{ .io = io };
        defer for (moves.seen[0..moves.count]) |line| testing.allocator.free(line);

        var kinds: tools.agent.Agents = .{};
        var registry = try agentRegistry(arena, &kinds);
        registry.hooks = &.{.{ .name = "test", .ctx = &moves, .change_directory = Moves.moved }};
        var options = testOptions(&.{});
        options.cwd = work;
        options.registry = &registry;
        options.places = .{ .ctx = @constCast(&arena), .build = Places.build, .free = Places.free };
        const cd = "{\"path\":\"../other\"}";
        var harness: Harness = undefined;
        try harness.initOptions(io, &.{
            .{
                .calls = &.{toolCall("call-1", "agent__spawn", "{\"title\":\"look\",\"prompt\":\"find x\"}")},
                .finish = .tool_calls,
                .prompt = "go",
            },
            .{ .text = &.{"waiting"}, .prompt = "go" },
            .{ .calls = &.{toolCall("sub-1", "cd", cd)}, .finish = .tool_calls, .prompt = "find x" },
            .{ .text = &.{"x is here"}, .hold = true, .prompt = "find x" },
            .{ .calls = &.{toolCall("call-2", "cd", cd)}, .finish = .tool_calls, .prompt = "go" },
            .{ .text = &.{"done"}, .prompt = "go" },
        }, options);
        defer harness.deinit();
        kinds.spawner = harness.core.spawner();

        harness.log.skip = helpers.isActionState;
        try harness.runAndWake("go");
        try testing.expectEqual(.ok, try harness.roundTrip(try changeDir("s", work)));
        try moves.wait(3);

        const expected = [_][]const u8{
            try arena.print("sub {s} {s} {s}", .{ other, work, other }),
            try arena.print("root {s} {s} {s}", .{ other, work, other }),
            try arena.print("root {s} {s} {s}", .{ work, other, work }),
        };
        try testing.expectEqual(expected.len, moves.count);
        for (expected, moves.seen[0..moves.count]) |want, got| try testing.expectEqualStrings(want, got);

        const Update = struct { id: []const u8, cwd: []const u8 };
        const updates = [_]Update{
            .{ .id = "s/1", .cwd = other },
            .{ .id = "s", .cwd = other },
            .{ .id = "s", .cwd = work },
        };
        var moved: std.ArrayList(Update) = .empty;
        var count: usize = 1;
        while (moved.items.len < updates.len) : (count += 1) {
            try harness.log.waitFor(.agent_update, count);
            moved.clearRetainingCapacity();
            var root_cwd: []const u8 = work;
            var child_cwd: []const u8 = work;
            for (harness.log.events.items) |event| {
                if (event != .agent_update) continue;
                const agent = event.agent_update.agent;
                const last = if (std.mem.eql(u8, agent.id, "s")) &root_cwd else &child_cwd;
                if (std.mem.eql(u8, last.*, agent.cwd)) continue;
                last.* = agent.cwd;
                try moved.append(arena, .{ .id = agent.id, .cwd = agent.cwd });
            }
        }
        try testing.expectEqualDeep(@as([]const Update, &updates), moved.items);
    }
}

test "a UI cd finishes its change_directory hooks before the next run starts" {
    var seeds: helpers.Sim.Seeds = .selected;
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = sim.io(0);
        var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();

        var tmp = try helpers.TempDir.init(io);
        defer tmp.cleanup();
        var buf: [std.fs.max_path_bytes]u8 = undefined;
        const base = buf[0..try tmp.dir.realPath(io, &buf)];
        try tmp.dir.createDirPath(io, "work");
        try tmp.dir.createDirPath(io, "other");
        const work = try std.Io.Dir.path.join(arena, &.{ base, "work" });

        const Order = struct {
            const Self = @This();
            io: std.Io,
            entered: std.Io.Event = .unset,
            release: std.Io.Event = .unset,
            cd_done: std.atomic.Value(bool) = .init(false),
            cd_aborted: std.atomic.Value(bool) = .init(false),
            saw_cd_done: std.atomic.Value(bool) = .init(false),

            fn moved(
                ctx: ?*anyopaque,
                _: tools.Context.Metadata,
                _: DirectoryChange,
                abort: ?*const Latch,
                _: *Diagnostics,
            ) anyerror!void {
                const self: *Self = @ptrCast(@alignCast(ctx.?));
                self.entered.set(self.io);
                try self.release.wait(self.io);
                if (abort) |latch| {
                    if (latch.isSet()) self.cd_aborted.store(true, .release);
                }
                self.cd_done.store(true, .release);
            }

            fn runStart(ctx: ?*anyopaque, _: tools.Context.Metadata, _: ?*const Latch, _: *Diagnostics) anyerror!void {
                const self: *Self = @ptrCast(@alignCast(ctx.?));
                self.saw_cd_done.store(self.cd_done.load(.acquire), .release);
            }
        };
        var order: Order = .{ .io = io };

        var registry = try Registry.builtin(arena);
        registry.hooks = &.{.{
            .name = "test",
            .ctx = &order,
            .change_directory = Order.moved,
            .run_start = Order.runStart,
        }};
        var options = testOptions(&.{});
        options.cwd = work;
        options.registry = &registry;
        var harness: Harness = undefined;
        try harness.initOptions(io, &.{.{ .text = &.{"done"} }}, options);
        defer harness.deinit();
        defer order.release.set(io);

        try testing.expectEqual(.ok, try harness.roundTrip(try changeDir("s", "../other")));
        try order.entered.wait(io);
        try harness.submit("go");
        _ = try harness.roundTrip(.{ .interrupt = try testing.allocator.dupe(u8, "") });
        order.release.set(io);
        try harness.log.waitForRunEnds(1);
        try testing.expect(order.saw_cd_done.load(.acquire));
        try testing.expect(!order.cd_aborted.load(.acquire));
    }
}

test "the tools of an agent use the limits of its place" {
    var seeds: helpers.Sim.Seeds = .selected;
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = sim.io(0);
        var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();

        var tmp = try helpers.TempDir.init(io);
        defer tmp.cleanup();
        var buf: [std.fs.max_path_bytes]u8 = undefined;
        const base = buf[0..try tmp.dir.realPath(io, &buf)];
        try tmp.dir.createDirPath(io, "work");
        try tmp.dir.createDirPath(io, "other");
        const root_path = try std.Io.Dir.path.join(arena, &.{ base, "sessions" });
        const work = try std.Io.Dir.path.join(arena, &.{ base, "work" });
        const other = try std.Io.Dir.path.join(arena, &.{ base, "other" });
        const work_dir = try session_dirs.openDir(io, root_path, work);
        defer work_dir.close(io);
        const first_id = "20260102T040000-dddddddd";
        const first_journal = try testing.allocator.create(Journal);
        try first_journal.create(io, work_dir, first_id, work);

        const Places = struct {
            const Self = @This();
            io: std.Io,
            arena: std.mem.Allocator,
            place: Place = undefined,
            limits: Sandbox = undefined,

            /// Tools in `cwd` may write only in `cwd`.
            fn limitsOf(self: *const Self, a: std.mem.Allocator, cwd: []const u8) !Sandbox {
                var problems: std.ArrayList([]const u8) = .empty;
                const spec: sandbox.Spec = .{ .write = .{ .allow = &.{"."} } };
                return .{ .cwd = cwd, .policy = try sandbox.build(a, self.io, &.{spec}, .{ .cwd = cwd }, &problems) };
            }

            fn build(ctx: *anyopaque, cwd: []const u8) anyerror!*Place {
                const self: *Self = @ptrCast(@alignCast(ctx));
                const owned = try testing.allocator.dupe(u8, cwd);
                self.limits = try self.limitsOf(self.arena, owned);
                self.place = .{ .cwd = owned, .sandbox = &self.limits };
                return &self.place;
            }

            fn free(_: *anyopaque, place: *Place) void {
                testing.allocator.free(place.cwd);
            }
        };
        var places: Places = .{ .io = io, .arena = arena };
        const work_limits = try places.limitsOf(arena, work);
        const registry = try Registry.builtin(arena);

        var options = testOptions(&.{});
        options.cwd = work;
        options.session_id = first_id;
        options.journal = first_journal;
        options.session_dir = work_dir;
        options.registry = &registry;
        options.sandbox = &work_limits;
        options.places = .{ .ctx = &places, .build = Places.build, .free = Places.free };
        const writes = struct {
            fn of(a: std.mem.Allocator, dir: []const u8, name: []const u8) ![]const u8 {
                return a.print("{{\"path\":\"{s}/{s}\",\"content\":\"x\"}}", .{ dir, name });
            }
        };
        var harness: Harness = undefined;
        try harness.initOptions(io, &.{
            .{
                .calls = &.{
                    toolCall("call-1", "write", try writes.of(arena, work, "from_work")),
                    toolCall("call-2", "write", try writes.of(arena, other, "from_work")),
                },
                .finish = .tool_calls,
                .prompt = "in work",
            },
            .{ .text = &.{"done"}, .prompt = "in work" },
            .{
                .calls = &.{
                    toolCall("call-3", "write", try writes.of(arena, other, "from_other")),
                    toolCall("call-4", "write", try writes.of(arena, work, "from_other")),
                },
                .finish = .tool_calls,
                .prompt = "in work",
            },
            .{ .text = &.{"done"}, .prompt = "in work" },
        }, options);
        defer harness.deinit();

        try harness.run("in work");
        try testing.expectEqual(.ok, try harness.roundTrip(try changeDir(first_id, "../other")));
        try harness.run("in other");

        _ = try tmp.dir.statFile(io, "work/from_work", .{});
        try testing.expectError(error.FileNotFound, tmp.dir.statFile(io, "other/from_work", .{}));
        _ = try tmp.dir.statFile(io, "other/from_other", .{});
        try testing.expectError(error.FileNotFound, tmp.dir.statFile(io, "work/from_other", .{}));
    }
}

test "an unrecorded root has a session id" {
    var seeds: helpers.Sim.Seeds = .selected;
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = sim.io(0);
        var options = testOptions(&.{});
        options.session_id = "";
        var harness: Harness = undefined;
        try harness.initOptions(io, &.{.{ .text = &.{"one"} }}, options);
        defer harness.deinit();

        try testing.expectEqual(Journal.id_len, harness.core.id.len);
        try testing.expectEqualStrings(harness.core.id, harness.core.root.id);

        try testing.expectEqual(.ok, try harness.roundTrip(try harness.rootPrompt("hello")));
        try harness.log.waitForRunEnds(1);
    }
}

test "run_action invokes core and custom extension actions by name" {
    var seeds: helpers.Sim.Seeds = .selected;
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = sim.io(0);
        const CustomCaller = struct {
            const Self = @This();
            called: std.ArrayList(u8) = .empty,

            fn caller(self: *Self) actions.Caller {
                return .{ .ctx = self, .call = call, .stop = stop, .list = list, .lookup = lookup };
            }

            fn call(
                ctx: *anyopaque,
                function: i32,
                args_json: []const u8,
                _: ?u32,
                _: []const u8,
                ended: actions.Ended,
            ) error{OutOfMemory}!void {
                const self: *Self = @ptrCast(@alignCast(ctx));
                defer ended.call();
                try self.called.print(testing.allocator, "{d}:{s};", .{ function, args_json });
            }

            fn stop(_: *anyopaque) void {}

            fn list(_: *anyopaque, arena: std.mem.Allocator) std.mem.Allocator.Error![]const actions.Scoped {
                return arena.dupe(actions.Scoped, &.{.{
                    .available = .{
                        .name = "custom.greet",
                        .label = "Greet",
                        .description = "Say hello",
                        .source = .extension,
                    },
                }});
            }

            fn lookup(_: *anyopaque, name: []const u8) ?i32 {
                return if (std.mem.eql(u8, name, "custom.greet")) 42 else null;
            }
        };
        var custom: CustomCaller = .{};
        defer custom.called.deinit(testing.allocator);

        var options = testOptions(&.{});
        options.caller = custom.caller();
        var harness: Harness = undefined;
        try harness.initOptions(io, &.{}, options);
        defer harness.deinit();

        var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena_state.deinit();
        var saw_custom = false;
        for (try harness.core.actionList(arena_state.allocator(), "")) |act| {
            if (std.mem.eql(u8, act.name, "custom.greet")) {
                saw_custom = true;
                try testing.expectEqualStrings("Greet", act.label);
                try testing.expectEqualStrings("Say hello", act.description);
            }
        }
        try testing.expect(saw_custom);

        try testing.expectEqual(.ok, try harness.roundTrip(.{ .run_action = .{
            .agent = try testing.allocator.dupe(u8, harness.core.id),
            .name = try testing.allocator.dupe(u8, "custom.greet"),
            .args = .{ .text = try testing.allocator.dupe(u8, "{\"who\":\"world\"}") },
        } }));
        try testing.expectEqualStrings("42:{\"who\":\"world\"};", custom.called.items);

        try testing.expectEqual(.unknown_action, try harness.roundTrip(.{ .run_action = .{
            .agent = try testing.allocator.dupe(u8, harness.core.id),
            .name = try testing.allocator.dupe(u8, "nope"),
        } }));

        const all_hints = try harness.core.actionList(arena_state.allocator(), "");
        const status_hints = try harness.core.statusActions(arena_state.allocator(), "");
        try testing.expect(hasAction(all_hints, "custom.greet"));
        try testing.expect(!hasAction(status_hints, "custom.greet"));
    }
}

test "ui-scoped extension actions filter per attached UI and reject mismatched run_action" {
    var seeds: helpers.Sim.Seeds = .selected;
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = sim.io(0);
        const ScopedCaller = struct {
            const Self = @This();
            called: std.ArrayList(u8) = .empty,
            changed: ?actions.Caller.Changed = null,
            tui_only_for_web: bool = false,

            fn caller(self: *Self) actions.Caller {
                return .{
                    .ctx = self,
                    .call = call,
                    .stop = stop,
                    .list = list,
                    .lookup = lookup,
                    .set_changed = setChanged,
                };
            }

            fn call(
                ctx: *anyopaque,
                function: i32,
                args_json: []const u8,
                _: ?u32,
                _: []const u8,
                ended: actions.Ended,
            ) error{OutOfMemory}!void {
                const self: *Self = @ptrCast(@alignCast(ctx));
                defer ended.call();
                try self.called.print(testing.allocator, "{d}:{s};", .{ function, args_json });
            }

            fn stop(_: *anyopaque) void {}

            fn setChanged(ctx: *anyopaque, cb: ?actions.Caller.Changed) void {
                const self: *Self = @ptrCast(@alignCast(ctx));
                self.changed = cb;
            }

            fn list(ctx: *anyopaque, arena: std.mem.Allocator) std.mem.Allocator.Error![]const actions.Scoped {
                const self: *Self = @ptrCast(@alignCast(ctx));
                return arena.dupe(actions.Scoped, &.{
                    .{
                        .available = .{ .name = "tui.only", .label = "TUI only", .source = .extension },
                        .ui = if (self.tui_only_for_web) &.{"web"} else &.{"tui"},
                    },
                    .{
                        .available = .{ .name = "both.uis", .label = "Both", .source = .extension },
                        .ui = &.{ "tui", "web" },
                    },
                    .{
                        .available = .{ .name = "any.ui", .label = "Any", .source = .extension },
                        .ui = &.{},
                    },
                });
            }

            fn lookup(_: *anyopaque, name: []const u8) ?i32 {
                if (std.mem.eql(u8, name, "tui.only")) return 1;
                if (std.mem.eql(u8, name, "both.uis")) return 2;
                if (std.mem.eql(u8, name, "any.ui")) return 3;
                return null;
            }
        };

        const lastActions = struct {
            fn get(log: *EventLog) []const actions.Available {
                var i = log.events.items.len;
                while (i > 0) {
                    i -= 1;
                    if (log.events.items[i] == .actions) return log.events.items[i].actions;
                }
                return &.{};
            }
        }.get;

        var custom: ScopedCaller = .{};
        defer custom.called.deinit(testing.allocator);

        var tui_log: EventLog = .{ .io = io };
        defer tui_log.deinit();
        var web_log: EventLog = .{ .io = io };
        defer web_log.deinit();
        var raw_log: EventLog = .{ .io = io };
        defer raw_log.deinit();

        var options = testOptions(&.{});
        options.caller = custom.caller();
        var harness: Harness = undefined;
        try harness.initOptions(io, &.{}, options);
        defer harness.deinit();

        try harness.sendFrom(tui_log.deliveries(), .{ .attach = .{ .name = try testing.allocator.dupe(u8, "tui") } });
        try tui_log.waitFor(.response, 1);
        try harness.subscribeFrom(tui_log.deliveries());
        try tui_log.waitFor(.replay_end, 1);

        try harness.sendFrom(web_log.deliveries(), .{ .attach = .{ .name = try testing.allocator.dupe(u8, "web") } });
        try web_log.waitFor(.response, 1);
        try harness.subscribeFrom(web_log.deliveries());
        try web_log.waitFor(.replay_end, 1);

        try harness.subscribeFrom(raw_log.deliveries());
        try raw_log.waitFor(.replay_end, 1);

        const hasAvailable = struct {
            fn check(list: []const actions.Available, name: []const u8) bool {
                for (list) |entry| {
                    if (std.mem.eql(u8, entry.name, name)) return true;
                }
                return false;
            }
        }.check;

        const tui_acts = lastActions(&tui_log);
        try testing.expect(hasAvailable(tui_acts, "tui.only"));
        try testing.expect(hasAvailable(tui_acts, "both.uis"));
        try testing.expect(hasAvailable(tui_acts, "any.ui"));

        const web_acts = lastActions(&web_log);
        try testing.expect(!hasAvailable(web_acts, "tui.only"));
        try testing.expect(hasAvailable(web_acts, "both.uis"));
        try testing.expect(hasAvailable(web_acts, "any.ui"));

        const raw_acts = lastActions(&raw_log);
        try testing.expect(!hasAvailable(raw_acts, "tui.only"));
        try testing.expect(!hasAvailable(raw_acts, "both.uis"));
        try testing.expect(hasAvailable(raw_acts, "any.ui"));

        const lastResponse = struct {
            fn get(log: *EventLog) protocol.Response.Outcome {
                var i = log.events.items.len;
                while (i > 0) {
                    i -= 1;
                    if (log.events.items[i] == .response) return log.events.items[i].response.outcome;
                }
                unreachable;
            }
        }.get;

        const tui_resp_before = tui_log.count(.response);
        try harness.sendFrom(tui_log.deliveries(), .{ .run_action = .{
            .agent = try testing.allocator.dupe(u8, harness.core.id),
            .name = try testing.allocator.dupe(u8, "tui.only"),
        } });
        try tui_log.waitFor(.response, tui_resp_before + 1);
        try testing.expect(lastResponse(&tui_log) == .result);
        try testing.expectEqualStrings("1:;", custom.called.items);

        const web_resp_before = web_log.count(.response);
        try harness.sendFrom(web_log.deliveries(), .{ .run_action = .{
            .agent = try testing.allocator.dupe(u8, harness.core.id),
            .name = try testing.allocator.dupe(u8, "tui.only"),
        } });
        try web_log.waitFor(.response, web_resp_before + 1);
        try testing.expectEqual(.unknown_action, lastResponse(&web_log).err.code);

        var tui_wait = tui_log.count(.actions);
        while (!hasAvailable(lastActions(&tui_log), "compact")) {
            tui_wait += 1;
            try tui_log.waitFor(.actions, tui_wait);
        }
        var web_wait = web_log.count(.actions);
        while (!hasAvailable(lastActions(&web_log), "compact")) {
            web_wait += 1;
            try web_log.waitFor(.actions, web_wait);
        }
        const tui_before = tui_log.count(.actions);
        const web_before = web_log.count(.actions);
        custom.tui_only_for_web = true;
        custom.changed.?.notify(custom.changed.?.ctx);
        try tui_log.waitFor(.actions, tui_before + 1);
        try web_log.waitFor(.actions, web_before + 1);
        try testing.expect(!hasAvailable(lastActions(&tui_log), "tui.only"));
        try testing.expect(hasAvailable(lastActions(&web_log), "tui.only"));
    }
}

test "runUiAction routes to matching attached UIs and targets invoking peer" {
    var seeds: helpers.Sim.Seeds = .selected;
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = sim.io(0);
        var tui1: EventLog = .{ .io = io };
        defer tui1.deinit();
        var tui2: EventLog = .{ .io = io };
        defer tui2.deinit();
        var web: EventLog = .{ .io = io };
        defer web.deinit();

        var harness: Harness = undefined;
        try harness.init(io, &.{});
        defer harness.deinit();

        try attachWithAction(&harness, &tui1, "tui", "open_editor");
        try attachWithAction(&harness, &tui2, "tui", "open_editor");
        try harness.sendFrom(web.deliveries(), .{ .attach = .{
            .name = try testing.allocator.dupe(u8, "web"),
        } });
        try web.waitFor(.response, 1);

        try testing.expectEqual(null, harness.core.runUiAction(null, "tui", "missing", "", null));
        try testing.expectEqual(null, harness.core.runUiAction(null, "web", "open_editor", "", null));

        const both = harness.core.runUiAction(null, "tui", "open_editor", "{\"path\":\"a.lua\"}", null).?;
        try testing.expectEqual(2, both.targets);
        try tui1.waitFor(.run_action, 1);
        try tui2.waitFor(.run_action, 1);
        try testing.expectEqual(@as(usize, 0), web.count(.run_action));
        try testing.expect(lastRunAction(&tui1).id != lastRunAction(&tui2).id);

        const first_serial = uiSerial(&harness, "tui", 0);
        const one = harness.core.runUiAction(first_serial, "tui", "open_editor", "{\"path\":\"b.lua\"}", null).?;
        try testing.expectEqual(1, one.targets);
        try testing.expect(one.id != both.id);
        try tui1.waitFor(.run_action, 2);
        try harness.sendFrom(tui2.deliveries(), .{ .status = .{} });
        try tui2.waitFor(.response, 2);
        try testing.expectEqual(@as(usize, 1), tui2.count(.run_action));

        const last = lastRunAction(&tui1);
        try testing.expectEqualStrings("open_editor", last.name);
        try testing.expectEqualStrings("{\"path\":\"b.lua\"}", last.args.text);
    }
}

test "a UI action's result or error reaches the caller once" {
    var seeds: helpers.Sim.Seeds = .selected;
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = sim.io(0);
        var tui: EventLog = .{ .io = io };
        defer tui.deinit();
        var results: UiResults = .{ .io = io };
        defer results.deinit();
        var harness: Harness = undefined;
        try harness.init(io, &.{});
        defer harness.deinit();
        try attachWithAction(&harness, &tui, "tui", "cursor");
        const serial = uiSerial(&harness, "tui", 0);

        const first = harness.core.runUiAction(null, "tui", "cursor", "", results.handler()).?;
        try tui.waitFor(.run_action, 1);
        const asked = lastRunAction(&tui).id;
        try testing.expectEqual(.ok, try harness.roundTripOn(&tui, .{ .action_reply = .{
            .id = asked,
            .result = .{ .text = try testing.allocator.dupe(u8, "{\"line\":4}") },
        } }));
        const got = try results.waitFor(1);
        try testing.expectEqual(first.id, got.call);
        try testing.expectEqual(serial, got.ui);
        try testing.expectEqualStrings("tui", got.name);
        try testing.expectEqualStrings("{\"line\":4}", got.outcome.result);
        try testing.expectEqual(.unknown_action, try harness.roundTripOn(&tui, .{ .action_reply = .{ .id = asked } }));

        const second = harness.core.runUiAction(null, "tui", "cursor", "", results.handler()).?;
        try tui.waitFor(.run_action, 2);
        try testing.expectEqual(.ok, try harness.roundTripOn(&tui, .{ .action_reply = .{
            .id = lastRunAction(&tui).id,
            .@"error" = try testing.allocator.dupe(u8, "no window"),
        } }));
        const failed = try results.waitFor(2);
        try testing.expectEqual(second.id, failed.call);
        try testing.expectEqualStrings("no window", failed.outcome.err);
        try testing.expectEqual(2, results.count());
    }
}

test "a UI action fails once when its UI detaches" {
    var seeds: helpers.Sim.Seeds = .selected;
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = sim.io(0);
        var first: EventLog = .{ .io = io };
        defer first.deinit();
        var second: EventLog = .{ .io = io };
        defer second.deinit();
        var results: UiResults = .{ .io = io };
        defer results.deinit();
        var harness: Harness = undefined;
        try harness.init(io, &.{});
        defer harness.deinit();
        try attachWithAction(&harness, &first, "nvim", "cursor");
        try attachWithAction(&harness, &second, "nvim", "cursor");
        const second_serial = uiSerial(&harness, "nvim", 1);

        const call = harness.core.runUiAction(null, "nvim", "cursor", "", results.handler()).?;
        try testing.expectEqual(2, call.targets);
        try first.waitFor(.run_action, 1);
        try second.waitFor(.run_action, 1);
        try testing.expectEqual(.ok, try harness.roundTripOn(&second, .detach));
        const detached = try results.waitFor(1);
        try testing.expectEqual(second_serial, detached.ui);
        try testing.expectEqualStrings("detached", detached.outcome.err);

        try testing.expectEqual(.ok, try harness.roundTripOn(&first, .{ .action_reply = .{
            .id = lastRunAction(&first).id,
        } }));
        const replied = try results.waitFor(2);
        try testing.expectEqualStrings("", replied.outcome.result);
        try testing.expectEqual(.ok, try harness.roundTripOn(&first, .{ .status = .{} }));
        try testing.expectEqual(2, results.count());
    }
}

test "a cancelled UI action sends action_cancel and refuses a late reply" {
    var seeds: helpers.Sim.Seeds = .selected;
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = sim.io(0);
        var tui: EventLog = .{ .io = io };
        defer tui.deinit();
        var results: UiResults = .{ .io = io };
        defer results.deinit();
        var harness: Harness = undefined;
        try harness.init(io, &.{});
        defer harness.deinit();
        try attachWithAction(&harness, &tui, "tui", "pick");

        const call = harness.core.runUiAction(null, "tui", "pick", "", results.handler()).?;
        try tui.waitFor(.run_action, 1);
        const asked = lastRunAction(&tui).id;
        harness.core.cancelUiAction(call.id);
        try tui.waitFor(.action_cancel, 1);
        try testing.expectEqual(asked, lastOf(&tui, .action_cancel).?);
        try testing.expectEqual(.unknown_action, try harness.roundTripOn(&tui, .{ .action_reply = .{ .id = asked } }));
        try testing.expectEqual(0, results.count());
    }
}

test "a reply to another UI's action is unknown_action" {
    var seeds: helpers.Sim.Seeds = .selected;
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = sim.io(0);
        var tui: EventLog = .{ .io = io };
        defer tui.deinit();
        var web: EventLog = .{ .io = io };
        defer web.deinit();
        var results: UiResults = .{ .io = io };
        defer results.deinit();
        var harness: Harness = undefined;
        try harness.init(io, &.{});
        defer harness.deinit();
        try attachWithAction(&harness, &tui, "tui", "pick");
        try attachWithAction(&harness, &web, "web", "other");

        _ = harness.core.runUiAction(null, "tui", "pick", "", results.handler()).?;
        try tui.waitFor(.run_action, 1);
        const asked = lastRunAction(&tui).id;
        try testing.expectEqual(.unknown_action, try harness.roundTripOn(&web, .{ .action_reply = .{ .id = asked } }));
        try testing.expectEqual(.ok, try harness.roundTripOn(&tui, .{ .action_reply = .{ .id = asked } }));
        _ = try results.waitFor(1);
    }
}

test "forced restart cancels open UI actions and delivers an error" {
    var seeds: helpers.Sim.Seeds = .selected;
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = sim.io(0);
        var tui: EventLog = .{ .io = io };
        defer tui.deinit();
        var results: UiResults = .{ .io = io };
        defer results.deinit();
        var restart: FailingRestart = .{ .io = io };
        var options = testOptions(&.{});
        options.restart = restart.hook();
        var harness: Harness = undefined;
        try harness.initOptions(io, &.{}, options);
        defer harness.deinit();
        try attachWithAction(&harness, &tui, "tui", "pick");

        _ = harness.core.runUiAction(null, "tui", "pick", "", results.handler()).?;
        try tui.waitFor(.run_action, 1);
        const asked = lastRunAction(&tui).id;
        try testing.expectEqual(.ok, try harness.roundTripOn(&tui, .{ .restart = .{ .mode = .force } }));
        try tui.waitFor(.action_cancel, 1);
        try testing.expectEqual(asked, lastOf(&tui, .action_cancel).?);
        const got = try results.waitFor(1);
        try testing.expectEqualStrings("the core stopped", got.outcome.err);
    }
}

test "a dialog stays open while no UI is attached and opens again in the next UI" {
    var seeds: helpers.Sim.Seeds = .selected;
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = sim.io(0);
        var received: DialogReplies = .{ .io = io };
        defer received.deinit();
        var harness: Harness = undefined;
        try harness.init(io, &.{});
        defer harness.deinit();
        harness.log.skip = helpers.isActionState;

        const open = try harness.core.openDialog(picked_dialog, received.handler());
        try harness.log.waitFor(.dialog_open, 1);
        try testing.expectEqual(.ok, try harness.roundTrip(.detach));
        const alone = try harness.core.openDialog(picked_dialog, received.handler());

        try harness.attachAgain();
        const attached = for (harness.log.events.items) |event| switch (event) {
            .response => |response| switch (response.outcome) {
                .result => |result| if (result == .attach) break result.attach,
                .err => {},
            },
            else => {},
        } else return error.TestUnexpectedResult;
        try testing.expectEqual(open, attached.snapshot.dialogs[0].id);
        if (attached.snapshot.dialogs.len == 1) {
            try harness.log.waitFor(.dialog_open, 3);
            try testing.expectEqual(alone, lastDialog(&harness.log));
        } else {
            try testing.expectEqual(alone, attached.snapshot.dialogs[1].id);
        }
        try testing.expectEqual(0, received.replies.items.len);

        const answer: dialogs.Reply = .{ .id = alone, .answer = pick(1) };
        try testing.expectEqual(.ok, try harness.roundTrip(try replying(answer)));
        const got = try received.waitFor(1);
        try testing.expectEqual(alone, got.id);
        try testing.expectEqualDeep(pick(1), got.answer);

        try testing.expectEqual(.ok, try harness.roundTrip(.detach));
        const late: dialogs.Reply = .{ .id = open, .answer = pick(0) };
        try testing.expectEqual(.not_attached, try harness.roundTrip(try replying(late)));
        try testing.expectEqual(.ok, try harness.roundTrip(.{ .attach = .{} }));
        try testing.expectEqual(.ok, try harness.roundTrip(try replying(late)));
        try testing.expectEqual(open, (try received.waitFor(2)).id);
    }
}

const ConfirmAsk = struct {
    fn run(core: *Core, answer: *?bool, abandoned: ?*const Latch) void {
        answer.* = core.confirm("s", "Run jj?", "Waiting for permission", if (abandoned) |latch| &.{latch} else &.{});
    }
};

test "confirm maps yes, no and cancel dialog answers" {
    var seeds: helpers.Sim.Seeds = .selected;
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = sim.io(0);
        var harness: Harness = undefined;
        try harness.init(io, &.{});
        defer harness.deinit();

        const cases = [_]struct { dialogs.Answer, bool }{
            .{ yes, true },
            .{ no, false },
            .{ .cancel, false },
        };
        for (cases, 1..) |case, round| {
            var answer: ?bool = null;
            var task = try io.concurrent(
                ConfirmAsk.run,
                .{ harness.core, &answer, null },
            );
            try harness.log.waitFor(.dialog_open, round);
            const shown = harness.log.events.items[harness.log.events.items.len - 1].dialog_open;
            try testing.expectEqualStrings("Run jj?", shown.questions[0].text.text);
            try testing.expectEqualStrings("Waiting for permission", shown.activity);
            try testing.expectEqual(
                .ok,
                try harness.roundTrip(try replying(.{ .id = shown.id, .answer = case[0] })),
            );
            task.await(io);
            try testing.expectEqual(case[1], answer.?);
        }
    }
}

/// The last attach that `log` got.
fn lastAttach(log: *const EventLog) protocol.Attached {
    var index = log.events.items.len;
    while (index > 0) {
        index -= 1;
        const event = log.events.items[index];
        if (event == .response and event.response.outcome == .result and event.response.outcome.result == .attach) {
            return event.response.outcome.result.attach;
        }
    }
    unreachable;
}

/// The id of the last dialog that `log` got.
fn lastDialog(log: *const EventLog) u32 {
    var index = log.events.items.len;
    while (index > 0) {
        index -= 1;
        if (log.events.items[index] == .dialog_open) return log.events.items[index].dialog_open.id;
    }
    unreachable;
}

test "confirm outlasts the root's stop, returns false when abandoned and waits for a UI" {
    var seeds: helpers.Sim.Seeds = .selected;
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = sim.io(0);
        var harness: Harness = undefined;
        try harness.init(io, &.{});
        defer harness.deinit();

        var answer: ?bool = null;
        var task = try io.concurrent(ConfirmAsk.run, .{ harness.core, &answer, null });
        try harness.log.waitFor(.dialog_open, 1);
        harness.core.root.abort.set(io);
        const first = lastDialog(&harness.log);
        const allowed: dialogs.Reply = .{ .id = first, .answer = yes };
        try testing.expectEqual(.ok, try harness.roundTrip(try replying(allowed)));
        task.await(io);
        try testing.expectEqual(true, answer.?);
        try harness.log.waitFor(.dialog_close, 1);
        harness.core.root.abort.reset();

        var gone: Latch = .{};
        var abandoned = try io.concurrent(ConfirmAsk.run, .{ harness.core, &answer, &gone });
        try harness.log.waitFor(.dialog_open, 2);
        const late = lastDialog(&harness.log);
        gone.set(io);
        abandoned.await(io);
        try testing.expectEqual(false, answer.?);
        try harness.log.waitFor(.dialog_close, 2);
        try testing.expectEqual(
            .unknown_action,
            try harness.roundTrip(try replying(.{ .id = late, .answer = yes })),
        );

        try testing.expectEqual(.ok, try harness.roundTrip(.detach));
        answer = null;
        var waiting = try io.concurrent(ConfirmAsk.run, .{ harness.core, &answer, null });
        try harness.attachAgain();
        const snapshot = lastAttach(&harness.log).snapshot.dialogs;
        try testing.expect(snapshot.len <= 1);
        if (snapshot.len == 0) try harness.log.waitFor(.dialog_open, 3);
        const shown = if (snapshot.len > 0) snapshot[0].id else lastDialog(&harness.log);
        const again: dialogs.Reply = .{ .id = shown, .answer = yes };
        try testing.expectEqual(.ok, try harness.roundTrip(try replying(again)));
        waiting.await(io);
        try testing.expectEqual(true, answer.?);
    }
}

test "confirm answers while the function of an action runs" {
    var seeds: helpers.Sim.Seeds = .selected;
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = sim.io(0);
        var holding: Holding = .{ .io = io };
        var options = testOptions(&.{});
        options.caller = holding.caller();
        var harness: Harness = undefined;
        try harness.initOptions(io, &.{}, options);
        defer harness.deinit();
        defer holding.finish();

        const Answering = struct {
            io: std.Io,
            answer: bool = false,
            done: std.Io.Event = .unset,

            const Self = @This();

            fn run(self: *Self, core: *Core) void {
                self.answer = core.confirm("s", "Run jj?", "Waiting for permission", &.{});
                self.done.set(self.io);
            }
        };
        try hold(&harness, &holding);
        var answering: Answering = .{ .io = io };
        var asking = try io.concurrent(Answering.run, .{ &answering, harness.core });
        defer asking.await(io);
        try harness.log.waitFor(.dialog_open, 1);
        const shown = harness.log.events.items[harness.log.events.items.len - 1].dialog_open;
        try testing.expectEqual(
            .ok,
            try harness.roundTrip(try replying(.{ .id = shown.id, .answer = yes })),
        );
        try answering.done.waitTimeout(io, within);
        try testing.expect(answering.answer);
    }
}

test "interrupt stops the function of an action while no prompt runs" {
    var seeds: helpers.Sim.Seeds = .selected;
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = sim.io(0);
        var holding: Holding = .{ .io = io };
        var options = testOptions(&.{});
        options.caller = holding.caller();
        var harness: Harness = undefined;
        try harness.initOptions(io, &.{}, options);
        defer harness.deinit();
        defer holding.finish();

        try expectActions(&harness, &.{"compact"});
        try hold(&harness, &holding);
        try expectActions(&harness, &.{"interrupt"});
        try testing.expectEqual(.ok, try harness.roundTrip(try runAction("interrupt", "")));
        try holding.stopped.waitTimeout(io, within);
        try expectActions(&harness, &.{"compact"});
    }
}

test "a UI receives actions when it subscribes" {
    var seeds: helpers.Sim.Seeds = .selected;
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = sim.io(0);
        var log: EventLog = .{ .io = io };
        defer log.deinit();
        var harness: Harness = undefined;
        try harness.init(io, &.{});
        defer harness.deinit();
        try harness.send(.detach);
        try harness.log.waitFor(.response, 1);
        try harness.sendFrom(log.deliveries(), .{ .attach = .{} });
        try log.waitFor(.response, 1);
        try harness.subscribeFrom(log.deliveries());
        try log.waitFor(.actions, 1);
    }
}

const RunHook = struct {
    ended: usize = 0,

    fn hook(self: *RunHook) Hook {
        return .{ .name = "run", .ctx = self, .turn_start = before, .tool_call = check, .run_end = end };
    }

    fn before(_: ?*anyopaque, arena: std.mem.Allocator, prompt: *Prompt, _: *Diagnostics) anyerror!void {
        const changed: system_prompt.Section = .{
            .name = "changed",
            .lines = &.{"Changed."},
        };
        prompt.sections = try std.mem.concat(
            arena,
            system_prompt.Section,
            &.{ prompt.sections, &.{changed} },
        );
    }

    fn check(_: ?*anyopaque, _: std.mem.Allocator, call: HookCall) anyerror!?[]const u8 {
        return if (std.mem.eql(u8, call.name, "bash")) "no bash today" else null;
    }

    fn end(ctx: ?*anyopaque, _: tools.Context.Metadata, _: *Diagnostics) anyerror!void {
        const self: *RunHook = @ptrCast(@alignCast(ctx.?));
        self.ended += 1;
        return error.Tired;
    }
};

test "run hooks mutate requests without changing session prompt, block calls and report errors" {
    var seeds: helpers.Sim.Seeds = .selected;
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = sim.io(0);
        var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        var state: RunHook = .{};
        var builder: Registry.Builder = try .init(arena);
        try builder.hook(state.hook());
        const registry = builder.registry();

        var options = testOptions(&.{});
        options.registry = &registry;
        var harness: Harness = undefined;
        const call = toolCall("call-1", "bash", "{\"command\":\"true\",\"cwd\":\".\",\"timeout\":5}");
        try harness.initOptions(io, &.{
            .{ .calls = &.{call}, .finish = .tool_calls },
            .{ .text = &.{"done"} },
        }, options);
        defer harness.deinit();

        try harness.run("go");

        const changed = "<section name=\"changed\">\nChanged.\n</section>";
        try testing.expect(std.mem.endsWith(u8, harness.request(0).system, changed));
        try testing.expectEqual(1, std.mem.count(u8, harness.request(1).system, changed));

        const events = harness.log.events.items;
        try testing.expectEqualSlices(
            Tag,
            &.{
                .response,
                .agent_update,
                .prompt_start,
                .reply_start,
                .tool_call,
                .tool_result,
                .reply_start,
                .text_delta,
                .notice,
                .agent_update,
            },
            try harness.log.tags(arena),
        );
        try testing.expect(events[5].tool_result.is_error);
        try testing.expectEqualStrings("the hook run failed in run_end: Tired", events[8].notice.text());
        try testing.expectEqual(1, state.ended);

        harness.script.steps = &.{
            .{ .calls = &.{call}, .finish = .tool_calls },
            .{ .text = &.{"done"} },
            .{ .text = &.{"again"} },
        };
        try harness.run("more");
        try testing.expectEqual(2, state.ended);
    }
}

const HeldCall = struct {
    io: std.Io,
    entered: std.Io.Event = .unset,
    abort: ?*Latch = null,
    changed: usize = 0,

    fn hook(self: *HeldCall) Hook {
        return .{ .name = "held", .ctx = self, .tool_call = check, .tool_result = change };
    }

    fn check(ctx: ?*anyopaque, _: std.mem.Allocator, _: HookCall) anyerror!?[]const u8 {
        const self: *HeldCall = @ptrCast(@alignCast(ctx.?));
        self.entered.set(self.io);
        _ = self.abort.?.wait(self.io, .{ .duration = .{ .raw = .fromSeconds(10), .clock = .awake } });
        return null;
    }

    fn change(ctx: ?*anyopaque, _: std.mem.Allocator, _: HookCall, _: *tools.Result) anyerror!void {
        const self: *HeldCall = @ptrCast(@alignCast(ctx.?));
        self.changed += 1;
    }
};

test "an interrupt during the tool_call hooks answers the call without running it" {
    var seeds: helpers.Sim.Seeds = .selected;
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = sim.io(0);
        var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        var held: HeldCall = .{ .io = io };
        var builder: Registry.Builder = try .init(arena);
        try builder.register(.{ .name = "echo", .description = "", .parameters_json = "{}", .execute = echoTool });
        try builder.hook(held.hook());
        const registry = builder.registry();
        var options = testOptions(&.{});
        options.registry = &registry;
        var harness: Harness = undefined;
        try harness.initOptions(io, &.{
            .{ .calls = &.{toolCall("call-1", "echo", "{}")}, .finish = .tool_calls },
        }, options);
        defer harness.deinit();
        held.abort = &harness.core.root.abort;

        try harness.submit("go");
        try held.entered.wait(io);
        try harness.interrupt();
        try harness.log.waitForRunEnds(1);

        try testing.expectEqualSlices(
            Tag,
            &.{
                .response,
                .agent_update,
                .prompt_start,
                .reply_start,
                .tool_call,
                .response,
                .tool_result,
                .notice,
                .agent_update,
            },
            try harness.log.tags(arena),
        );
        try testing.expectEqualStrings(
            "not run: aborted by user",
            harness.log.events.items[6].tool_result.body[0].bundle.plain().?,
        );
        try testing.expectEqual(0, held.changed);
    }
}

const StartGate = struct {
    io: std.Io,
    entered: std.Io.Event = .unset,
    open: std.Io.Event = .unset,
    started: std.atomic.Value(bool) = .init(false),
    ended_early: std.atomic.Value(bool) = .init(false),
    ended: std.atomic.Value(u32) = .init(0),

    fn start(ctx: ?*anyopaque, _: tools.Context.Metadata, _: ?*const Latch, _: *Diagnostics) anyerror!void {
        const self: *StartGate = @ptrCast(@alignCast(ctx.?));
        self.entered.set(self.io);
        self.open.waitUncancelable(self.io);
        self.started.store(true, .seq_cst);
    }

    fn end(ctx: ?*anyopaque, _: tools.Context.Metadata, _: *Diagnostics) anyerror!void {
        const self: *StartGate = @ptrCast(@alignCast(ctx.?));
        if (!self.started.load(.seq_cst)) self.ended_early.store(true, .seq_cst);
        _ = self.ended.fetchAdd(1, .seq_cst);
    }
};

test "an interrupt during run_start hooks ends the run after they finish" {
    var seeds: helpers.Sim.Seeds = .selected;
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = sim.io(0);
        var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena_state.deinit();
        var gate: StartGate = .{ .io = io };
        var builder: Registry.Builder = try .init(arena_state.allocator());
        try builder.hook(.{ .name = "gate", .ctx = &gate, .run_start = StartGate.start, .run_end = StartGate.end });
        const registry = builder.registry();
        var options = testOptions(&.{});
        options.registry = &registry;
        var harness: Harness = undefined;
        try harness.initOptions(io, &.{.{ .text = &.{"unused"} }}, options);
        defer harness.deinit();
        defer gate.open.set(io);

        try harness.submit("go");
        gate.entered.waitUncancelable(io);
        try testing.expectEqual(.ok, try harness.roundTrip(try harness.interruptRoot()));
        gate.open.set(io);
        try harness.log.waitForRunEnds(1);

        try testing.expectEqual(1, gate.ended.load(.seq_cst));
        try testing.expect(!gate.ended_early.load(.seq_cst));
        try testing.expectEqual(0, harness.script.requests.items.len);
        try expectNotice(&harness, "interrupted");

        try harness.run("again");
        try testing.expectEqual(2, gate.ended.load(.seq_cst));
        try testing.expectEqual(1, harness.script.requests.items.len);
    }
}

fn hideBash(_: ?*anyopaque, arena: std.mem.Allocator, prompt: *Prompt, _: *Diagnostics) anyerror!void {
    var kept = try prompt.tools.clone(arena);
    _ = kept.orderedRemove("bash");
    prompt.tools = kept;
}

test "tool removed by turn_start hook is hidden from prompt and blocked if called" {
    var seeds: helpers.Sim.Seeds = .selected;
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = sim.io(0);
        var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena_state.deinit();
        var builder: Registry.Builder = try .init(arena_state.allocator());
        try builder.hook(.{ .name = "hide", .turn_start = hideBash });
        const registry = builder.registry();
        var options = testOptions(&.{});
        options.registry = &registry;
        var harness: Harness = undefined;
        try harness.initOptions(io, &.{
            .{ .calls = &.{toolCall("call-1", "bash", "{\"command\":\"true\"}")}, .finish = .tool_calls },
            .{ .text = &.{"done"} },
        }, options);
        defer harness.deinit();

        try harness.run("go");

        const first = harness.request(0);
        for (first.tools) |name| try testing.expect(!std.mem.eql(u8, name, "bash"));
        try testing.expectEqual(tools.builtin.len - 1, first.tools.len);
        try testing.expect(std.mem.find(u8, first.system, "\n## bash\n") == null);
        try testing.expect(std.mem.find(u8, first.system, "\n## read\n") != null);
        try expectMessages(&.{
            .{ .user = .{ .text = "go" } },
            .{ .assistant = .{ .text = "", .tool_calls = &.{toolCall("call-1", "bash", "{\"command\":\"true\"}")} } },
            .{ .tool_result = .{ .call_id = "call-1", .text = "not run: the request did not offer the tool" } },
        }, harness.request(1).messages);
    }
}

test "turn_start and turn_end pair around each turn across tool calls, interrupts, and errors" {
    var seeds: helpers.Sim.Seeds = .selected;
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = sim.io(0);
        const Trace = struct {
            const Self = @This();
            io: std.Io,
            mutex: std.Io.Mutex = .init,
            events: std.ArrayList([]const u8) = .empty,
            fail_turn_end: bool = false,

            fn record(self: *Self, name: []const u8) void {
                self.mutex.lockUncancelable(self.io);
                defer self.mutex.unlock(self.io);
                self.events.append(testing.allocator, name) catch @panic("oom");
            }

            fn hook(self: *Self) Hook {
                return .{
                    .name = "trace",
                    .ctx = self,
                    .run_start = onRunStart,
                    .turn_start = onTurnStart,
                    .tool_call = onToolCall,
                    .tool_result = onToolResult,
                    .turn_end = onTurnEnd,
                    .run_end = onRunEnd,
                };
            }

            fn onRunStart(
                ctx: ?*anyopaque,
                _: tools.Context.Metadata,
                _: ?*const Latch,
                _: *Diagnostics,
            ) anyerror!void {
                const self: *Self = @ptrCast(@alignCast(ctx.?));
                self.record("run_start");
            }

            fn onTurnStart(ctx: ?*anyopaque, _: std.mem.Allocator, _: *Prompt, _: *Diagnostics) anyerror!void {
                const self: *Self = @ptrCast(@alignCast(ctx.?));
                self.record("turn_start");
            }

            fn onToolCall(ctx: ?*anyopaque, _: std.mem.Allocator, _: HookCall) anyerror!?[]const u8 {
                const self: *Self = @ptrCast(@alignCast(ctx.?));
                self.record("tool_call");
                return null;
            }

            fn onToolResult(ctx: ?*anyopaque, _: std.mem.Allocator, _: HookCall, _: *tools.Result) anyerror!void {
                const self: *Self = @ptrCast(@alignCast(ctx.?));
                self.record("tool_result");
            }

            fn onTurnEnd(
                ctx: ?*anyopaque,
                _: tools.Context.Metadata,
                diagnostics: *Diagnostics,
            ) anyerror!void {
                const self: *Self = @ptrCast(@alignCast(ctx.?));
                self.record("turn_end");
                if (self.fail_turn_end) {
                    diagnostics.set("turn cleanup failed");
                    return error.Failed;
                }
            }

            fn onRunEnd(ctx: ?*anyopaque, _: tools.Context.Metadata, _: *Diagnostics) anyerror!void {
                const self: *Self = @ptrCast(@alignCast(ctx.?));
                self.record("run_end");
            }
        };

        var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena_state.deinit();
        var trace_state: Trace = .{ .io = io };
        defer trace_state.events.deinit(testing.allocator);

        var builder: Registry.Builder = try .init(arena_state.allocator());
        try builder.register(.{ .name = "echo", .description = "", .parameters_json = "{}", .execute = echoTool });
        try builder.hook(trace_state.hook());
        const registry = builder.registry();

        var options = testOptions(&.{});
        options.registry = &registry;
        var harness: Harness = undefined;
        try harness.initOptions(io, &.{
            .{ .calls = &.{toolCall("call-1", "echo", "{}")}, .finish = .tool_calls },
            .{ .text = &.{"done"} },
        }, options);
        defer harness.deinit();

        try harness.run("go");
        try testing.expectEqualDeep(
            @as([]const []const u8, &.{
                "run_start",
                "turn_start",
                "tool_call",
                "tool_result",
                "turn_end",
                "turn_start",
                "turn_end",
                "run_end",
            }),
            trace_state.events.items,
        );

        trace_state.events.clearRetainingCapacity();
        trace_state.fail_turn_end = true;
        harness.script.steps = &.{
            .{ .calls = &.{toolCall("call-1", "echo", "{}")}, .finish = .tool_calls },
            .{ .text = &.{"done"} },
            .{ .text = &.{"par"}, .wait_for_abort = true },
        };
        try harness.submit("stop me");
        try harness.log.waitFor(.text_delta, 2);
        try testing.expectEqual(.ok, try harness.roundTrip(try harness.interruptRoot()));
        try harness.log.waitForRunEnds(2);

        try testing.expectEqualDeep(
            @as([]const []const u8, &.{ "run_start", "turn_start", "turn_end", "run_end" }),
            trace_state.events.items,
        );
        try expectNotice(&harness, "the hook trace failed in turn_end: turn cleanup failed");
    }
}

test "compaction does not run turn_start or turn_end hooks" {
    var seeds: helpers.Sim.Seeds = .selected;
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = sim.io(0);
        const Counter = struct {
            const Self = @This();
            starts: std.atomic.Value(usize) = .init(0),
            ends: std.atomic.Value(usize) = .init(0),

            fn hook(self: *Self) Hook {
                return .{ .name = "count", .ctx = self, .turn_start = onStart, .turn_end = onEnd };
            }

            fn onStart(ctx: ?*anyopaque, arena: std.mem.Allocator, prompt: *Prompt, _: *Diagnostics) anyerror!void {
                const self: *Self = @ptrCast(@alignCast(ctx.?));
                _ = self.starts.fetchAdd(1, .seq_cst);
                prompt.events = try arena.dupe(provider.Event, &.{.{ .source = "hook", .text = "ephemeral" }});
            }

            fn onEnd(ctx: ?*anyopaque, _: tools.Context.Metadata, _: *Diagnostics) anyerror!void {
                const self: *Self = @ptrCast(@alignCast(ctx.?));
                _ = self.ends.fetchAdd(1, .seq_cst);
            }
        };

        var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena_state.deinit();
        var counter: Counter = .{};
        var builder: Registry.Builder = try .init(arena_state.allocator());
        try builder.hook(counter.hook());
        const registry = builder.registry();

        var options = compactingOptions();
        options.registry = &registry;
        var harness: Harness = undefined;
        try harness.initOptions(io, &.{
            .{ .text = &.{"first"}, .usage = .{ .input = 900 } },
            .{ .text = &.{"summary"}, .usage = .{ .input = 300 } },
            .{ .text = &.{"second"} },
        }, options);
        defer harness.deinit();

        try harness.run("one");
        try testing.expectEqual(1, counter.starts.load(.seq_cst));
        try testing.expectEqual(1, counter.ends.load(.seq_cst));

        try harness.run("two");
        try testing.expect(hasCompaction(&harness));
        try testing.expectEqual(3, harness.script.requests.items.len);
        try testing.expectEqual(2, counter.starts.load(.seq_cst));
        try testing.expectEqual(2, counter.ends.load(.seq_cst));
        const summary_req = harness.request(1);
        for (summary_req.messages) |message| try testing.expect(message != .event);
    }
}

test "calls in one reply run in order and each gets its own result" {
    var seeds: helpers.Sim.Seeds = .selected;
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = sim.io(0);
        var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        var dir = try tools.TestDir.init(io);
        defer dir.deinit();
        const path = try dir.path("out.txt");
        const first = try std.json.Stringify.valueAlloc(arena, .{ .path = path, .content = "first" }, .{});
        const second = try std.json.Stringify.valueAlloc(arena, .{ .path = path, .content = "second!" }, .{});

        var harness: Harness = undefined;
        var options = testOptions(&.{});
        options.registry = &dir.registry;
        try harness.initOptions(io, &.{
            .{
                .text = &.{"writing"},
                .calls = &.{ toolCall("call-a", "write", first), toolCall("call-b", "write", second) },
                .finish = .tool_calls,
            },
            .{ .text = &.{"done"} },
        }, options);
        defer harness.deinit();

        try harness.run("go");

        try testing.expectEqualStrings("second!", try dir.read("out.txt"));
        try expectMessages(&.{
            .{ .user = .{ .text = "go" } },
            .{
                .assistant = .{
                    .text = "writing",
                    .tool_calls = &.{ toolCall("call-a", "write", first), toolCall("call-b", "write", second) },
                },
            },
            .{ .tool_result = .{ .call_id = "call-a", .text = try arena.print("wrote 5 bytes to {s}", .{path}) } },
            .{ .tool_result = .{ .call_id = "call-b", .text = try arena.print("wrote 7 bytes to {s}", .{path}) } },
        }, harness.request(1).messages);
    }
}

/// The text of the result of `call_id` in `messages`.
fn resultText(messages: []const Message, call_id: []const u8) []const u8 {
    for (messages) |message| switch (message) {
        .tool_result => |result| if (std.mem.eql(u8, result.call_id, call_id)) return result.text,
        else => {},
    };
    return "";
}

test "a result tells the model which files that it read changed or are gone since it read them" {
    const io = testing.io;
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var dir = try tools.TestDir.init(io);
    defer dir.deinit();
    var paths: [4][]const u8 = undefined;
    var reads: [4]ToolCall = undefined;
    for (&paths, &reads, [_][]const u8{
        "a.txt",
        "b.txt",
        "c.txt",
        "d.txt",
    }, [_][]const u8{ "r1", "r2", "r3", "r4" }) |*path, *call, name, id| {
        path.* = try dir.write(name, "old\n");
        call.* = toolCall(id, "read", try std.json.Stringify.valueAlloc(arena, .{ .path = path.* }, .{}));
    }
    const edit = try std.json.Stringify.valueAlloc(
        arena,
        .{ .path = paths[3], .edits = &.{.{ .old = "old", .new = "new" }} },
        .{},
    );
    const change = try std.json.Stringify.valueAlloc(
        arena,
        .{ .command = "echo more >> a.txt; rm c.txt", .timeout = 10, .cwd = dir.root },
        .{},
    );
    const nothing = try std.json.Stringify.valueAlloc(
        arena,
        .{ .command = "echo more >> a.txt", .timeout = 10, .cwd = dir.root },
        .{},
    );

    var harness: Harness = undefined;
    var options = testOptions(&.{});
    options.registry = &dir.registry;
    try harness.initOptions(io, &.{
        .{ .calls = &reads, .finish = .tool_calls },
        .{ .calls = &.{ toolCall("e", "edit", edit), toolCall("b1", "bash", change) }, .finish = .tool_calls },
        .{ .calls = &.{toolCall("b2", "bash", nothing)}, .finish = .tool_calls },
        .{ .text = &.{"done"} },
    }, options);
    defer harness.deinit();

    try harness.run("go");

    const messages = harness.request(3).messages;
    try testing.expectStringEndsWith(
        resultText(messages, "b1"),
        try arena.print(
            "\n\n[2 files you read changed since you read them: {s}, {s}. Read them again before you edit them.]",
            .{ paths[0], paths[2] },
        ),
    );

    for ([_][]const u8{ "r1", "r2", "r3", "r4", "e", "b2" }) |id| {
        try testing.expect(std.mem.find(u8, resultText(messages, id), "changed since") == null);
    }

    for (harness.log.events.items) |event| {
        if (event == .tool_result) try testing.expect(
            event.tool_result.body.len == 0 or
                std.mem.find(u8, event.tool_result.body[0].bundle.plain() orelse "", "changed since") == null,
        );
    }
}

test "the reply of a child agent tells the parent which files that it read the child agent changed" {
    var seeds: helpers.Sim.Seeds = .selected;
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = sim.io(0);
        var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        var dir = try tools.TestDir.init(io);
        defer dir.deinit();
        const path = try dir.write("a.txt", "old\n");
        const read = try std.json.Stringify.valueAlloc(arena, .{ .path = path }, .{});
        const edit = try std.json.Stringify.valueAlloc(
            arena,
            .{ .path = path, .edits = &.{.{ .old = "old", .new = "new" }} },
            .{},
        );
        var kinds: tools.agent.Agents = .{};
        const registry = try agentRegistry(arena, &kinds);
        var options = testOptions(&.{});
        options.registry = &registry;
        var harness: Harness = undefined;
        try harness.initOptions(io, &.{
            .{
                .calls = &.{
                    toolCall("r", "read", read),
                    toolCall("a", "agent__spawn", "{\"title\":\"d\",\"prompt\":\"p\"}"),
                },
                .finish = .tool_calls,
                .prompt = "go",
            },
            .{ .text = &.{"waiting"}, .prompt = "go" },
            .{ .calls = &.{toolCall("e", "edit", edit)}, .finish = .tool_calls, .prompt = "p" },
            .{ .text = &.{"edited"}, .hold = true, .prompt = "p" },
            .{ .text = &.{"done"}, .prompt = "go" },
        }, options);
        defer harness.deinit();
        kinds.spawner = harness.core.spawner();

        try harness.runAndWake("go");

        const edited = resultText(harness.script.answered(3).?.messages, "e");
        try testing.expect(std.mem.find(u8, edited, "changed since") == null);
        const back = harness.script.answered(4).?.messages;
        try testing.expectEqualStrings(
            try arena.print(
                "agent 1 finished\n\nedited\n\n" ++
                    "[1 file you read changed since you read it: {s}. Read it again before you edit it.]",
                .{path},
            ),
            back[back.len - 1].event.text,
        );
    }
}

fn reachTool(_: *const tools.Tool, ctx: tools.Context, arena: std.mem.Allocator, _: []const u8) tools.Result {
    const available = ctx.tools.?;
    const echo = if (available.find("echo") != null) "yes" else "no";
    const core = if (available.find("agent__spawn") != null) "yes" else "no";
    return tools.plainResult(arena, arena.print("echo {s}, agent {s}", .{ echo, core }) catch "", false);
}

/// A registry with `echo`, `reach` and the agent tools of `kinds`, whose
/// one agent has the system prompt "sub system".
fn agentRegistry(arena: std.mem.Allocator, kinds: *tools.agent.Agents) !Registry {
    var builder: Registry.Builder = try .init(arena);
    try builder.register(
        .{ .name = "echo", .description = "Echoes.", .parameters_json = "{\"type\":\"object\"}", .execute = echoTool },
    );
    try builder.register(
        .{
            .name = "reach",
            .description = "Reaches.",
            .parameters_json = "{\"type\":\"object\"}",
            .execute = reachTool,
        },
    );
    try builder.register(kinds.tool());
    try builder.register(kinds.messageTool());
    try builder.register(kinds.interruptTool());
    var default = agents.default;
    default.prompt = "sub system";
    kinds.definitions = try arena.dupe(agents.Definition, &.{default});
    return builder.registry();
}

test "agent__spawn errors return at once and start no agent" {
    var seeds: helpers.Sim.Seeds = .selected;
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = sim.io(0);
        var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        var kinds: tools.agent.Agents = .{};
        const registry = try agentRegistry(arena, &kinds);
        kinds.definitions = try arena.dupe(agents.Definition, &.{
            agents.default,
            .{ .name = "far", .description = "Far.", .model = "nowhere/none" },
        });
        var options = testOptions(&.{});
        options.registry = &registry;
        var harness: Harness = undefined;
        try harness.initOptions(io, &.{
            .{
                .calls = &.{
                    toolCall("a", "agent__spawn", "{\"title\":\"d\",\"prompt\":\"p\",\"agent\":\"nope\"}"),
                    toolCall("b", "agent__spawn", "{\"title\":\"d\",\"prompt\":\"p\",\"agent\":\"far\"}"),
                },
                .finish = .tool_calls,
                .prompt = "go",
            },
            .{ .text = &.{"done"}, .prompt = "go" },
        }, options);
        defer harness.deinit();
        kinds.spawner = harness.core.spawner();

        try harness.run("go");

        try expectMessages(&.{
            .{ .tool_result = .{ .call_id = "a", .text = "there is no agent named nope" } },
            .{
                .tool_result = .{
                    .call_id = "b",
                    .text = "not run: the model nowhere/none of the agent far is not available",
                },
            },
        }, harness.script.answered(1).?.messages[2..]);
        try testing.expect(try failedCall(&harness.log, "a"));
        try testing.expect(try failedCall(&harness.log, "b"));
        try testing.expectEqual(0, harness.log.count(.agent_start));
        try testing.expectEqual(0, harness.log.count(.job_start));
    }
}

test "a child agent at the depth limit runs in a fresh context without agent__spawn" {
    var seeds: helpers.Sim.Seeds = .selected;
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = sim.io(0);
        var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        var kinds: tools.agent.Agents = .{};
        const registry = try agentRegistry(arena, &kinds);
        var options = testOptions(&.{});
        options.registry = &registry;
        options.limits = .{ .depth = 1 };
        var harness: Harness = undefined;
        try harness.initOptions(io, &.{
            .{
                .calls = &.{toolCall("call-1", "agent__spawn", "{\"title\":\"look\",\"prompt\":\"find x\"}")},
                .finish = .tool_calls,
                .prompt = "go",
            },
            .{ .text = &.{"waiting"}, .prompt = "go" },
            .{
                .text = &.{"let me see"},
                .calls = &.{
                    toolCall("sub-1", "reach", "{}"),
                    toolCall("sub-2", "agent__spawn", "{\"title\":\"d\",\"prompt\":\"p\"}"),
                },
                .finish = .tool_calls,
                .prompt = "find x",
            },
            .{ .text = &.{"x is here"}, .hold = true, .prompt = "find x" },
            .{ .text = &.{"done"}, .prompt = "go" },
        }, options);
        defer harness.deinit();
        kinds.spawner = harness.core.spawner();

        try harness.runAndWake("go");

        const task = tools.agent.preamble ++ "\n\nfind x";
        const sub = harness.script.answered(2).?;
        try testing.expectStringStartsWith(sub.system, "<section name=\"jig\">\nsub system\n");
        try expectMessages(&.{.{ .user = .{ .text = task, .from = "s" } }}, sub.messages);
        try testing.expect(!hasTool(sub.tools, "agent__spawn"));
        try testing.expect(hasTool(sub.tools, "agent__message"));
        try testing.expect(hasTool(sub.tools, "agent__interrupt"));
        try expectMessages(&.{
            .{ .user = .{ .text = task, .from = "s" } },
            .{
                .assistant = .{
                    .text = "let me see",
                    .tool_calls = &.{
                        toolCall("sub-1", "reach", "{}"),
                        toolCall("sub-2", "agent__spawn", "{\"title\":\"d\",\"prompt\":\"p\"}"),
                    },
                },
            },
            .{ .tool_result = .{ .call_id = "sub-1", .text = "echo yes, agent no" } },
            .{ .tool_result = .{ .call_id = "sub-2", .text = "not run: this agent cannot use the tool" } },
        }, harness.script.answered(3).?.messages);
        const back = harness.script.answered(4).?.messages;
        try testing.expectEqualStrings("agent 1 finished\n\nx is here", back[back.len - 1].event.text);
    }
}

test "the root agent has the prompt and tools of the default agent" {
    var seeds: helpers.Sim.Seeds = .selected;
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = sim.io(0);
        var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        var kinds: tools.agent.Agents = .{};
        const registry = try agentRegistry(arena, &kinds);
        var root = agents.default;
        root.prompt = "root system";
        root.tools = &.{"echo"};
        kinds.definitions = &.{root};
        var options = testOptions(&.{});
        options.registry = &registry;
        options.agents = &kinds;
        var harness: Harness = undefined;
        try harness.initOptions(io, &.{.{ .text = &.{"done"} }}, options);
        defer harness.deinit();

        try harness.run("go");

        const request = harness.request(0);
        try testing.expectStringStartsWith(request.system, "<section name=\"jig\">\nroot system\n");
        try testing.expectEqual(1, request.tools.len);
        try testing.expectEqualStrings("echo", request.tools[0]);
    }
}

test "an agent with no model of its own runs on its parent's model and level" {
    var seeds: helpers.Sim.Seeds = .selected;
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = sim.io(0);
        var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        var kinds: tools.agent.Agents = .{};
        const registry = try agentRegistry(arena, &kinds);
        kinds.definitions = &.{
            agents.default,
            .{ .name = "scout", .description = "Looks.", .model = "fake/narrow", .thinking = .low },
        };
        var options = testOptions(&.{});
        options.registry = &registry;
        options.models = &choices;
        options.level = .high;
        var harness: Harness = undefined;
        try harness.initOptions(io, &.{
            .{
                .calls = &.{
                    toolCall("call-1", "agent__spawn", "{\"title\":\"d\",\"prompt\":\"scout\",\"agent\":\"scout\"}"),
                },
                .finish = .tool_calls,
                .prompt = "go",
            },
            .{ .text = &.{"waiting"}, .prompt = "go" },
            .{
                .calls = &.{toolCall("sub-1", "agent__spawn", "{\"title\":\"d\",\"prompt\":\"deep\"}")},
                .finish = .tool_calls,
                .prompt = "scout",
            },
            .{ .text = &.{"waiting"}, .prompt = "scout" },
            .{ .text = &.{"deep"}, .hold = true, .prompt = "deep" },
            .{ .text = &.{"middle"}, .prompt = "scout" },
            .{ .text = &.{"done"}, .prompt = "go" },
            .{
                .calls = &.{toolCall("call-2", "agent__spawn", "{\"title\":\"d\",\"prompt\":\"plain\"}")},
                .finish = .tool_calls,
                .prompt = "go",
            },
            .{ .text = &.{"waiting"}, .prompt = "go" },
            .{ .text = &.{"plain"}, .hold = true, .prompt = "plain" },
            .{ .text = &.{"done"}, .prompt = "go" },
        }, options);
        defer harness.deinit();
        kinds.spawner = harness.core.spawner();

        try harness.run("go");
        try harness.script.waitForCount(5);
        try testing.expectEqualStrings("fake/narrow", harness.core.current("s/1").model);
        try testing.expectEqual(protocol.Level.low, harness.core.current("s/1").level);
        try testing.expectEqualStrings("fake/narrow", harness.core.current("s/2").model);
        try testing.expect(!std.mem.eql(u8, "fake/narrow", harness.core.current("").model));
        harness.script.release();
        try harness.log.waitForRunEnds(harness.log.runEnds() + 1);
        harness.script.released.reset();
        try testing.expectEqualStrings("narrow", harness.script.answered(2).?.model);
        try testing.expectEqualStrings("narrow", harness.script.answered(4).?.model);
        try testing.expectEqual(protocol.Level.low, harness.script.answered(4).?.level);

        _ = try harness.setModel("plain");
        try harness.runAndWake("again");
        try testing.expectEqualStrings("plain", harness.script.answered(7).?.model);
        try testing.expectEqualStrings("plain", harness.script.answered(9).?.model);
    }
}

test "a choice for a child agent changes only that child agent's model" {
    var seeds: helpers.Sim.Seeds = .selected;
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = sim.io(0);
        var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const Pick = struct {
            var core: *Core = undefined;
            fn execute(_: *const tools.Tool, _: tools.Context, _: std.mem.Allocator, _: []const u8) tools.Result {
                core.choose("s/1", "plain", null) catch unreachable;
                return .{ .text = "picked" };
            }
        };
        var kinds: tools.agent.Agents = .{};
        var builder: Registry.Builder = try .init(arena);
        try builder.register(
            .{
                .name = "pick",
                .description = "Picks.",
                .parameters_json = "{\"type\":\"object\"}",
                .execute = Pick.execute,
            },
        );
        try builder.register(kinds.tool());
        const registry = builder.registry();
        kinds.definitions = &.{agents.default};
        var options = testOptions(&.{});
        options.registry = &registry;
        options.models = &choices;
        var harness: Harness = undefined;
        try harness.initOptions(io, &.{
            .{
                .calls = &.{toolCall("call-1", "agent__spawn", "{\"title\":\"d\",\"prompt\":\"p\"}")},
                .finish = .tool_calls,
                .prompt = "go",
            },
            .{ .text = &.{"waiting"}, .prompt = "go" },
            .{ .calls = &.{toolCall("sub-1", "pick", "{}")}, .finish = .tool_calls, .prompt = "p" },
            .{ .text = &.{"sub done"}, .hold = true, .prompt = "p" },
            .{ .text = &.{"done"}, .prompt = "go" },
        }, options);
        defer harness.deinit();
        kinds.spawner = harness.core.spawner();
        Pick.core = harness.core;

        try harness.runAndWake("go");
        try testing.expectEqualStrings("wide", harness.script.answered(2).?.model);
        try testing.expectEqualStrings("plain", harness.script.answered(3).?.model);
        try testing.expectEqualStrings("wide", harness.script.answered(4).?.model);
    }
}

test "a prompt to a running child agent waits in its queue and runs after its turn" {
    var seeds: helpers.Sim.Seeds = .selected;
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = sim.io(0);
        var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        var kinds: tools.agent.Agents = .{};
        const registry = try agentRegistry(arena, &kinds);
        var options = testOptions(&.{});
        options.registry = &registry;
        var sub: EventLog = .{ .io = io };
        defer sub.deinit();
        var harness: Harness = undefined;
        try harness.initOptions(io, &.{
            .{
                .calls = &.{toolCall("call-1", "agent__spawn", "{\"title\":\"d\",\"prompt\":\"p\"}")},
                .finish = .tool_calls,
                .prompt = "go",
            },
            .{ .text = &.{"waiting"}, .prompt = "go" },
            .{ .text = &.{"first"}, .hold = true, .prompt = "p" },
            .{ .text = &.{"second"}, .prompt = "p" },
            .{ .text = &.{"done"}, .prompt = "go" },
        }, options);
        defer harness.deinit();
        kinds.spawner = harness.core.spawner();

        const id = try arena.print("{s}/1", .{harness.core.id});
        try harness.run("go");
        try harness.sendFrom(sub.deliveries(), .{ .subscribe = .{ .agent = try testing.allocator.dupe(u8, id) } });
        try harness.sendFrom(sub.deliveries(), .{ .replay = .{ .agent = try testing.allocator.dupe(u8, id) } });
        try sub.waitFor(.replay_end, 1);

        const prompt: Request.Method = .{ .send_prompt = .{
            .agent = try testing.allocator.dupe(u8, id),
            .text = try testing.allocator.dupe(u8, "more"),
        } };
        try testing.expectEqual(.ok, try harness.roundTrip(prompt));
        try sub.waitFor(.queued_prompt, 1);
        harness.script.release();
        try harness.log.waitForRunEnds(harness.log.runEnds() + 1);

        const messages = harness.script.answered(3).?.messages;
        try testing.expectEqualStrings("more", messages[messages.len - 1].user.text);
        try sub.waitFor(.prompt_start, 1);
        try testing.expectEqual(1, harness.log.count(.prompt_start));
    }
}

test "a child agent stays quiescent in the tree, and a user prompt runs it with its history and wakes no agent" {
    var seeds: helpers.Sim.Seeds = .selected;
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = sim.io(0);
        const kept = try promptQuiescentChild(io, .never);
        defer kept.deinit();
        const unloaded = try promptQuiescentChild(io, .immediately);
        defer unloaded.deinit();
        try testing.expect(!kept.was_unloaded);
        try testing.expect(unloaded.was_unloaded);
        try testing.expectEqualSlices(Tag, kept.replay, unloaded.replay);
        try testing.expectEqual(kept.request.len, unloaded.request.len);
        for (kept.request, unloaded.request) |a, b| try testing.expectEqualStrings(a, b);
        for ([_]PromptedChild{ kept, unloaded }) |child| {
            try testing.expectEqual(1, child.subscriber_replays);
            try testing.expectEqualStrings("firstsecond", child.subscriber_text);
            try testing.expectEqualStrings("second", child.late_subscriber_text);
        }
    }
}

const PromptedChild = struct {
    arena: std.heap.ArenaAllocator,
    was_unloaded: bool,
    request: []const []const u8,
    replay: []const Tag,
    subscriber_replays: usize = 0,
    subscriber_text: []const u8 = "",
    late_subscriber_text: []const u8 = "",

    fn deinit(self: PromptedChild) void {
        self.arena.deinit();
    }
};

fn promptQuiescentChild(io: std.Io, unload: Core.Unload) !PromptedChild {
    var result: PromptedChild = .{
        .arena = .init(testing.allocator),
        .was_unloaded = false,
        .request = &.{},
        .replay = &.{},
    };
    errdefer result.arena.deinit();
    const arena = result.arena.allocator();
    var tmp = try helpers.TempDir.init(io);
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "sessions");
    const sessions_dir = try tmp.dir.openDir(io, "sessions", .{ .iterate = true });
    defer sessions_dir.close(io);
    var jobs: Jobs = .init(testing.allocator, io);
    defer jobs.deinit();
    var kinds: tools.agent.Agents = .{};
    const registry = try agentRegistry(arena, &kinds);
    var options = testOptions(&.{});
    options.registry = &registry;
    options.session_id = "20260102T030405-0123abcd";
    options.session_dir = sessions_dir;
    options.jobs = &jobs;
    options.unload_quiescent = unload;
    var later: EventLog = .{ .io = io };
    defer later.deinit();
    var sub: EventLog = .{ .io = io };
    defer sub.deinit();
    var late: EventLog = .{ .io = io };
    defer late.deinit();
    var harness: Harness = undefined;
    try harness.initOptions(io, &.{
        .{
            .calls = &.{toolCall("call-1", "agent__spawn", "{\"title\":\"d\",\"prompt\":\"p\"}")},
            .finish = .tool_calls,
            .prompt = "go",
        },
        .{ .text = &.{"started"}, .prompt = "go" },
        .{ .text = &.{"first"}, .hold = true, .prompt = "p" },
        .{ .text = &.{"noted"}, .prompt = "go" },
        .{ .text = &.{"second"}, .prompt = "p" },
    }, options);
    defer harness.deinit();
    harness.log.skip = helpers.isActionState;
    kinds.spawner = harness.core.spawner();

    try harness.submit("go");
    try harness.log.waitForRunEnds(1);
    const id = try arena.print("{s}/1", .{harness.core.id});
    try harness.sendFrom(sub.deliveries(), .{ .subscribe = .{ .agent = try testing.allocator.dupe(u8, id) } });
    try harness.sendFrom(sub.deliveries(), .{ .replay = .{ .agent = try testing.allocator.dupe(u8, id) } });
    try sub.waitFor(.replay_end, 1);
    harness.script.release();
    try harness.log.waitForRunEnds(2);
    try harness.waitQuiescent(id);
    try harness.waitQuiescent(harness.core.id);
    result.was_unloaded = try harness.waitUnloaded(id, unload == .immediately);
    try testing.expect(harness.core.canRun(id, actions.compact.name));
    try harness.sendFrom(late.deliveries(), .{ .subscribe = .{ .agent = try testing.allocator.dupe(u8, id) } });

    const prompt: Request.Method = .{ .send_prompt = .{
        .agent = try testing.allocator.dupe(u8, id),
        .text = try testing.allocator.dupe(u8, "again"),
    } };
    try testing.expectEqual(.ok, try harness.roundTrip(prompt));
    try harness.script.waitForCount(5);
    try harness.waitQuiescent(id);
    try harness.waitIdle(harness.core.id);
    try sub.waitForRunEndsOf(id, 2);
    try late.waitForRunEndsOf(id, 2);
    result.subscriber_replays = sub.count(.replay_start) + late.count(.replay_start);
    result.subscriber_text = try liveText(arena, &sub);
    result.late_subscriber_text = try liveText(arena, &late);
    try testing.expectEqual(5, harness.script.count());

    const sub_messages = harness.script.answered(4).?.messages;
    try testing.expectEqualStrings("first", sub_messages[sub_messages.len - 2].assistant.text);
    try testing.expectEqualStrings("again", sub_messages[sub_messages.len - 1].user.text);
    const request = try arena.alloc([]const u8, sub_messages.len);
    for (sub_messages, request) |message, *line| line.* = switch (message) {
        .user => |user| try arena.print("user {s}", .{user.text}),
        .assistant => |reply| try arena.print("assistant {s}", .{reply.text}),
        else => @tagName(message),
    };
    result.request = request;

    try harness.sendFrom(later.deliveries(), .{ .replay = .{ .agent = try testing.allocator.dupe(u8, id) } });
    try later.waitFor(.replay_end, 1);
    result.replay = try later.tags(arena);
    return result;
}

fn liveText(arena: std.mem.Allocator, log: *EventLog) ![]const u8 {
    var text: std.ArrayList(u8) = .empty;
    for (log.events.items) |event| if (event == .text_delta) try text.appendSlice(arena, event.text_delta);
    return text.items;
}

test "a prompt to a quiescent grandchild while its parent finishes runs the grandchild" {
    var seeds: helpers.Sim.Seeds = .selected;
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = sim.io(0);
        var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        var tmp = try helpers.TempDir.init(io);
        defer tmp.cleanup();
        try tmp.dir.createDirPath(io, "sessions");
        const sessions_dir = try tmp.dir.openDir(io, "sessions", .{ .iterate = true });
        defer sessions_dir.close(io);
        var jobs: Jobs = .init(testing.allocator, io);
        defer jobs.deinit();
        var kinds: tools.agent.Agents = .{};
        const registry = try agentRegistry(arena, &kinds);
        var options = testOptions(&.{});
        options.registry = &registry;
        options.session_id = "20260102T030405-0123abce";
        options.session_dir = sessions_dir;
        options.jobs = &jobs;
        var parent_finish: std.Io.Event = .unset;
        var harness: Harness = undefined;
        try harness.initOptions(io, &.{
            .{
                .calls = &.{toolCall("c1", "agent__spawn", "{\"title\":\"p\",\"prompt\":\"parent\"}")},
                .finish = .tool_calls,
                .prompt = "go",
            },
            .{ .text = &.{"root waiting"}, .prompt = "go" },
            .{
                .calls = &.{toolCall("c2", "agent__spawn", "{\"title\":\"g\",\"prompt\":\"grand\"}")},
                .finish = .tool_calls,
                .prompt = "parent",
            },
            .{ .text = &.{"parent waiting"}, .prompt = "parent" },
            .{ .text = &.{"grand first"}, .hold = true, .prompt = "grand" },
            .{ .gate = &parent_finish, .text = &.{"parent finishing"}, .prompt = "parent" },
            .{ .text = &.{"grand second"}, .prompt = "grand" },
            .{ .text = &.{"root done"}, .prompt = "go" },
        }, options);
        defer {
            parent_finish.set(io);
            harness.deinit();
        }
        harness.log.skip = helpers.isActionState;
        kinds.spawner = harness.core.spawner();

        try harness.submit("go");
        try harness.script.waitForCount(5);
        try harness.waitIdle(try arena.print("{s}/1", .{harness.core.id}));
        harness.script.release();
        const grandchild_id = try arena.print("{s}/2", .{harness.core.id});
        try harness.waitQuiescent(grandchild_id);
        try harness.script.waitForCount(6);

        parent_finish.set(io);
        const outcome = try harness.roundTrip(.{ .send_prompt = .{
            .agent = try testing.allocator.dupe(u8, grandchild_id),
            .text = try testing.allocator.dupe(u8, "follow up"),
        } });
        try testing.expectEqual(.ok, outcome);
        try harness.log.waitForRunEnds(2);
        try harness.script.waitForCount(8);
    }
}

test "a core notice goes to every subscriber, attached or not, and to no UI without a subscription" {
    var seeds: helpers.Sim.Seeds = .selected;
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = sim.io(0);
        var harness: Harness = undefined;
        try harness.init(io, &.{});
        defer harness.deinit();
        var watcher: EventLog = .{ .io = io, .skip = helpers.isState };
        defer watcher.deinit();
        var idle: EventLog = .{ .io = io, .skip = helpers.isState };
        defer idle.deinit();
        try harness.subscribeFrom(watcher.deliveries());
        try watcher.waitFor(.replay_end, 1);
        try testing.expectEqual(.ok, try harness.roundTripOn(&idle, .{ .attach = .{} }));

        harness.log.collect();
        const seen = harness.log.count(.notice);
        harness.core.sendNotice(.info, "hello");
        try watcher.waitFor(.notice, 1);
        try harness.log.waitFor(.notice, seen + 1);
        for (watcher.events.items) |event| if (event == .notice) try testing.expectEqual(0, event.notice.agents.len);
        try testing.expectEqual(.ok, try harness.roundTripOn(&idle, .{ .status = .{} }));
        try testing.expectEqual(0, idle.count(.notice));
    }
}

test "a connection subscribed to two agents gets both transcripts, each tagged with its agent" {
    var seeds: helpers.Sim.Seeds = .selected;
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = sim.io(0);
        var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        var kinds: tools.agent.Agents = .{};
        const registry = try agentRegistry(arena, &kinds);
        var options = testOptions(&.{});
        options.registry = &registry;
        var gate: std.Io.Event = .unset;
        var harness: Harness = undefined;
        try harness.initOptions(io, &.{
            .{
                .calls = &.{toolCall("call-1", "agent__spawn", "{\"title\":\"d\",\"prompt\":\"p\"}")},
                .finish = .tool_calls,
                .prompt = "go",
            },
            .{ .text = &.{"waiting"}, .prompt = "go" },
            .{ .text = &.{"first"}, .gate = &gate, .prompt = "p" },
            .{ .text = &.{"done"}, .prompt = "go" },
        }, options);
        defer harness.deinit();
        defer gate.set(io);
        kinds.spawner = harness.core.spawner();

        try harness.run("go");
        const root = harness.core.id;
        const child = try arena.print("{s}/1", .{root});
        const replays = harness.log.count(.replay_end);
        try testing.expectEqual(.ok, try harness.roundTrip(.{ .subscribe = .{
            .agent = try testing.allocator.dupe(u8, child),
        } }));
        try testing.expectEqual(
            .ok,
            try harness.roundTrip(.{ .replay = .{ .agent = try testing.allocator.dupe(u8, child) } }),
        );
        try harness.log.waitFor(.replay_end, replays + 1);
        const deltas = harness.log.count(.text_delta);
        gate.set(io);
        try harness.log.waitFor(.text_delta, deltas + 2);

        var first: ?[]const u8 = null;
        var done: ?[]const u8 = null;
        for (harness.log.events.items, harness.log.agents.items) |event, agent| switch (event) {
            .replay_end => try testing.expectEqualStrings(child, agent.?),
            .text_delta => |text| {
                if (std.mem.eql(u8, text, "first")) first = agent.?;
                if (std.mem.eql(u8, text, "done")) done = agent.?;
            },
            else => {},
        };
        try testing.expectEqualStrings(child, first.?);
        try testing.expectEqualStrings(root, done.?);
    }
}

test "a subscriber to a child agent gets the child agent's start, run state and selection, and no other agent's" {
    var seeds: helpers.Sim.Seeds = .selected;
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = sim.io(0);
        var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        var kinds: tools.agent.Agents = .{};
        const registry = try agentRegistry(arena, &kinds);
        var options = testOptions(&.{});
        options.registry = &registry;
        var sub: EventLog = .{ .io = io };
        defer sub.deinit();
        var harness: Harness = undefined;
        try harness.initOptions(io, &.{
            .{
                .calls = &.{toolCall("call-1", "agent__spawn", "{\"title\":\"d\",\"prompt\":\"p\"}")},
                .finish = .tool_calls,
                .prompt = "go",
            },
            .{ .text = &.{"waiting"}, .prompt = "go" },
            .{ .text = &.{"first"}, .hold = true, .prompt = "p" },
            .{ .text = &.{"done"}, .prompt = "go" },
        }, options);
        defer harness.deinit();
        kinds.spawner = harness.core.spawner();

        try harness.run("go");
        const id = try arena.print("{s}/1", .{harness.core.id});
        try harness.sendFrom(sub.deliveries(), .{ .subscribe = .{ .agent = try testing.allocator.dupe(u8, id) } });
        try sub.waitFor(.actions, 1);
        try testing.expectEqual(.running, sub.lastState(id));
        try testing.expectEqual(null, sub.lastState(harness.core.id));
        try testing.expectEqual(1, sub.count(.agent_start));
        for (sub.events.items) |event| if (event == .agent_start) {
            try testing.expectEqualStrings(id, event.agent_start.agent.id);
        };
        const activity = for (sub.events.items) |event| switch (event) {
            .agent_start, .agent_update => |snapshot| if (std.mem.eql(u8, snapshot.agent.id, id)) {
                if (snapshot.state.activity) |activity| break activity;
            },
            else => {},
        } else return error.TestUnexpectedResult;
        try testing.expectEqualStrings("Working", activity.text);
        const selected = for (sub.events.items) |event| switch (event) {
            .selection => |selection| break selection,
            else => {},
        } else return error.TestUnexpectedResult;
        try testing.expectEqualStrings(id, selected.agent);

        harness.script.release();
        try harness.log.waitForRunEnds(harness.log.runEnds() + 1);
        try sub.waitForRunEnds(1);
    }
}

test "an agent's notice reaches each connection subscribed to that agent once" {
    var seeds: helpers.Sim.Seeds = .selected;
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = sim.io(0);
        var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        var kinds: tools.agent.Agents = .{};
        const registry = try agentRegistry(arena, &kinds);
        var options = testOptions(&.{});
        options.registry = &registry;
        var sub: EventLog = .{ .io = io };
        defer sub.deinit();
        var root_only: EventLog = .{ .io = io, .skip = helpers.isState };
        defer root_only.deinit();
        var harness: Harness = undefined;
        try harness.initOptions(io, &.{
            .{
                .calls = &.{toolCall("call-1", "agent__spawn", "{\"title\":\"d\",\"prompt\":\"p\"}")},
                .finish = .tool_calls,
                .prompt = "go",
            },
            .{ .text = &.{"waiting"}, .prompt = "go" },
            .{ .text = &.{"first"}, .hold = true, .prompt = "p" },
            .{ .text = &.{"done"}, .prompt = "go" },
        }, options);
        defer harness.deinit();
        kinds.spawner = harness.core.spawner();

        try harness.run("go");
        const id = try arena.print("{s}/1", .{harness.core.id});
        try harness.sendFrom(sub.deliveries(), .{ .subscribe = .{ .agent = try testing.allocator.dupe(u8, id) } });
        try sub.waitFor(.actions, 1);
        try harness.subscribeFrom(root_only.deliveries());
        try root_only.waitFor(.replay_end, 1);
        try testing.expectEqual(.ok, try harness.roundTrip(.{ .subscribe = .{
            .agent = try testing.allocator.dupe(u8, id),
        } }));

        const before = harness.log.count(.notice);
        harness.core.postNotice(id, .info, "careful");
        try sub.waitFor(.notice, 1);
        try harness.log.waitFor(.notice, before + 1);
        harness.script.release();
        try harness.log.waitForRunEnds(harness.log.runEnds() + 1);
        try sub.waitForRunEnds(1);
        try testing.expectEqual(before + 1, harness.log.count(.notice));
        try testing.expectEqual(0, root_only.count(.notice));
    }
}

test "every UI gets each agent's model and level in agent_start and agent_update" {
    var seeds: helpers.Sim.Seeds = .selected;
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = sim.io(0);
        var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        var kinds: tools.agent.Agents = .{};
        const registry = try agentRegistry(arena, &kinds);
        var options = testOptions(&.{});
        options.registry = &registry;
        options.models = &choices;
        options.level = .high;
        var harness: Harness = undefined;
        try harness.initOptions(io, &.{
            .{
                .calls = &.{toolCall("call-1", "agent__spawn", "{\"title\":\"d\",\"prompt\":\"p\"}")},
                .finish = .tool_calls,
                .prompt = "go",
            },
            .{ .text = &.{"waiting"}, .prompt = "go" },
            .{ .text = &.{"first"}, .hold = true, .prompt = "p" },
            .{ .text = &.{"done"}, .prompt = "go" },
        }, options);
        defer harness.deinit();
        kinds.spawner = harness.core.spawner();
        harness.log.skip = null;

        try harness.run("go");
        try harness.log.waitFor(.agent_start, 1);
        const child = try arena.print("{s}/1", .{harness.core.id});
        const started = for (harness.log.events.items) |event| switch (event) {
            .agent_start => |snapshot| if (std.mem.eql(u8, snapshot.agent.id, child)) break snapshot.agent,
            else => {},
        } else return error.TestUnexpectedResult;
        try testing.expectEqualStrings("fake/wide", started.model);
        try testing.expectEqual(.high, started.level);

        try testing.expectEqual(.ok, try harness.roundTrip(.{ .set_model = .{
            .agent = try testing.allocator.dupe(u8, child),
            .model = try testing.allocator.dupe(u8, "narrow"),
        } }));
        harness.log.collect();
        var updated: ?protocol.Agent = null;
        for (harness.log.events.items) |event| switch (event) {
            .agent_update => |snapshot| if (std.mem.eql(u8, snapshot.agent.id, child)) {
                updated = snapshot.agent;
            },
            else => {},
        };
        try testing.expectEqualStrings("fake/narrow", updated.?.model);
        try testing.expectEqual(.medium, updated.?.level);

        harness.script.release();
        try harness.log.waitForRunEnds(2);
    }
}

test "a UI that is not subscribed to a child agent gets its run state" {
    var seeds: helpers.Sim.Seeds = .selected;
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = sim.io(0);
        var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        var kinds: tools.agent.Agents = .{};
        const registry = try agentRegistry(arena, &kinds);
        var options = testOptions(&.{});
        options.registry = &registry;
        var harness: Harness = undefined;
        try harness.initOptions(io, &.{
            .{
                .calls = &.{toolCall("call-1", "agent__spawn", "{\"title\":\"d\",\"prompt\":\"p\"}")},
                .finish = .tool_calls,
                .prompt = "go",
            },
            .{ .text = &.{"waiting"}, .prompt = "go" },
            .{ .text = &.{"first"}, .hold = true, .prompt = "p" },
            .{ .text = &.{"done"}, .prompt = "go" },
        }, options);
        defer harness.deinit();
        kinds.spawner = harness.core.spawner();
        harness.log.skip = helpers.isActionState;

        try harness.run("go");
        const started = for (harness.log.events.items) |event| switch (event) {
            .agent_start => |snapshot| break snapshot.agent,
            else => {},
        } else return error.TestUnexpectedResult;
        try testing.expectEqualStrings("s/1", started.id);
        try harness.log.waitForState("s/1", .running);
        var activities: usize = 1;
        const working = while (true) : (activities += 1) {
            try harness.log.waitFor(.agent_update, activities);
            const found = for (harness.log.events.items) |event| switch (event) {
                .agent_update => |snapshot| if (std.mem.eql(u8, snapshot.agent.id, "s/1")) {
                    if (snapshot.state.activity) |activity| break activity;
                },
                else => {},
            } else continue;
            break found;
        };
        try testing.expectEqualStrings("Working", working.text);

        harness.script.release();
        try harness.log.waitForRunEnds(harness.log.runEnds() + 1);
    }
}

test "a subscriber to a child agent gets its actions, and its interrupt ends the child agent's run" {
    var seeds: helpers.Sim.Seeds = .selected;
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = sim.io(0);
        var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        var kinds: tools.agent.Agents = .{};
        const registry = try agentRegistry(arena, &kinds);
        var options = testOptions(&.{});
        options.registry = &registry;
        var sub: EventLog = .{ .io = io };
        defer sub.deinit();
        var harness: Harness = undefined;
        try harness.initOptions(io, &.{
            .{
                .calls = &.{toolCall("call-1", "agent__spawn", "{\"title\":\"d\",\"prompt\":\"p\"}")},
                .finish = .tool_calls,
                .prompt = "go",
            },
            .{ .text = &.{"waiting"}, .prompt = "go" },
            .{ .text = &.{"first"}, .wait_for_abort = true, .prompt = "p" },
            .{ .text = &.{"done"}, .prompt = "go" },
        }, options);
        defer harness.deinit();
        kinds.spawner = harness.core.spawner();

        try harness.run("go");
        const id = try arena.print("{s}/1", .{harness.core.id});
        try harness.sendFrom(sub.deliveries(), .{ .subscribe = .{ .agent = try testing.allocator.dupe(u8, id) } });
        try sub.waitFor(.actions, 1);
        const offered = for (sub.events.items) |event| switch (event) {
            .actions => |list| break list,
            else => {},
        } else return error.TestUnexpectedResult;
        for (offered) |action| {
            if (std.mem.eql(u8, action.name, actions.interrupt.name)) break;
        } else return error.TestUnexpectedResult;

        try testing.expectEqual(.ok, try harness.roundTrip(.{ .run_action = .{
            .agent = try testing.allocator.dupe(u8, id),
            .name = try testing.allocator.dupe(u8, actions.interrupt.name),
        } }));
        try sub.waitForRunEnds(1);
        try harness.log.waitForRunEnds(harness.log.runEnds() + 1);
        try sub.waitFor(.notice, 1);
        try testing.expectEqual(0, harness.log.count(.notice));
    }
}

test "a child agent's retry discards its streamed text for its subscribers only" {
    var seeds: helpers.Sim.Seeds = .selected;
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = sim.io(0);
        var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        var kinds: tools.agent.Agents = .{};
        const registry = try agentRegistry(arena, &kinds);
        var options = testOptions(&.{});
        options.registry = &registry;
        var gate: std.Io.Event = .unset;
        var sub: EventLog = .{ .io = io };
        defer sub.deinit();
        var harness: Harness = undefined;
        try harness.initOptions(io, &.{
            .{
                .calls = &.{toolCall("call-1", "agent__spawn", "{\"title\":\"d\",\"prompt\":\"p\"}")},
                .finish = .tool_calls,
                .prompt = "go",
            },
            .{ .text = &.{"waiting"}, .prompt = "go" },
            .{ .text = &.{"half"}, .gate = &gate, .fail = error.Http, .retryable = true, .prompt = "p" },
            .{ .text = &.{"whole"}, .prompt = "p" },
            .{ .text = &.{"done"}, .prompt = "go" },
        }, options);
        defer harness.deinit();
        defer gate.set(io);
        kinds.spawner = harness.core.spawner();

        try harness.run("go");
        const id = try arena.print("{s}/1", .{harness.core.id});
        try harness.sendFrom(sub.deliveries(), .{ .subscribe = .{ .agent = try testing.allocator.dupe(u8, id) } });
        try sub.waitFor(.actions, 1);
        gate.set(io);
        try harness.log.waitForRunEnds(harness.log.runEnds() + 1);
        try sub.waitFor(.stream_discard, 1);
        try testing.expectEqualStrings("halfwhole", try sub.text(arena));
        try testing.expectEqual(0, harness.log.count(.stream_discard));
    }
}

test "a child agent with agent__spawn starts a child agent above the depth limit" {
    var seeds: helpers.Sim.Seeds = .selected;
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = sim.io(0);
        var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        var kinds: tools.agent.Agents = .{};
        const registry = try agentRegistry(arena, &kinds);
        var context_cache: FileCache = .{ .gpa = testing.allocator };
        defer context_cache.deinit();
        var skill_cache: FileCache = .{ .gpa = testing.allocator };
        defer skill_cache.deinit();
        const source: system_prompt.Source = .{
            .io = io,
            .context_cache = &context_cache,
            .skill_cache = &skill_cache,
            .agents = "The agents.",
        };
        var options = testOptions(&.{});
        options.registry = &registry;
        options.prompt = &source;
        var harness: Harness = undefined;
        try harness.initOptions(io, &.{
            .{
                .calls = &.{toolCall("call-1", "agent__spawn", "{\"title\":\"outer\",\"prompt\":\"outer\"}")},
                .finish = .tool_calls,
                .prompt = "go",
            },
            .{ .text = &.{"waiting"}, .prompt = "go" },
            .{
                .calls = &.{toolCall("sub-1", "agent__spawn", "{\"title\":\"inner\",\"prompt\":\"inner\"}")},
                .finish = .tool_calls,
                .prompt = "outer",
            },
            .{ .text = &.{"waiting"}, .prompt = "outer" },
            .{ .text = &.{"deep"}, .hold = true, .prompt = "inner" },
            .{ .text = &.{"middle"}, .prompt = "outer" },
            .{ .text = &.{"done"}, .prompt = "go" },
        }, options);
        defer harness.deinit();
        kinds.spawner = harness.core.spawner();

        try harness.run("go");
        try harness.script.waitForCount(5);
        harness.script.release();
        try harness.log.waitForRunEnds(2);
        try testing.expectEqual(7, harness.script.count());
        const outer = harness.script.answered(2).?;
        try testing.expect(hasTool(outer.tools, "agent__spawn"));
        try testing.expect(std.mem.find(u8, outer.system, "# agents") != null);
        const inner = harness.script.answered(4).?;
        try expectMessages(
            &.{.{ .user = .{ .text = tools.agent.preamble ++ "\n\ninner", .from = "s/1" } }},
            inner.messages,
        );
        try testing.expect(!hasTool(inner.tools, "agent__spawn"));
        try testing.expect(std.mem.find(u8, inner.system, "# agents") == null);
        const middle = harness.script.answered(5).?.messages;
        try testing.expectEqualStrings("agent 2 finished\n\ndeep", middle[middle.len - 1].event.text);
        const back = harness.script.answered(6).?.messages;
        try testing.expectEqualStrings("agent 1 finished\n\nmiddle", back[back.len - 1].event.text);
    }
}

test "the system prompt shows the agent namespace description once" {
    var seeds: helpers.Sim.Seeds = .selected;
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = sim.io(0);
        var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        var kinds: tools.agent.Agents = .{};
        const registry = try agentRegistry(arena, &kinds);
        var options = testOptions(&.{});
        options.registry = &registry;
        var harness: Harness = undefined;
        try harness.initOptions(io, &.{.{ .text = &.{"done"} }}, options);
        defer harness.deinit();
        kinds.spawner = harness.core.spawner();

        try harness.run("go");

        const system = harness.script.answered(0).?.system;
        try testing.expectEqual(1, std.mem.count(u8, system, "Agents form a tree."));
    }
}

test "jig.limits.depth 0 leaves out every agent tool" {
    var seeds: helpers.Sim.Seeds = .selected;
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = sim.io(0);
        var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        var kinds: tools.agent.Agents = .{};
        const registry = try agentRegistry(arena, &kinds);
        var options = testOptions(&.{});
        options.registry = &registry;
        options.limits = .{ .depth = 0 };
        var harness: Harness = undefined;
        try harness.initOptions(io, &.{.{ .text = &.{"done"} }}, options);
        defer harness.deinit();
        kinds.spawner = harness.core.spawner();

        try harness.run("go");
        try testing.expect(hasTool(harness.request(0).tools, "echo"));
        try testing.expect(!hasTool(harness.request(0).tools, "agent__spawn"));
        try testing.expect(!hasTool(harness.request(0).tools, "agent__message"));
        try testing.expect(!hasTool(harness.request(0).tools, "agent__interrupt"));
    }
}

test "jig.limits.agents caps active child agents and jig.limits.jobs caps concurrent jobs" {
    var seeds: helpers.Sim.Seeds = .selected;
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = sim.io(0);
        var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        var kinds: tools.agent.Agents = .{};
        const registry = try agentRegistry(arena, &kinds);

        {
            var gate1: std.Io.Event = .unset;
            var gate2: std.Io.Event = .unset;
            var options = testOptions(&.{});
            options.registry = &registry;
            options.limits = .{ .depth = 2, .agents = 1, .jobs = 64 };
            var harness: Harness = undefined;
            try harness.initOptions(io, &.{
                .{ .text = &.{"c1"}, .gate = &gate1, .prompt = "p1" },
                .{ .text = &.{"c1-more"}, .prompt = "more" },
                .{ .text = &.{"root"} },
                .{ .text = &.{"c2"}, .gate = &gate2, .prompt = "p2" },
                .{ .text = &.{"root"} },
                .{ .text = &.{"c1-again"}, .prompt = "wake" },
                .{ .text = &.{"root"} },
            }, options);
            defer harness.deinit();
            defer gate1.set(io);
            defer gate2.set(io);
            kinds.spawner = harness.core.spawner();

            const first = harness.core.spawnFrom(arena, harness.core.id, "one", null, "p1", null);
            try testing.expectEqual(@as(u32, 1), first.ok.number);

            const blocked_spawn = harness.core.spawnFrom(arena, harness.core.id, "two", null, "p2", null);
            try testing.expectEqualStrings("not run: maximum active agents reached", blocked_spawn.err);

            const follow = harness.core.sendFrom(arena, harness.core.id, &.{1}, "more", false);
            try testing.expect(!follow.is_error);

            gate1.set(io);
            try harness.waitQuiescent("s/1");
            try harness.waitQuiescent(harness.core.id);

            const second = harness.core.spawnFrom(arena, harness.core.id, "two", null, "p2", null);
            try testing.expectEqual(@as(u32, 3), second.ok.number);

            const blocked_wake = harness.core.sendFrom(arena, harness.core.id, &.{1}, "wake", false);
            try testing.expect(blocked_wake.is_error);
            try testing.expectEqualStrings("not sent to agent 1: maximum active agents reached", blocked_wake.text);

            const refused = try harness.roundTrip(.{ .send_prompt = .{
                .agent = try testing.allocator.dupe(u8, "s/1"),
                .text = try testing.allocator.dupe(u8, "wake"),
            } });
            try testing.expectEqual(.refused, refused);

            gate2.set(io);
            try harness.waitQuiescent(second.ok.agent);
            try harness.waitQuiescent(harness.core.id);

            const woke = harness.core.sendFrom(arena, harness.core.id, &.{1}, "wake", false);
            try testing.expect(!woke.is_error);
            try harness.waitQuiescent("s/1");
            try harness.waitQuiescent(harness.core.id);

            var many: [tools.agent.max_recipients + 1]u32 = undefined;
            @memset(&many, 1);
            const sent = harness.core.sendFrom(arena, null, &many, "ping", false);
            try testing.expect(sent.is_error);
            try testing.expectEqualStrings("not sent: at most 64 recipients per message", sent.text);
        }

        {
            var gate: std.Io.Event = .unset;
            defer gate.set(io);
            var options = testOptions(&.{});
            options.registry = &registry;
            options.limits = .{ .depth = 2, .agents = 64, .jobs = 1 };
            var harness: Harness = undefined;
            try harness.initOptions(io, &.{
                .{ .text = &.{"c1"}, .gate = &gate, .prompt = "p1" },
                .{ .text = &.{"root"} },
            }, options);
            defer harness.deinit();
            kinds.spawner = harness.core.spawner();

            const first = harness.core.spawnFrom(arena, harness.core.id, "one", null, "p1", null);
            try testing.expectEqual(@as(u32, 1), first.ok.number);
            const blocked = harness.core.spawnFrom(arena, harness.core.id, "two", null, "p2", null);
            try testing.expectEqualStrings("not run: maximum running jobs reached", blocked.err);
            gate.set(io);
            try harness.waitQuiescent("s/1");
            try harness.waitQuiescent(harness.core.id);
        }
    }
}

test "concurrent spawns cannot exceed jig.limits.agents" {
    var seeds: helpers.Sim.Seeds = .selected;
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = sim.io(0);
        var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        var kinds: tools.agent.Agents = .{};
        const registry = try agentRegistry(arena, &kinds);
        var gate: std.Io.Event = .unset;
        var options = testOptions(&.{});
        options.registry = &registry;
        options.limits = .{ .depth = 2, .agents = 1, .jobs = 64 };
        var harness: Harness = undefined;
        try harness.initOptions(io, &.{
            .{ .text = &.{"c1"}, .gate = &gate, .prompt = "task" },
            .{ .text = &.{"root"} },
        }, options);
        defer harness.deinit();
        defer gate.set(io);
        kinds.spawner = harness.core.spawner();

        const Runner = struct {
            const Self = @This();
            core: *Core,
            result: Core.SpawnResult = undefined,

            fn run(self: *Self) void {
                var local = std.heap.ArenaAllocator.init(testing.allocator);
                defer local.deinit();
                const res = self.core.spawnFrom(local.allocator(), self.core.id, "worker", null, "task", null);
                self.result = switch (res) {
                    .ok => |ok| .{ .ok = .{ .agent = "", .number = ok.number, .job = ok.job } },
                    .err => |msg| .{ .err = msg },
                };
            }
        };

        var a: Runner = .{ .core = harness.core };
        var b: Runner = .{ .core = harness.core };
        var group: std.Io.Group = .init;
        group.async(io, Runner.run, .{&a});
        group.async(io, Runner.run, .{&b});
        group.await(io) catch unreachable;

        const ok_count = @as(u8, @intFromBool(a.result == .ok)) + @as(u8, @intFromBool(b.result == .ok));
        try testing.expectEqual(@as(u8, 1), ok_count);
        const failed = if (a.result == .err) a.result.err else b.result.err;
        try testing.expectEqualStrings("not run: maximum active agents reached", failed);

        const listed = try harness.core.listAgents(arena);
        try testing.expectEqual(@as(usize, 2), listed.len);

        gate.set(io);
        try harness.waitQuiescent("s/1");
        try harness.waitQuiescent(harness.core.id);
    }
}

fn hasTool(names: []const []const u8, name: []const u8) bool {
    for (names) |other| if (std.mem.eql(u8, other, name)) return true;
    return false;
}

test "parallel disallowed tool calls do not run in a child agent" {
    var seeds: helpers.Sim.Seeds = .selected;
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = sim.io(0);
        var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        var kinds: tools.agent.Agents = .{};
        const registry = try agentRegistry(arena, &kinds);
        var options = testOptions(&.{});
        options.registry = &registry;
        options.limits = .{ .depth = 1 };
        const task = "{\"title\":\"look\",\"prompt\":\"find x\"}";
        const nested = "{\"title\":\"d\",\"prompt\":\"p\"}";
        const calls = [_]ToolCall{
            toolCall("sub-1", "agent__spawn", nested),
            toolCall("sub-2", "agent__spawn", nested),
        };
        var harness: Harness = undefined;
        try harness.initOptions(io, &.{
            .{ .calls = &.{toolCall("call-1", "agent__spawn", task)}, .finish = .tool_calls, .prompt = "go" },
            .{ .text = &.{"waiting"}, .prompt = "go" },
            .{ .calls = &calls, .finish = .tool_calls, .prompt = "find x" },
            .{ .text = &.{"x is here"}, .hold = true, .prompt = "find x" },
            .{ .text = &.{"done"}, .prompt = "go" },
        }, options);
        defer harness.deinit();
        kinds.spawner = harness.core.spawner();

        try harness.runAndWake("go");

        try expectMessages(&.{
            .{ .user = .{ .text = tools.agent.preamble ++ "\n\nfind x", .from = "s" } },
            .{ .assistant = .{ .text = "", .tool_calls = &calls } },
            .{ .tool_result = .{ .call_id = "sub-1", .text = "not run: this agent cannot use the tool" } },
            .{ .tool_result = .{ .call_id = "sub-2", .text = "not run: this agent cannot use the tool" } },
        }, harness.script.answered(3).?.messages);
    }
}

test "an agent call sends the task as a message from the caller, and the child agent's reply wakes its parent" {
    var seeds: helpers.Sim.Seeds = .selected;
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = sim.io(0);
        var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        var kinds: tools.agent.Agents = .{};
        const registry = try agentRegistry(arena, &kinds);
        var options = testOptions(&.{});
        options.registry = &registry;
        var harness: Harness = undefined;
        try harness.initOptions(io, &.{
            .{
                .calls = &.{toolCall("a", "agent__spawn", "{\"title\":\"one\",\"prompt\":\"look\"}")},
                .finish = .tool_calls,
                .prompt = "go",
            },
            .{ .text = &.{"waiting"}, .prompt = "go" },
            .{ .text = &.{"found"}, .hold = true, .prompt = "look" },
            .{ .text = &.{"thanks"}, .prompt = "go" },
        }, options);
        defer harness.deinit();
        kinds.spawner = harness.core.spawner();

        try harness.submit("go");
        try harness.log.waitForRunEnds(1);
        harness.script.release();
        try harness.log.waitForRunEnds(2);

        const started = harness.script.answered(1).?.messages;
        try testing.expectEqualStrings(
            "started agent 1; job 1 tracks it",
            started[started.len - 1].tool_result.text,
        );
        const woken = harness.script.answered(3).?.messages;
        try testing.expectEqualDeep(
            Message{ .event = .{ .source = "agent__spawn", .text = "agent 1 finished\n\nfound" } },
            woken[woken.len - 1],
        );

        const task = harness.script.answered(2).?.messages;
        try testing.expectEqual(1, task.len);
        try testing.expectEqualStrings(harness.core.id, task[0].user.from);
        try testing.expect(std.mem.endsWith(u8, task[0].user.text, "look"));
    }
}

test "a lua script starts a child agent, waits on its job, and a message runs it again as a job of the caller" {
    var seeds: helpers.Sim.Seeds = .selected;
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = sim.io(0);
        var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        var tmp = try helpers.TempDir.init(io);
        defer tmp.cleanup();
        try tmp.dir.createDirPath(io, "sessions");
        const sessions_dir = try tmp.dir.openDir(io, "sessions", .{ .iterate = true });
        defer sessions_dir.close(io);

        var kinds: tools.agent.Agents = .{};
        const registry = try agentRegistry(arena, &kinds);
        var options = testOptions(&.{});
        options.registry = &registry;
        options.session_id = "20260102T030405-0123abcd";
        options.session_dir = sessions_dir;

        const lua_script =
            \\local info1, err1, started = jig.tools.agent__spawn({ title = "step one", prompt = "first" })
            \\assert(err1 == nil, tostring(err1))
            \\assert(info1 and info1.number == 1 and info1.job == 1 and type(info1.agent) == "string")
            \\local _, werr, reply1 = jig.tools.job__wait({ id = info1.job, timeout = 30 })
            \\assert(werr == nil, tostring(werr))
            \\local _, err2, sent = jig.tools.agent__message({ to = info1.number, text = "second" })
            \\assert(err2 == nil, tostring(err2))
            \\return started .. "|" .. reply1 .. "|" .. sent
        ;
        const lua_args = try std.json.Stringify.valueAlloc(arena, .{ .script = lua_script }, .{});

        var root_ended: std.Io.Event = .unset;
        var harness: Harness = undefined;
        try harness.initOptions(io, &.{
            .{
                .calls = &.{toolCall("l1", "lua", lua_args)},
                .finish = .tool_calls,
                .prompt = "go",
            },
            .{ .text = &.{"one"}, .prompt = "first" },
            .{ .text = &.{"two"}, .gate = &root_ended, .prompt = "first" },
            .{ .text = &.{"done"}, .prompt = "go" },
            .{ .text = &.{"noted"}, .prompt = "go" },
        }, options);
        defer harness.deinit();
        defer root_ended.set(io);
        kinds.spawner = harness.core.spawner();

        harness.log.skip = helpers.isActionState;
        try harness.submit("go");
        try harness.log.waitForRunEnds(1);
        root_ended.set(io);
        try harness.script.waitForCount(5);
        try harness.waitQuiescent("20260102T030405-0123abcd/1");
        try harness.waitIdle(harness.core.id);

        const again = harness.script.answered(2).?.messages;
        const sent: provider.Prompt = .{ .text = "second", .from = harness.core.id };
        try testing.expectEqualDeep(sent, again[again.len - 1].user);
        const after_lua = harness.script.answered(3).?.messages;
        const lua_result = after_lua[after_lua.len - 2].tool_result.text;
        try testing.expect(
            std.mem.startsWith(u8, lua_result, "started agent 1; job 1 tracks it|one\n[job 1 completed"),
        );
        try testing.expect(std.mem.endsWith(u8, lua_result, "|job 2 tracks agent 1"));
        try testing.expectEqualDeep(
            Message{ .event = .{ .source = "agent__spawn", .text = "agent 1 finished\n\none" } },
            after_lua[after_lua.len - 1],
        );
        const woken = harness.script.answered(4).?.messages;
        try testing.expectEqualDeep(
            Message{ .event = .{ .source = "agent__spawn", .text = "agent 1 finished\n\ntwo" } },
            woken[woken.len - 1],
        );

        try testing.expectEqual(1, harness.log.count(.agent_start));
        try testing.expectEqual(2, harness.log.count(.job_start));
        try testing.expectEqual(5, harness.script.count());
    }
}

test "lua calling agent with background=true detaches a parent-owned job that wakes the parent" {
    var seeds: helpers.Sim.Seeds = .selected;
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = sim.io(0);
        var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        var kinds: tools.agent.Agents = .{};
        const registry = try agentRegistry(arena, &kinds);
        var options = testOptions(&.{});
        options.registry = &registry;

        const lua_script =
            \\local info, err, text = jig.tools.agent__spawn({
            \\  title = "bg task", prompt = "look", background = true,
            \\})
            \\assert(err == nil, tostring(err))
            \\assert(info and info.job == 1)
            \\return text
        ;
        const lua_args = try std.json.Stringify.valueAlloc(arena, .{ .script = lua_script }, .{});

        var harness: Harness = undefined;
        try harness.initOptions(io, &.{
            .{
                .calls = &.{toolCall("l1", "lua", lua_args)},
                .finish = .tool_calls,
                .prompt = "go",
            },
            .{ .text = &.{"waiting"}, .prompt = "go" },
            .{ .text = &.{"found"}, .hold = true, .prompt = "look" },
            .{ .text = &.{"thanks"}, .prompt = "go" },
        }, options);
        defer harness.deinit();
        kinds.spawner = harness.core.spawner();

        try harness.submit("go");
        try harness.log.waitForRunEnds(1);
        for (harness.log.events.items) |event| {
            if (event == .tool_result) try testing.expect(!event.tool_result.is_error);
        }
        harness.script.release();
        try harness.log.waitForRunEnds(2);

        const woken = harness.script.answered(3).?.messages;
        try testing.expectEqualDeep(
            Message{ .event = .{ .source = "agent__spawn", .text = "agent 1 finished\n\nfound" } },
            woken[woken.len - 1],
        );
    }
}

test "background lua nests its tool calls under the lua call and not its child agent's calls" {
    var seeds: helpers.Sim.Seeds = .selected;
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = sim.io(0);
        var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        var dir = try tools.TestDir.init(io);
        defer dir.deinit();
        const file_path = try dir.write("note.txt", "hello\n");
        const read_args = try std.json.Stringify.valueAlloc(arena, .{ .path = file_path }, .{});

        var kinds: tools.agent.Agents = .{};
        const registry = try agentRegistry(arena, &kinds);
        var options = testOptions(&.{});
        options.registry = &registry;
        options.cwd = dir.root;

        const lua_script =
            \\local res, err = jig.tools.agent__spawn({ title = "worker", prompt = "read note" })
            \\assert(err == nil, tostring(err))
            \\return res
        ;
        const lua_args = try std.json.Stringify.valueAlloc(arena, .{
            .script = lua_script,
            .background = true,
        }, .{});

        var harness: Harness = undefined;
        try harness.initOptions(io, &.{
            .{
                .calls = &.{toolCall("l1", "lua", lua_args)},
                .finish = .tool_calls,
                .prompt = "go",
            },
            .{ .text = &.{"launched"}, .prompt = "go" },
            .{
                .calls = &.{toolCall("r1", "read", read_args)},
                .finish = .tool_calls,
                .prompt = "read note",
            },
            .{ .text = &.{"read ok"}, .prompt = "read note" },
            .{ .text = &.{"all done"}, .prompt = "go" },
        }, options);
        defer harness.deinit();
        kinds.spawner = harness.core.spawner();

        try harness.submit("go");
        try harness.log.waitForRunEnds(2);

        var saw_lua = false;
        var saw_nested_agent = false;
        var saw_nested_agent_start = false;
        var saw_nested_agent_result = false;
        for (harness.log.events.items) |ev| {
            switch (ev) {
                .tool_call => |call| {
                    if (std.mem.eql(u8, call.id, "l1")) {
                        try testing.expectEqual(@as(?[]const u8, null), call.parent);
                        saw_lua = true;
                    } else if (std.mem.eql(u8, call.id, "l1/1")) {
                        try testing.expectEqualStrings("l1", call.parent.?);
                        try testing.expectEqualStrings("agent/spawn", call.name);
                        saw_nested_agent = true;
                    } else if (std.mem.endsWith(u8, call.id, "/r1")) return error.TestUnexpectedResult;
                },
                .tool_start => |start| {
                    if (std.mem.eql(u8, start.call_id, "l1/1")) saw_nested_agent_start = true;
                },
                .tool_result => |res| {
                    if (std.mem.eql(u8, res.call_id, "l1/1")) saw_nested_agent_result = true;
                },
                else => {},
            }
        }
        try testing.expect(saw_lua);
        try testing.expect(saw_nested_agent);
        try testing.expect(saw_nested_agent_start);
        try testing.expect(saw_nested_agent_result);
    }
}

test "a root replay during background lua shows the nested agent call and not the child's calls" {
    var seeds: helpers.Sim.Seeds = .selected;
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = sim.io(0);
        var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        var dir = try tools.TestDir.init(io);
        defer dir.deinit();
        const file_path = try dir.write("note.txt", "hello\n");
        const read_args = try std.json.Stringify.valueAlloc(arena, .{ .path = file_path }, .{});
        const journal = try testing.allocator.create(Journal);
        errdefer testing.allocator.destroy(journal);
        try journal.create(io, dir.tmp.dir, session_id, dir.root);
        var journal_owned = true;
        errdefer if (journal_owned) journal.close();

        var kinds: tools.agent.Agents = .{};
        const registry = try agentRegistry(arena, &kinds);
        var options = testOptions(&.{});
        options.registry = &registry;
        options.cwd = dir.root;
        options.session_id = session_id;
        options.journal = journal;
        options.session_dir = dir.tmp.dir;

        const lua_script =
            \\local res, err = jig.tools.agent__spawn({ title = "worker", prompt = "read note" })
            \\assert(err == nil, tostring(err))
            \\return res
        ;
        const lua_args = try std.json.Stringify.valueAlloc(arena, .{
            .script = lua_script,
            .background = true,
        }, .{});

        var late: EventLog = .{ .io = io };
        defer late.deinit();
        var harness: Harness = undefined;
        journal_owned = false;
        try harness.initOptions(io, &.{
            .{
                .calls = &.{toolCall("l1", "lua", lua_args)},
                .finish = .tool_calls,
                .prompt = "go",
            },
            .{ .text = &.{"launched"}, .prompt = "go" },
            .{
                .calls = &.{toolCall("r0", "read", read_args)},
                .finish = .tool_calls,
                .hold = true,
                .prompt = "read note",
            },
            .{
                .calls = &.{toolCall("r1", "read", read_args)},
                .finish = .tool_calls,
                .prompt = "read note",
            },
            .{ .text = &.{"read ok"}, .prompt = "read note" },
            .{ .text = &.{"all done"}, .prompt = "go" },
        }, options);
        defer harness.deinit();
        kinds.spawner = harness.core.spawner();

        try harness.submit("go");
        try harness.log.waitForRunEnds(1);
        try harness.log.waitFor(.agent_start, 1);

        try harness.sendFrom(late.deliveries(), .{ .subscribe = .{
            .agent = try testing.allocator.dupe(u8, session_id),
        } });
        try harness.sendFrom(late.deliveries(), .{
            .replay = .{ .agent = try testing.allocator.dupe(u8, session_id) },
        });
        try late.waitFor(.replay_end, 1);

        harness.script.release();
        try harness.log.waitForRunEnds(2);
        try late.waitForRunEnds(1);

        var saw_lua = false;
        var saw_nested_agent = false;
        for (late.events.items) |ev| {
            switch (ev) {
                .tool_call => |call| {
                    if (std.mem.eql(u8, call.id, "l1")) {
                        saw_lua = true;
                    } else if (std.mem.eql(u8, call.id, "l1/1")) {
                        try testing.expectEqualStrings("l1", call.parent.?);
                        try testing.expectEqualStrings("agent/spawn", call.name);
                        saw_nested_agent = true;
                    } else if (std.mem.endsWith(u8, call.id, "/r1")) {
                        return error.TestUnexpectedResult;
                    }
                },
                else => {},
            }
        }
        try testing.expect(saw_lua);
        try testing.expect(saw_nested_agent);
    }
}

test "a root replay while a detached agent from lua runs shows its nested call and not the child's calls" {
    var seeds: helpers.Sim.Seeds = .selected;
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = sim.io(0);
        var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        var dir = try tools.TestDir.init(io);
        defer dir.deinit();
        const file_path = try dir.write("note.txt", "hello\n");
        const read_args = try std.json.Stringify.valueAlloc(arena, .{ .path = file_path }, .{});
        const journal = try testing.allocator.create(Journal);
        errdefer testing.allocator.destroy(journal);
        try journal.create(io, dir.tmp.dir, session_id, dir.root);
        var journal_owned = true;
        errdefer if (journal_owned) journal.close();

        var kinds: tools.agent.Agents = .{};
        const registry = try agentRegistry(arena, &kinds);
        var options = testOptions(&.{});
        options.registry = &registry;
        options.cwd = dir.root;
        options.session_id = session_id;
        options.journal = journal;
        options.session_dir = dir.tmp.dir;

        const lua_script =
            \\local res, err = jig.tools.agent__spawn({ title = "worker", prompt = "read note", background = true })
            \\assert(err == nil, tostring(err))
            \\return res
        ;
        const lua_args = try std.json.Stringify.valueAlloc(arena, .{
            .script = lua_script,
            .background = true,
        }, .{});

        var late: EventLog = .{ .io = io };
        defer late.deinit();
        var harness: Harness = undefined;
        journal_owned = false;
        try harness.initOptions(io, &.{
            .{
                .calls = &.{toolCall("l1", "lua", lua_args)},
                .finish = .tool_calls,
                .prompt = "go",
            },
            .{ .text = &.{"launched"}, .prompt = "go" },
            .{
                .calls = &.{toolCall("r0", "read", read_args)},
                .finish = .tool_calls,
                .hold = true,
                .prompt = "read note",
            },
            .{
                .calls = &.{toolCall("r1", "read", read_args)},
                .finish = .tool_calls,
                .prompt = "read note",
            },
            .{ .text = &.{"read ok"}, .prompt = "read note" },
            .{ .text = &.{"lua ended"}, .prompt = "go" },
            .{ .text = &.{"agent ended"}, .prompt = "go" },
        }, options);
        defer harness.deinit();
        kinds.spawner = harness.core.spawner();

        try harness.submit("go");
        try harness.log.waitFor(.agent_start, 1);
        try harness.log.waitForRunEnds(2);

        try harness.sendFrom(late.deliveries(), .{ .subscribe = .{
            .agent = try testing.allocator.dupe(u8, session_id),
        } });
        try harness.sendFrom(late.deliveries(), .{
            .replay = .{ .agent = try testing.allocator.dupe(u8, session_id) },
        });
        try late.waitFor(.replay_end, 1);

        harness.script.release();
        try harness.log.waitForRunEnds(3);
        try late.waitForRunEnds(1);

        var saw_nested_agent = false;
        for (late.events.items) |ev| {
            switch (ev) {
                .tool_call => |call| {
                    if (std.mem.eql(u8, call.id, "l1/1")) {
                        try testing.expectEqualStrings("l1", call.parent.?);
                        saw_nested_agent = true;
                    } else if (std.mem.endsWith(u8, call.id, "/r1")) {
                        return error.TestUnexpectedResult;
                    }
                },
                else => {},
            }
        }
        try testing.expect(saw_nested_agent);
    }
}

test "agent prompt includes lua guidance only when lua is enabled" {
    var seeds: helpers.Sim.Seeds = .selected;
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = sim.io(0);
        var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        var kinds: tools.agent.Agents = .{};
        const registry = try agentRegistry(arena, &kinds);

        {
            var options = testOptions(&.{});
            options.registry = &registry;
            var harness: Harness = undefined;
            try harness.initOptions(io, &.{.{ .text = &.{"ok"}, .prompt = "go" }}, options);
            defer harness.deinit();
            kinds.spawner = harness.core.spawner();
            try harness.run("go");
            const sent = harness.script.answered(0).?;
            try testing.expect(std.mem.find(u8, sent.system, tools.agent.lua_guideline) != null);
            inline for (tools.lua.definition.prompt) |line| {
                try testing.expect(std.mem.find(u8, line, "agent") == null);
            }
        }

        {
            var no_lua_kinds: tools.agent.Agents = .{
                .root_agent = .{ .name = "default", .description = "Default.", .without = &.{"lua"} },
            };
            const no_lua_registry = try agentRegistry(arena, &no_lua_kinds);
            var options = testOptions(&.{});
            options.registry = &no_lua_registry;
            options.agents = &no_lua_kinds;
            var harness: Harness = undefined;
            try harness.initOptions(io, &.{.{ .text = &.{"ok"}, .prompt = "go" }}, options);
            defer harness.deinit();
            no_lua_kinds.spawner = harness.core.spawner();
            try harness.run("go");
            const sent = harness.script.answered(0).?;
            try testing.expect(std.mem.find(u8, sent.system, tools.agent.lua_guideline) == null);
        }
    }
}

test "a new child agent skips ids whose files exist" {
    var seeds: helpers.Sim.Seeds = .selected;
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = sim.io(0);
        var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        var tmp = try helpers.TempDir.init(io);
        defer tmp.cleanup();
        try tmp.dir.createDirPath(io, session_id ++ "/agents");
        try tmp.dir.writeFile(io, .{ .sub_path = session_id ++ "/agents/1.jsonl", .data = "" });
        var kinds: tools.agent.Agents = .{};
        const registry = try agentRegistry(arena, &kinds);
        var options = testOptions(&.{});
        options.registry = &registry;
        options.session_id = session_id;
        options.session_dir = tmp.dir;
        var harness: Harness = undefined;
        try harness.initOptions(io, &.{
            .{
                .calls = &.{toolCall("a", "agent__spawn", "{\"title\":\"one\",\"prompt\":\"look\"}")},
                .finish = .tool_calls,
                .prompt = "go",
            },
            .{ .text = &.{"waiting"}, .prompt = "go" },
            .{ .text = &.{"found"}, .hold = true, .prompt = "look" },
            .{ .text = &.{"thanks"}, .prompt = "go" },
        }, options);
        defer harness.deinit();
        kinds.spawner = harness.core.spawner();

        try harness.runAndWake("go");

        const started = harness.script.answered(1).?.messages;
        try testing.expectEqualStrings(
            "started agent 2; job 1 tracks it",
            started[started.len - 1].tool_result.text,
        );
        const woken = harness.script.answered(3).?.messages;
        try testing.expect(std.mem.find(u8, woken[woken.len - 1].event.text, "agent 2 finished") != null);
        const text = try tmp.dir.readFileAlloc(io, session_id ++ "/agents/2.jsonl", arena, .limited(1 << 16));
        try testing.expect(std.mem.find(u8, text, "look") != null);
    }
}

test "parallel child agent calls run concurrently and each reply names its agent" {
    var seeds: helpers.Sim.Seeds = .selected;
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = sim.io(0);
        var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        var kinds: tools.agent.Agents = .{};
        const registry = try agentRegistry(arena, &kinds);
        var options = testOptions(&.{});
        options.registry = &registry;
        var harness: Harness = undefined;
        try harness.initOptions(io, &.{
            .{ .calls = &.{
                toolCall("a", "agent__spawn", "{\"title\":\"one\",\"prompt\":\"one\"}"),
                toolCall("b", "agent__spawn", "{\"title\":\"two\",\"prompt\":\"two\"}"),
                toolCall("c", "echo", "{}"),
            }, .finish = .tool_calls, .prompt = "go" },
            .{ .text = &.{"waiting"}, .prompt = "go" },
            .{ .text = &.{"first"}, .hold = true, .prompt = "one" },
            .{ .text = &.{"second"}, .hold = true, .prompt = "two" },
            .{ .text = &.{"thanks"}, .prompt = "go" },
            .{ .text = &.{"thanks"}, .prompt = "go" },
        }, options);
        defer harness.deinit();
        kinds.spawner = harness.core.spawner();

        try harness.submit("go");
        try harness.script.waitForCount(4);
        try harness.log.waitForRunEnds(1);
        harness.script.release();
        try harness.log.waitFor(.event, 2);

        const started = harness.script.answered(1).?.messages;
        try testing.expectEqualStrings("echo got {}", started[started.len - 1].tool_result.text);
        var texts: [2][]const u8 = undefined;
        var found: usize = 0;
        for (harness.log.events.items) |event| if (event == .event) {
            try testing.expectEqualStrings("agent/spawn", event.event.source);
            texts[found] = event.event.text;
            found += 1;
        };
        if (std.mem.endsWith(u8, texts[0], "second")) std.mem.swap([]const u8, &texts[0], &texts[1]);
        const first_id = texts[0]["agent ".len..][0..1];
        try testing.expect(std.mem.eql(u8, first_id, "1") or std.mem.eql(u8, first_id, "2"));
        const second_id: []const u8 = if (first_id[0] == '1') "2" else "1";
        const reply = "agent {s} finished\n\n{s}";
        try testing.expectEqualStrings(try arena.print(reply, .{ first_id, "first" }), texts[0]);
        try testing.expectEqualStrings(try arena.print(reply, .{ second_id, "second" }), texts[1]);
    }
}

test "a child agent with running child agents ends after their replies" {
    var seeds: helpers.Sim.Seeds = .selected;
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = sim.io(0);
        var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        var kinds: tools.agent.Agents = .{};
        const registry = try agentRegistry(arena, &kinds);
        var options = testOptions(&.{});
        options.registry = &registry;
        var harness: Harness = undefined;
        try harness.initOptions(io, &.{
            .{
                .calls = &.{toolCall("a", "agent__spawn", "{\"title\":\"outer\",\"prompt\":\"outer\"}")},
                .finish = .tool_calls,
                .prompt = "go",
            },
            .{ .text = &.{"waiting"}, .prompt = "go" },
            .{
                .calls = &.{toolCall("b", "agent__spawn", "{\"title\":\"inner\",\"prompt\":\"inner\"}")},
                .finish = .tool_calls,
                .prompt = "outer",
            },
            .{ .text = &.{"a waits"}, .prompt = "outer" },
            .{ .text = &.{"deep"}, .hold = true, .prompt = "inner" },
            .{ .text = &.{"a done"}, .prompt = "outer" },
            .{ .text = &.{"thanks"}, .prompt = "go" },
        }, options);
        defer harness.deinit();
        kinds.spawner = harness.core.spawner();

        try harness.submit("go");
        try harness.script.waitForCount(5);
        try harness.log.waitForRunEnds(1);
        harness.script.release();
        try harness.log.waitForRunEnds(2);

        const middle = harness.script.answered(5).?.messages;
        try testing.expectEqualDeep(
            Message{ .event = .{ .source = "agent__spawn", .text = "agent 2 finished\n\ndeep" } },
            middle[middle.len - 1],
        );
        const back = harness.script.answered(6).?.messages;
        try testing.expectEqualDeep(
            Message{ .event = .{ .source = "agent__spawn", .text = "agent 1 finished\n\na done" } },
            back[back.len - 1],
        );
    }
}

test "a child agent waits for its background job and gets its end event" {
    const io = testing.io;
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var dir = try tools.TestDir.init(io);
    defer dir.deinit();
    try testing.expect(!dir.call("bash", .{ .command = "mkfifo gate", .timeout = 10, .cwd = dir.root }).is_error);
    var jobs: Jobs = .init(testing.allocator, io);
    defer jobs.deinit();
    var kinds: tools.agent.Agents = .{};
    const registry = try agentRegistry(arena, &kinds);
    var options = testOptions(&.{});
    options.registry = &registry;
    options.cwd = dir.root;
    options.environ = testing.environ;
    options.jobs = &jobs;
    const bg_call = try std.json.Stringify.valueAlloc(
        arena,
        .{ .command = "read < gate", .cwd = dir.root, .background = true },
        .{},
    );
    var harness: Harness = undefined;
    try harness.initOptions(io, &.{
        .{
            .calls = &.{toolCall("a", "agent__spawn", "{\"title\":\"worker\",\"prompt\":\"run job\"}")},
            .finish = .tool_calls,
            .prompt = "go",
        },
        .{ .text = &.{"waiting"}, .prompt = "go" },
        .{
            .calls = &.{toolCall("b", "bash", bg_call)},
            .finish = .tool_calls,
            .prompt = "run job",
        },
        .{ .text = &.{"job started"}, .prompt = "run job" },
        .{ .text = &.{"job finished"}, .prompt = "run job" },
        .{ .text = &.{"thanks"}, .prompt = "go" },
    }, options);
    defer harness.deinit();
    kinds.spawner = harness.core.spawner();

    try harness.submit("go");
    try harness.script.waitForCount(4);
    try harness.log.waitForRunEnds(1);
    const gate = try dir.tmp.dir.openFile(io, "gate", .{ .mode = .write_only });
    try gate.writeStreamingAll(io, "\n");
    gate.close(io);
    try harness.log.waitForRunEnds(2);

    const sub_wake = harness.script.answered(4).?.messages;
    const last_sub = sub_wake[sub_wake.len - 1];
    try testing.expect(last_sub == .event);
    try testing.expectEqualStrings("bash", last_sub.event.source);
    try testing.expect(std.mem.find(u8, last_sub.event.text, "ended with exit code 0") != null);

    const root_wake = harness.script.answered(5).?.messages;
    try testing.expectEqualDeep(
        Message{ .event = .{ .source = "agent__spawn", .text = "agent 1 finished\n\njob finished" } },
        root_wake[root_wake.len - 1],
    );
    for (root_wake) |msg| {
        if (msg == .event) try testing.expect(!std.mem.eql(u8, msg.event.source, "bash"));
    }
}

test "an event for a child agent waits while it compacts and starts a run after" {
    const io = testing.io;
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var dir = try tools.TestDir.init(io);
    defer dir.deinit();
    try testing.expect(!dir.call("bash", .{ .command = "mkfifo gate", .timeout = 10, .cwd = dir.root }).is_error);
    var jobs: Jobs = .init(testing.allocator, io);
    defer jobs.deinit();
    var kinds: tools.agent.Agents = .{};
    const registry = try agentRegistry(arena, &kinds);
    var options = testOptions(&.{});
    options.registry = &registry;
    options.cwd = dir.root;
    options.environ = testing.environ;
    options.jobs = &jobs;
    options.models = (&small_window)[0..1];
    options.compaction = .{ .reserve = 200, .keep_recent = 1 };
    const bg_call = try std.json.Stringify.valueAlloc(
        arena,
        .{ .command = "read < gate", .cwd = dir.root, .background = true },
        .{},
    );
    var compacting: std.Io.Event = .unset;
    var harness: Harness = undefined;
    try harness.initOptions(io, &.{
        .{
            .calls = &.{toolCall("a", "agent__spawn", "{\"title\":\"worker\",\"prompt\":\"run job\"}")},
            .finish = .tool_calls,
            .prompt = "go",
        },
        .{ .text = &.{"waiting"}, .prompt = "go" },
        .{ .text = &.{"thanks"}, .prompt = "go" },
        .{
            .calls = &.{toolCall("b", "bash", bg_call)},
            .finish = .tool_calls,
            .prompt = "run job",
        },
        .{ .text = &.{"job started"}, .prompt = "run job" },
        .{ .text = &.{"summary"}, .gate = &compacting, .prompt = "run job" },
        .{ .text = &.{"seen"} },
        .{ .text = &.{"job finished"} },
    }, options);
    defer harness.deinit();
    defer compacting.set(io);
    kinds.spawner = harness.core.spawner();

    try harness.submit("go");
    try harness.script.waitForCount(4);
    try harness.log.waitForRunEnds(1);
    // The child can compact once its run ends.
    for (0..5_000) |_| {
        if (harness.core.compactAgent("s/1", "")) break;
        try std.Io.sleep(io, .fromMilliseconds(1), .awake);
    } else return error.Timeout;
    try harness.script.waitForCount(5);
    harness.core.events.putUncancelable(io, .{ .wake = .{
        .agent = try testing.allocator.dupe(u8, "s/1"),
        .event = .{ .source = try testing.allocator.dupe(u8, "test"), .text = try testing.allocator.dupe(u8, "ping") },
    } }) catch unreachable;
    // The loop takes the wake before this request.
    _ = try harness.roundTrip(try runAction("none", ""));
    try testing.expectEqual(5, harness.script.count());
    compacting.set(io);

    try harness.script.waitForCount(6);
    const woken = harness.script.answered(6).?.messages;
    try testing.expect(woken[0] == .summary);
    try testing.expectEqualDeep(Message{ .event = .{ .source = "test", .text = "ping" } }, woken[woken.len - 1]);

    const gate = try dir.tmp.dir.openFile(io, "gate", .{ .mode = .write_only });
    try gate.writeStreamingAll(io, "\n");
    gate.close(io);
    try harness.script.waitForCount(8);
    try harness.log.waitForRunEnds(2);
}

test "a stopped child agent's background job event is dropped" {
    const io = testing.io;
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var dir = try tools.TestDir.init(io);
    defer dir.deinit();
    try testing.expect(!dir.call("bash", .{ .command = "mkfifo gate", .timeout = 10, .cwd = dir.root }).is_error);
    var jobs: Jobs = .init(testing.allocator, io);
    defer jobs.deinit();
    var kinds: tools.agent.Agents = .{};
    const registry = try agentRegistry(arena, &kinds);
    var options = testOptions(&.{});
    options.registry = &registry;
    options.cwd = dir.root;
    options.environ = testing.environ;
    options.jobs = &jobs;
    const bg_call = try std.json.Stringify.valueAlloc(
        arena,
        .{ .command = "read < gate", .cwd = dir.root, .background = true },
        .{},
    );
    var harness: Harness = undefined;
    try harness.initOptions(io, &.{
        .{
            .calls = &.{toolCall("a", "agent__spawn", "{\"title\":\"worker\",\"prompt\":\"run job\"}")},
            .finish = .tool_calls,
            .prompt = "go",
        },
        .{ .text = &.{"waiting"}, .prompt = "go" },
        .{
            .calls = &.{toolCall("b", "bash", bg_call)},
            .finish = .tool_calls,
            .prompt = "run job",
        },
        .{ .text = &.{"job started"}, .prompt = "run job" },
        .{ .text = &.{"noted"}, .prompt = "go" },
        .{ .text = &.{"pong"}, .prompt = "go" },
    }, options);
    defer harness.deinit();
    kinds.spawner = harness.core.spawner();

    try harness.submit("go");
    try harness.script.waitForCount(4);
    try harness.log.waitForRunEnds(1);
    const stop_child: Request.Method = .{ .stop_job = .{ .id = try testing.allocator.dupe(u8, "s/1") } };
    try testing.expectEqual(.ok, try harness.roundTrip(stop_child));
    try harness.log.waitForRunEnds(2);

    for (0..5_000) |_| {
        if (jobs.running() == 0) break;
        try std.Io.sleep(io, .fromMilliseconds(1), .awake);
    } else return error.Timeout;

    try harness.submit("ping");
    try harness.log.waitForRunEnds(3);

    const last_root = harness.script.answered(5).?.messages;
    for (last_root) |msg| {
        if (msg == .event) try testing.expect(!std.mem.eql(u8, msg.event.source, "bash"));
    }
}

test "stop ends an idle child agent waiting on a background job" {
    const io = testing.io;
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var dir = try tools.TestDir.init(io);
    defer dir.deinit();
    try testing.expect(!dir.call("bash", .{ .command = "mkfifo gate", .timeout = 10, .cwd = dir.root }).is_error);
    var jobs: Jobs = .init(testing.allocator, io);
    defer jobs.deinit();
    var kinds: tools.agent.Agents = .{};
    const registry = try agentRegistry(arena, &kinds);
    var options = testOptions(&.{});
    options.registry = &registry;
    options.cwd = dir.root;
    options.environ = testing.environ;
    options.jobs = &jobs;
    const bg_call = try std.json.Stringify.valueAlloc(
        arena,
        .{ .command = "read < gate", .cwd = dir.root, .background = true },
        .{},
    );
    var harness: Harness = undefined;
    try harness.initOptions(io, &.{
        .{
            .calls = &.{toolCall("a", "agent__spawn", "{\"title\":\"worker\",\"prompt\":\"run job\"}")},
            .finish = .tool_calls,
            .prompt = "go",
        },
        .{ .text = &.{"waiting"}, .prompt = "go" },
        .{
            .calls = &.{toolCall("b", "bash", bg_call)},
            .finish = .tool_calls,
            .prompt = "run job",
        },
        .{ .text = &.{"job started"}, .prompt = "run job" },
    }, options);
    defer harness.deinit();
    kinds.spawner = harness.core.spawner();

    try harness.submit("go");
    try harness.script.waitForCount(4);
    try harness.log.waitForRunEnds(1);
    harness.core.stop();
}

test "any allowed tool called with background=true wakes its agent with its result" {
    var seeds: helpers.Sim.Seeds = .selected;
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = sim.io(0);
        const Work = struct {
            gate: std.Io.Event = .unset,

            const Self = @This();

            fn run(tool: *const tools.Tool, ctx: tools.Context, arena: std.mem.Allocator, _: []const u8) tools.Result {
                const self: *Self = @ptrCast(@alignCast(tool.ctx.?));
                self.gate.waitUncancelable(ctx.io);
                return tools.plainResult(arena, "finished remote call", false);
            }
        };
        var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        var work: Work = .{};
        var builder: Registry.Builder = try .init(arena);
        try builder.register(.{
            .name = "remote_task",
            .description = "Runs a remote task.",
            .parameters_json = "{\"type\":\"object\"}",
            .ctx = &work,
            .execute = Work.run,
        });
        const registry = builder.registry();
        var jobs: Jobs = .init(testing.allocator, io);
        defer jobs.deinit();
        var options = testOptions(&.{});
        options.registry = &registry;
        options.jobs = &jobs;
        var harness: Harness = undefined;
        try harness.initOptions(io, &.{
            .{
                .calls = &.{toolCall("c1", "remote_task", "{\"background\":true}")},
                .finish = .tool_calls,
            },
            .{ .text = &.{"started"} },
            .{ .text = &.{"all done"} },
        }, options);
        defer harness.deinit();
        defer work.gate.set(io);

        try harness.submit("go");
        try harness.log.waitForRunEnds(1);
        work.gate.set(io);
        try harness.log.waitForRunEnds(2);

        const wake_req = harness.script.answered(2).?.messages;
        const last = wake_req[wake_req.len - 1];
        try testing.expect(last == .event);
        try testing.expectEqualStrings("remote_task", last.event.source);
        try testing.expect(std.mem.find(u8, last.event.text, "job 1 (remote_task) completed") != null);
        try testing.expect(std.mem.find(u8, last.event.text, "finished remote call") != null);
    }
}

test "a message to a quiescent child agent runs it with its history in its working directory" {
    const io = testing.io;
    try messageQuiescentChild(io, .never);
    try messageQuiescentChild(io, .immediately);
}

fn messageQuiescentChild(io: std.Io, unload: Core.Unload) !void {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var dir = try tools.TestDir.init(io);
    defer dir.deinit();
    try dir.tmp.dir.createDirPath(io, "sessions");
    try dir.tmp.dir.createDirPath(io, "work/sub");
    const sessions_dir = try dir.tmp.dir.openDir(io, "sessions", .{ .iterate = true });
    defer sessions_dir.close(io);
    const work_dir = try std.Io.Dir.path.join(arena, &.{ dir.root, "work" });

    const Places = struct {
        fn build(_: *anyopaque, cwd: []const u8) anyerror!*Place {
            const place = try testing.allocator.create(Place);
            place.* = .{ .cwd = try testing.allocator.dupe(u8, cwd) };
            return place;
        }
        fn free(_: *anyopaque, place: *Place) void {
            testing.allocator.free(place.cwd);
            testing.allocator.destroy(place);
        }
    };
    var places_ctx: u8 = 0;
    var jobs: Jobs = .init(testing.allocator, io);
    defer jobs.deinit();
    var kinds: tools.agent.Agents = .{};
    const registry = try agentRegistry(arena, &kinds);
    var options = testOptions(&.{});
    options.registry = &registry;
    options.session_id = "20260102T030405-0123abcd";
    options.cwd = work_dir;
    options.places = .{ .ctx = &places_ctx, .build = Places.build, .free = Places.free };
    options.session_dir = sessions_dir;
    options.environ = testing.environ;
    options.jobs = &jobs;
    options.unload_quiescent = unload;

    const cd_args = try std.json.Stringify.valueAlloc(arena, .{ .path = "sub" }, .{});
    var harness: Harness = undefined;
    try harness.initOptions(io, &.{
        // 0: root starts child agent 1
        .{
            .calls = &.{toolCall("a1", "agent__spawn", "{\"title\":\"worker\",\"prompt\":\"move to sub\"}")},
            .finish = .tool_calls,
            .prompt = "start",
        },
        // 1: root waits
        .{ .text = &.{"started 1"}, .prompt = "start" },
        // 2: child agent 1 calls cd("sub")
        .{
            .calls = &.{toolCall("cd1", "cd", cd_args)},
            .finish = .tool_calls,
            .prompt = "move to sub",
        },
        // 3: child agent 1 ends its run
        .{ .text = &.{"in sub now"}, .prompt = "move to sub" },
        // 4: root woken by child agent 1; messages it
        .{
            .calls = &.{toolCall("m1", "agent__message", "{\"to\":1,\"text\":\"follow up\"}")},
            .finish = .tool_calls,
            .prompt = "start",
        },
        // 5: root ends its run
        .{ .text = &.{"followed up"}, .prompt = "start" },
        // 6: child agent 1 runs pwd
        .{
            .calls = &.{toolCall("pwd1", "bash", "{\"command\":\"pwd\"}")},
            .finish = .tool_calls,
            .prompt = "move to sub",
        },
        // 7: child agent 1 ends its run
        .{ .text = &.{"still in sub"}, .prompt = "move to sub" },
    }, options);
    defer harness.deinit();
    kinds.spawner = harness.core.spawner();

    try harness.submit("start");
    try harness.script.waitForCount(8);
    try harness.waitIdle(harness.core.id);

    var saw_prior_reply = false;
    for (harness.script.answered(6).?.messages) |msg| {
        if (msg == .assistant and std.mem.eql(u8, msg.assistant.text, "in sub now")) saw_prior_reply = true;
    }
    try testing.expect(saw_prior_reply);
    const pwd_msgs = harness.script.answered(7).?.messages;
    const pwd_result = pwd_msgs[pwd_msgs.len - 1].tool_result.text;
    try testing.expect(std.mem.find(u8, pwd_result, "/work/sub") != null);
}

test "a message gives one line per recipient, and a follow-up to a quiescent child agent is a new job" {
    var seeds: helpers.Sim.Seeds = .selected;
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = sim.io(0);
        try messageLines(io, .never);
        try messageLines(io, .immediately);
    }
}

const UnloadDir = struct {
    const sid = "20260102T030405-0123abcd";
    tmp: helpers.TempDir,
    sessions: std.Io.Dir,

    fn init(io: std.Io, options: *Core.Options, unload: Core.Unload) !UnloadDir {
        var tmp = try helpers.TempDir.init(io);
        errdefer tmp.cleanup();
        try tmp.dir.createDirPath(io, "sessions");
        const sessions = try tmp.dir.openDir(io, "sessions", .{ .iterate = true });
        options.session_id = sid;
        options.session_dir = sessions;
        options.unload_quiescent = unload;
        return .{ .tmp = tmp, .sessions = sessions };
    }

    fn deinit(self: *UnloadDir) void {
        self.sessions.close(self.tmp.io);
        self.tmp.cleanup();
        self.* = undefined;
    }
};

fn messageLines(io: std.Io, unload: Core.Unload) !void {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var jobs: Jobs = .init(testing.allocator, io);
    defer jobs.deinit();
    var kinds: tools.agent.Agents = .{};
    const registry = try agentRegistry(arena, &kinds);
    var options = testOptions(&.{});
    options.registry = &registry;
    options.jobs = &jobs;
    var store = try UnloadDir.init(io, &options, unload);
    defer store.deinit();

    // A job's end must come after its owner's request, or that request takes it and a step is left over.
    var gates: [2]std.Io.Event = @splat(.unset);
    var harness: Harness = undefined;
    try harness.initOptions(io, &.{
        // 0
        .{
            .calls = &.{toolCall("a", "agent__spawn", "{\"title\":\"one\",\"prompt\":\"look\"}")},
            .finish = .tool_calls,
            .prompt = "go",
        },
        // 1
        .{ .text = &.{"waiting"}, .prompt = "go" },
        // 2: agent 1
        .{ .text = &.{"looked"}, .gate = &gates[0], .prompt = "look" },
        // 3: the root, woken by job 1
        .{
            .calls = &.{
                toolCall("m1", "agent__message", "{\"to\":[1,99],\"text\":\"again\"}"),
                toolCall("m2", "agent__message", "{\"to\":[99],\"text\":\"nobody\"}"),
            },
            .finish = .tool_calls,
            .prompt = "go",
        },
        // 4
        .{ .text = &.{"sent"}, .prompt = "go" },
        // 5: agent 1
        .{ .text = &.{"looked again"}, .gate = &gates[1], .prompt = "look" },
        // 6: the root, woken by job 2
        .{ .text = &.{"thanks"}, .prompt = "go" },
    }, options);
    defer harness.deinit();
    defer for (&gates) |*gate| gate.set(io);
    kinds.spawner = harness.core.spawner();

    try harness.submit("go");
    for (&gates, [_]usize{ 1, 4 }) |*gate, step| {
        try harness.script.waitForStep(step);
        gate.set(io);
    }
    try harness.script.waitForCount(7);
    try harness.waitIdle(harness.core.id);

    const woken = harness.script.answered(3).?.messages;
    try testing.expectEqualDeep(
        Message{ .event = .{ .source = "agent__spawn", .text = "agent 1 finished\n\nlooked" } },
        woken[woken.len - 1],
    );
    const results = harness.script.answered(4).?.messages;
    const both = results[results.len - 2].tool_result;
    try testing.expectEqualStrings("job 2 tracks agent 1\nnot sent to agent 99: there is no agent 99", both.text);
    try testing.expect(!try failedCall(&harness.log, "m1"));
    const nobody = results[results.len - 1].tool_result;
    try testing.expectEqualStrings("not sent to agent 99: there is no agent 99", nobody.text);
    try testing.expect(try failedCall(&harness.log, "m2"));
    const again = harness.script.answered(5).?.messages;
    try testing.expectEqualDeep(
        Message{ .user = .{ .text = "again", .from = harness.core.id } },
        again[again.len - 1],
    );
    const ended = harness.script.answered(6).?.messages;
    try testing.expectEqualDeep(
        Message{ .event = .{ .source = "agent__spawn", .text = "agent 1 finished\n\nlooked again" } },
        ended[ended.len - 1],
    );
    var tracked = false;
    for (harness.log.events.items) |event| switch (event) {
        .job_start => |job| if (std.mem.eql(u8, job.id, UnloadDir.sid ++ "/2")) {
            try testing.expectEqualStrings("m1", job.call);
            tracked = true;
        },
        else => {},
    };
    try testing.expect(tracked);
}

test "two messages to a running child agent join the job that tracks it, which ends once" {
    var seeds: helpers.Sim.Seeds = .selected;
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = sim.io(0);
        try messagesJoin(io, .never);
        try messagesJoin(io, .immediately);
    }
}

fn messagesJoin(io: std.Io, unload: Core.Unload) !void {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var jobs: Jobs = .init(testing.allocator, io);
    defer jobs.deinit();
    var kinds: tools.agent.Agents = .{};
    const registry = try agentRegistry(arena, &kinds);
    var options = testOptions(&.{});
    options.registry = &registry;
    options.jobs = &jobs;
    var store = try UnloadDir.init(io, &options, unload);
    defer store.deinit();

    var child_runs: std.Io.Event = .unset;
    var harness: Harness = undefined;
    try harness.initOptions(io, &.{
        // 0
        .{
            .calls = &.{toolCall("a", "agent__spawn", "{\"title\":\"one\",\"prompt\":\"work\"}")},
            .finish = .tool_calls,
            .prompt = "go",
        },
        // 1: agent 1's first turn
        .{ .calls = &.{toolCall("e", "echo", "{}")}, .finish = .tool_calls, .hold = true, .prompt = "work" },
        // 2: the root sends twice while agent 1 runs
        .{
            .calls = &.{
                toolCall("m1", "agent__message", "{\"to\":1,\"text\":\"first\"}"),
                toolCall("m2", "agent__message", "{\"to\":1,\"text\":\"second\"}"),
            },
            .finish = .tool_calls,
            .gate = &child_runs,
            .prompt = "go",
        },
        // 3
        .{ .text = &.{"sent"}, .prompt = "go" },
        // 4: agent 1's second turn
        .{ .text = &.{"done"}, .prompt = "work" },
        // 5: the root, woken by job 1
        .{ .text = &.{"thanks"}, .prompt = "go" },
    }, options);
    defer harness.deinit();
    defer child_runs.set(io);
    kinds.spawner = harness.core.spawner();

    try harness.submit("go");
    try harness.script.waitForCount(3);
    child_runs.set(io);
    try harness.log.waitForRunEnds(1);
    harness.script.release();
    try harness.script.waitForCount(6);
    try harness.waitIdle(harness.core.id);

    const results = harness.script.answered(3).?.messages;
    try testing.expectEqualStrings("job 1 tracks agent 1", results[results.len - 2].tool_result.text);
    try testing.expectEqualStrings("job 1 tracks agent 1", results[results.len - 1].tool_result.text);
    const second = harness.script.answered(4).?.messages;
    const taken = second[second.len - 2 ..];
    for (taken) |msg| try testing.expectEqualStrings(harness.core.id, msg.user.from);
    const first_at: usize = if (std.mem.eql(u8, taken[0].user.text, "first")) 0 else 1;
    try testing.expectEqualStrings("first", taken[first_at].user.text);
    try testing.expectEqualStrings("second", taken[1 - first_at].user.text);
    const ended = harness.script.answered(5).?.messages;
    try testing.expectEqualDeep(
        Message{ .event = .{ .source = "agent__spawn", .text = "agent 1 finished\n\ndone" } },
        ended[ended.len - 1],
    );
    try testing.expectEqual(6, harness.script.count());
}

test "a message makes a job only for a recipient below the sender, and wakes no other agent" {
    var seeds: helpers.Sim.Seeds = .selected;
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = sim.io(0);
        try messageOwnership(io, .never);
        try messageOwnership(io, .immediately);
    }
}

fn messageOwnership(io: std.Io, unload: Core.Unload) !void {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var jobs: Jobs = .init(testing.allocator, io);
    defer jobs.deinit();
    var kinds: tools.agent.Agents = .{};
    const registry = try agentRegistry(arena, &kinds);
    var options = testOptions(&.{});
    options.registry = &registry;
    options.jobs = &jobs;
    var store = try UnloadDir.init(io, &options, unload);
    defer store.deinit();

    // A job's end must come after its owner's request, or that request takes it and a step is left over.
    var gates: [4]std.Io.Event = @splat(.unset);
    const owner_asked = [_]usize{ 2, 5, 8, 12 };
    var harness: Harness = undefined;
    try harness.initOptions(io, &.{
        // 0, 1: the root starts agents 1 and 2
        .{
            .calls = &.{toolCall("a", "agent__spawn", "{\"title\":\"one\",\"prompt\":\"first\"}")},
            .finish = .tool_calls,
            .prompt = "go",
        },
        .{
            .calls = &.{toolCall("b", "agent__spawn", "{\"title\":\"two\",\"prompt\":\"second\"}")},
            .finish = .tool_calls,
            .prompt = "go",
        },
        // 2
        .{ .text = &.{"waiting"}, .prompt = "go" },
        // 3: agent 2
        .{ .text = &.{"two done"}, .gate = &gates[0], .prompt = "second" },
        // 4: agent 1 starts agent 3
        .{
            .calls = &.{toolCall("c", "agent__spawn", "{\"title\":\"three\",\"prompt\":\"third\"}")},
            .finish = .tool_calls,
            .gate = &gates[0],
            .prompt = "first",
        },
        // 5
        .{ .text = &.{"waiting for three"}, .prompt = "first" },
        // 6: agent 3
        .{ .text = &.{"three done"}, .gate = &gates[1], .prompt = "third" },
        // 7: agent 1, woken by job 3
        .{
            .calls = &.{toolCall("m", "agent__message", "{\"to\":[3,2],\"text\":\"more\"}")},
            .finish = .tool_calls,
            .prompt = "first",
        },
        // 8
        .{ .text = &.{"sent"}, .prompt = "first" },
        // 9: agent 3
        .{ .text = &.{"three again"}, .gate = &gates[2], .prompt = "third" },
        // 10: agent 2
        .{ .text = &.{"two again"}, .prompt = "second" },
        // 11: agent 1, woken by job 4
        .{ .text = &.{"all done"}, .gate = &gates[3], .prompt = "first" },
        // 12, 13: the root, woken by jobs 2 and 1
        .{ .text = &.{"noted"}, .prompt = "go" },
        .{ .text = &.{"noted"}, .prompt = "go" },
    }, options);
    defer harness.deinit();
    defer for (&gates) |*gate| gate.set(io);
    kinds.spawner = harness.core.spawner();

    try harness.submit("go");
    for (&gates, owner_asked) |*gate, step| {
        try harness.script.waitForStep(step);
        gate.set(io);
    }
    try harness.script.waitForCount(14);
    try harness.waitIdle(harness.core.id);

    const sent = harness.script.answered(8).?.messages;
    try testing.expectEqualStrings("job 4 tracks agent 3\nsent to agent 2", sent[sent.len - 1].tool_result.text);
    const from = try std.mem.concat(arena, u8, &.{ harness.core.id, "/1" });
    for ([_]usize{ 9, 10 }) |step| {
        const messages = harness.script.answered(step).?.messages;
        try testing.expectEqualDeep(Message{ .user = .{ .text = "more", .from = from } }, messages[messages.len - 1]);
    }
    const woken = harness.script.answered(11).?.messages;
    try testing.expectEqualDeep(
        Message{ .event = .{ .source = "agent__spawn", .text = "agent 3 finished\n\nthree again" } },
        woken[woken.len - 1],
    );
    try testing.expectEqual(14, harness.script.count());
}

test "wait, interrupt, stop and an interrupting message follow the permission rule" {
    var seeds: helpers.Sim.Seeds = .selected;
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = sim.io(0);
        try operationPermissions(io, .never);
        try operationPermissions(io, .immediately);
    }
}

fn operationPermissions(io: std.Io, unload: Core.Unload) !void {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var jobs: Jobs = .init(testing.allocator, io);
    defer jobs.deinit();
    var kinds: tools.agent.Agents = .{};
    const registry = try agentRegistry(arena, &kinds);
    var options = testOptions(&.{});
    options.registry = &registry;
    options.jobs = &jobs;
    var store = try UnloadDir.init(io, &options, unload);
    defer store.deinit();

    // A job's end must come after its owner's request, or that request takes it and a step is left over.
    var gates: [3]std.Io.Event = @splat(.unset);
    const owner_asked = [_]usize{ 2, 5, 8 };
    var harness: Harness = undefined;
    try harness.initOptions(io, &.{
        // 0, 1: the root starts agents 1 and 2
        .{
            .calls = &.{toolCall("a", "agent__spawn", "{\"title\":\"one\",\"prompt\":\"first\"}")},
            .finish = .tool_calls,
            .prompt = "go",
        },
        .{
            .calls = &.{toolCall("b", "agent__spawn", "{\"title\":\"two\",\"prompt\":\"second\"}")},
            .finish = .tool_calls,
            .prompt = "go",
        },
        // 2
        .{ .text = &.{"waiting"}, .prompt = "go" },
        // 3: agent 2
        .{ .text = &.{"two done"}, .gate = &gates[0], .prompt = "second" },
        // 4: agent 1 starts agent 3
        .{
            .calls = &.{toolCall("c", "agent__spawn", "{\"title\":\"three\",\"prompt\":\"third\"}")},
            .finish = .tool_calls,
            .gate = &gates[0],
            .prompt = "first",
        },
        // 5
        .{ .text = &.{"waiting for three"}, .prompt = "first" },
        // 6: agent 3
        .{ .text = &.{"three done"}, .gate = &gates[1], .prompt = "third" },
        // 7: agent 1, woken by job 3
        .{ .text = &.{"one done"}, .gate = &gates[2], .prompt = "first" },
        // 8, 9: the root, woken by jobs 2 and 1
        .{ .text = &.{"noted"}, .prompt = "go" },
        .{ .text = &.{"noted"}, .prompt = "go" },
        // 10: agent 3, sent to by the root
        .{ .text = &.{"three again"}, .prompt = "third" },
        // 11: the root, woken by job 4
        .{ .text = &.{"noted again"}, .prompt = "go" },
    }, options);
    defer harness.deinit();
    defer for (&gates) |*gate| gate.set(io);
    kinds.spawner = harness.core.spawner();

    try harness.submit("go");
    for (&gates, owner_asked) |*gate, step| {
        try harness.script.waitForStep(step);
        gate.set(io);
    }
    try harness.script.waitForCount(10);
    try harness.waitIdle(harness.core.id);
    const sent = harness.core.sendFrom(arena, harness.core.id, &.{3}, "again", false);
    try testing.expectEqualStrings("job 4 tracks agent 3", sent.text);
    try harness.script.waitForCount(12);
    try harness.waitIdle(harness.core.id);

    const s0 = UnloadDir.sid;
    const s1 = UnloadDir.sid ++ "/1";
    const s3 = UnloadDir.sid ++ "/3";
    try testing.expectEqual(unload == .immediately, try harness.waitUnloaded(s1, unload == .immediately));
    try testing.expectEqual(unload == .immediately, try harness.waitUnloaded(s3, unload == .immediately));

    const Op = enum { wait, interrupt, stop, send };
    const Row = struct { op: Op, caller: ?[]const u8, target: u32, text: []const u8, is_error: bool };
    const rows = [_]Row{
        .{ .op = .wait, .caller = null, .target = 0, .text = "agent 0 finished\n\nnoted again", .is_error = false },
        .{ .op = .wait, .caller = null, .target = 1, .text = "agent 1 finished\n\none done", .is_error = false },
        .{ .op = .wait, .caller = null, .target = 3, .text = "agent 3 finished\n\nthree again", .is_error = false },
        .{ .op = .wait, .caller = s0, .target = 1, .text = "agent 1 finished\n\none done", .is_error = false },
        .{ .op = .wait, .caller = s0, .target = 3, .text = "agent 3 finished\n\nthree again", .is_error = false },
        .{ .op = .wait, .caller = s1, .target = 3, .text = "agent 3 finished\n\nthree again", .is_error = false },
        .{ .op = .wait, .caller = s0, .target = 0, .text = "an agent cannot wait on itself", .is_error = true },
        .{ .op = .wait, .caller = s1, .target = 1, .text = "an agent cannot wait on itself", .is_error = true },
        .{ .op = .wait, .caller = s1, .target = 0, .text = notBelow(0, 1), .is_error = true },
        .{ .op = .wait, .caller = s1, .target = 2, .text = notBelow(2, 1), .is_error = true },
        .{ .op = .wait, .caller = s3, .target = 1, .text = notBelow(1, 3), .is_error = true },
        .{ .op = .wait, .caller = s3, .target = 0, .text = notBelow(0, 3), .is_error = true },
        .{ .op = .wait, .caller = null, .target = 9, .text = "there is no agent 9", .is_error = true },
        .{ .op = .interrupt, .caller = null, .target = 2, .text = "agent 2 has no run", .is_error = false },
        .{ .op = .interrupt, .caller = s0, .target = 0, .text = "agent 0 has no run", .is_error = false },
        .{ .op = .interrupt, .caller = s0, .target = 1, .text = "agent 1 has no run", .is_error = false },
        .{ .op = .interrupt, .caller = s0, .target = 3, .text = "agent 3 has no run", .is_error = false },
        .{ .op = .interrupt, .caller = s1, .target = 1, .text = "agent 1 has no run", .is_error = false },
        .{ .op = .interrupt, .caller = s1, .target = 3, .text = "agent 3 has no run", .is_error = false },
        .{ .op = .interrupt, .caller = s1, .target = 0, .text = notBelow(0, 1), .is_error = true },
        .{ .op = .interrupt, .caller = s1, .target = 2, .text = notBelow(2, 1), .is_error = true },
        .{ .op = .stop, .caller = s0, .target = 0, .text = "stopped agent 0", .is_error = false },
        .{ .op = .stop, .caller = s0, .target = 1, .text = "stopped agent 1", .is_error = false },
        .{ .op = .stop, .caller = s0, .target = 3, .text = "stopped agent 3", .is_error = false },
        .{ .op = .stop, .caller = s1, .target = 3, .text = "stopped agent 3", .is_error = false },
        .{ .op = .stop, .caller = s1, .target = 1, .text = "stopped agent 1", .is_error = false },
        .{ .op = .stop, .caller = s1, .target = 0, .text = notBelow(0, 1), .is_error = true },
        .{ .op = .stop, .caller = s1, .target = 2, .text = notBelow(2, 1), .is_error = true },
        .{ .op = .stop, .caller = s3, .target = 1, .text = notBelow(1, 3), .is_error = true },
        .{ .op = .stop, .caller = null, .target = 0, .text = "stopped agent 0", .is_error = false },
        .{ .op = .stop, .caller = null, .target = 1, .text = "stopped agent 1", .is_error = false },
        .{ .op = .stop, .caller = null, .target = 3, .text = "stopped agent 3", .is_error = false },
        .{
            .op = .send,
            .caller = s0,
            .target = 0,
            .text = "not sent to agent 0: agent 0 is this agent",
            .is_error = true,
        },
        .{
            .op = .send,
            .caller = s1,
            .target = 1,
            .text = "not sent to agent 1: agent 1 is this agent",
            .is_error = true,
        },
        .{
            .op = .send,
            .caller = s1,
            .target = 2,
            .text = "not sent to agent 2: " ++ comptime notBelow(2, 1),
            .is_error = true,
        },
        .{
            .op = .send,
            .caller = s1,
            .target = 0,
            .text = "not sent to agent 0: " ++ comptime notBelow(0, 1),
            .is_error = true,
        },
    };
    for (rows) |row| {
        var abort: Latch = .{};
        const result = switch (row.op) {
            .wait => harness.core.waitFrom(arena, row.caller, row.target, &abort),
            .interrupt => harness.core.interruptFrom(arena, row.caller, row.target, null),
            .stop => harness.core.stopFrom(arena, row.caller, row.target),
            .send => harness.core.sendFrom(arena, row.caller, &.{row.target}, "hi", true),
        };
        testing.expectEqualStrings(row.text, result.text) catch |err| {
            std.debug.print("{t} from {?s} on agent {d}\n", .{ row.op, row.caller, row.target });
            return err;
        };
        try testing.expectEqual(row.is_error, result.is_error);
    }
    try testing.expectEqual(12, harness.script.count());
}

fn notBelow(comptime agent: u32, comptime above: u32) []const u8 {
    return std.fmt.comptimePrint("not allowed: agent {d} is not below agent {d}", .{ agent, above });
}

test "agent__message with interrupt steers a running child agent" {
    var seeds: helpers.Sim.Seeds = .selected;
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = sim.io(0);
        var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        var kinds: tools.agent.Agents = .{};
        const registry = try agentRegistry(arena, &kinds);
        var options = testOptions(&.{});
        options.registry = &registry;
        var child_asked: std.Io.Event = .unset;
        var harness: Harness = undefined;
        try harness.initOptions(io, &.{
            .{
                .calls = &.{toolCall("a", "agent__spawn", "{\"title\":\"d\",\"prompt\":\"work\"}")},
                .finish = .tool_calls,
                .prompt = "go",
            },
            .{
                .calls = &.{toolCall("m", "agent__message", "{\"to\":1,\"text\":\"turn\",\"interrupt\":true}")},
                .finish = .tool_calls,
                .gate = &child_asked,
                .prompt = "go",
            },
            .{ .wait_for_abort = true, .prompt = "work" },
            .{ .text = &.{"steered"}, .prompt = "work" },
            .{ .text = &.{"sent"}, .prompt = "go" },
            .{ .text = &.{"thanks"}, .prompt = "go" },
        }, options);
        defer harness.deinit();
        defer child_asked.set(io);
        kinds.spawner = harness.core.spawner();

        try harness.submit("go");
        try harness.script.waitForStep(2);
        child_asked.set(io);
        try harness.script.waitForCount(6);
        try harness.waitIdle(harness.core.id);

        try testing.expect(!try failedCall(&harness.log, "m"));
        const steered = harness.script.answered(3).?.messages;
        const sent: provider.Prompt = .{ .text = "turn", .from = harness.core.id };
        try testing.expectEqualDeep(sent, steered[steered.len - 1].user);
        const woken = harness.script.answered(5).?.messages;
        try testing.expectEqualStrings("agent 1 finished\n\nsteered", woken[woken.len - 1].event.text);
        try testing.expectEqual(1, harness.log.count(.agent_start));
        try testing.expectEqual(0, harness.log.count(.notice));
    }
}

test "agent__interrupt ends a child agent's run and returns its queued prompts" {
    var seeds: helpers.Sim.Seeds = .selected;
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = sim.io(0);
        var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        var jobs: Jobs = .init(testing.allocator, io);
        defer jobs.deinit();
        var kinds: tools.agent.Agents = .{};
        const registry = try agentRegistry(arena, &kinds);
        var options = testOptions(&.{});
        options.registry = &registry;
        options.jobs = &jobs;

        var harness: Harness = undefined;
        try harness.initOptions(io, &.{
            .{
                .calls = &.{toolCall("a", "agent__spawn", "{\"title\":\"one\",\"prompt\":\"first\"}")},
                .finish = .tool_calls,
                .prompt = "go",
            },
            .{ .text = &.{"waiting"}, .prompt = "go" },
            .{ .text = &.{"working"}, .wait_for_abort = true, .prompt = "first" },
            .{ .calls = &.{toolCall("i", "agent__interrupt", "{\"agent\":1}")}, .finish = .tool_calls, .prompt = "go" },
            .{ .text = &.{"done"}, .prompt = "go" },
            .{ .text = &.{"noted"}, .prompt = "go" },
        }, options);
        defer harness.deinit();
        harness.log.skip = helpers.isActionState;
        kinds.spawner = harness.core.spawner();

        try harness.submit("go");
        try harness.script.waitForStep(2);
        try harness.log.waitForState("s", .idle);
        const typed: Request.Method = .{ .send_prompt = .{
            .agent = try testing.allocator.dupe(u8, "s/1"),
            .text = try testing.allocator.dupe(u8, "typed"),
        } };
        try testing.expectEqual(.ok, try harness.roundTrip(typed));
        try harness.submit("go");
        try harness.script.waitForStep(4);

        const results = harness.script.answered(4).?.messages;
        const interrupted = for (results) |msg| {
            if (msg == .tool_result and std.mem.eql(u8, msg.tool_result.call_id, "i")) break msg.tool_result;
        } else return error.MissingToolResult;
        try testing.expectEqualStrings(
            "interrupted agent 1. These prompts were in its queue:\n\ntyped",
            interrupted.text,
        );
        try testing.expect(!try failedCall(&harness.log, "i"));
        try harness.waitQuiescent("s/1");
    }
}

test "stop action on an idle agent stops its bash job and the child agent whose work it owns" {
    const io = testing.io;
    try stopRequest(io, .never);
    try stopRequest(io, .immediately);
}

fn stopRequest(io: std.Io, unload: Core.Unload) !void {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var dir = try tools.TestDir.init(io);
    defer dir.deinit();
    try testing.expect(!dir.call("bash", .{ .command = "mkfifo gate", .timeout = 10, .cwd = dir.root }).is_error);
    var jobs: Jobs = .init(testing.allocator, io);
    defer jobs.deinit();
    var kinds: tools.agent.Agents = .{};
    const registry = try agentRegistry(arena, &kinds);
    var options = testOptions(&.{});
    options.registry = &registry;
    options.cwd = dir.root;
    options.environ = testing.environ;
    options.jobs = &jobs;
    var store = try UnloadDir.init(io, &options, unload);
    defer store.deinit();
    const bash_call = try std.json.Stringify.valueAlloc(
        arena,
        .{ .command = "read < gate", .cwd = dir.root, .background = true },
        .{},
    );

    var harness: Harness = undefined;
    try harness.initOptions(io, &.{
        // 0, 1: the root starts a bash job and agent 1
        .{ .calls = &.{toolCall("b", "bash", bash_call)}, .finish = .tool_calls, .prompt = "go" },
        .{
            .calls = &.{toolCall("a", "agent__spawn", "{\"title\":\"one\",\"prompt\":\"first\"}")},
            .finish = .tool_calls,
            .prompt = "go",
        },
        // 2
        .{ .text = &.{"waiting"}, .prompt = "go" },
        // 3: agent 1
        .{ .text = &.{"working"}, .wait_for_abort = true, .prompt = "first" },
    }, options);
    defer harness.deinit();
    harness.log.skip = helpers.isActionState;
    kinds.spawner = harness.core.spawner();

    try harness.submit("go");
    try harness.script.waitForStep(3);
    try harness.log.waitForState(UnloadDir.sid, .idle);
    try testing.expectEqual(2, jobs.running());

    const stop: Request.Method = .{ .run_action = .{
        .agent = try testing.allocator.dupe(u8, UnloadDir.sid),
        .name = try testing.allocator.dupe(u8, "stop"),
    } };
    try testing.expectEqual(.ok, try harness.roundTrip(stop));
    try harness.waitQuiescent(UnloadDir.sid ++ "/1");
    try harness.waitQuiescent(UnloadDir.sid);
    try testing.expectEqual(0, jobs.running());
    try testing.expectEqual(4, harness.script.count());
}

test "spawnFrom and agent__spawn accept optional cwd and reject invalid directories" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(io, "root", .default_dir);
    try tmp.dir.createDir(io, "other", .default_dir);
    {
        var f = try tmp.dir.createFile(io, "plain.txt", .{});
        f.close(io);
    }

    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root_dir = try tmp.dir.openDir(io, "root", .{});
    defer root_dir.close(io);
    const root_real = root_buf[0..try root_dir.realPath(io, &root_buf)];

    var other_buf: [std.fs.max_path_bytes]u8 = undefined;
    const other_dir = try tmp.dir.openDir(io, "other", .{});
    defer other_dir.close(io);
    const other_real = other_buf[0..try other_dir.realPath(io, &other_buf)];

    const PlaceMaker = struct {
        const Self = @This();
        gpa: std.mem.Allocator,
        fn build(raw: *anyopaque, cwd: []const u8) anyerror!*Place {
            const self: *Self = @ptrCast(@alignCast(raw));
            const place = try self.gpa.create(Place);
            errdefer self.gpa.destroy(place);
            place.* = .{ .cwd = try self.gpa.dupe(u8, cwd) };
            return place;
        }
        fn destroy(raw: *anyopaque, place: *Place) void {
            const self: *Self = @ptrCast(@alignCast(raw));
            self.gpa.free(place.cwd);
            self.gpa.destroy(place);
        }
    };

    var maker: PlaceMaker = .{ .gpa = testing.allocator };
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var kinds: tools.agent.Agents = .{};
    const registry = try agentRegistry(arena, &kinds);

    var options = testOptions(&.{});
    options.cwd = root_real;
    options.registry = &registry;
    options.places = .{ .ctx = &maker, .build = PlaceMaker.build, .free = PlaceMaker.destroy };

    var harness: Harness = undefined;
    try harness.initOptions(io, &.{
        .{ .text = &.{"from-other"}, .prompt = "p-other" },
        .{ .text = &.{"root-done"} },
    }, options);
    defer harness.deinit();
    kinds.spawner = harness.core.spawner();

    const missing = harness.core.spawnFrom(arena, harness.core.id, "bad", null, "p", "../missing");
    try testing.expect(missing == .err);
    try testing.expect(std.mem.find(u8, missing.err, "no such directory") != null);

    const not_dir = harness.core.spawnFrom(arena, harness.core.id, "bad", null, "p", "../plain.txt");
    try testing.expect(not_dir == .err);
    try testing.expect(std.mem.find(u8, not_dir.err, "not a directory") != null);

    const ok = harness.core.spawnFrom(arena, harness.core.id, "in other", null, "p-other", "../other");
    try testing.expect(ok == .ok);
    try testing.expectEqual(@as(u32, 1), ok.ok.number);
    try harness.waitQuiescent("s/1");
    try harness.waitQuiescent(harness.core.id);

    const child_place = harness.core.enterPlaceOf("s/1").?;
    defer harness.core.leave(child_place);
    try testing.expectEqualStrings(other_real, child_place.cwd);
    try testing.expectEqualStrings(root_real, harness.core.root.place.cwd);
}

test "stop action returns queued prompt text only to the sending UI" {
    var seeds: helpers.Sim.Seeds = .selected;
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = sim.io(0);
        var harness: Harness = undefined;
        try harness.init(io, &.{
            .{ .text = &.{"working"}, .wait_for_abort = true, .prompt = "first" },
        });
        defer harness.deinit();
        harness.log.skip = helpers.isActionState;

        var other_log: EventLog = .{ .io = io, .skip = helpers.isActionState };
        defer other_log.deinit();
        const other = try harness.core.connect(other_log.deliveries(), null);
        defer other.close();
        try testing.expect(other.requests().send(.{ .id = 1, .method = .{ .attach = .{} } }));
        try testing.expect(other.requests().send(.{
            .id = 2,
            .method = .{ .subscribe = .{ .agent = try testing.allocator.dupe(u8, "s") } },
        }));
        try other_log.waitFor(.response, 2);

        try harness.submit("first");
        try harness.log.waitFor(.text_delta, 1);
        try harness.submit("queued text");
        try harness.log.waitFor(.queued_prompt, 1);
        try other_log.waitFor(.queued_prompt, 1);

        const stop: Request.Method = .{ .run_action = .{
            .agent = try testing.allocator.dupe(u8, "s"),
            .name = try testing.allocator.dupe(u8, "stop"),
        } };
        try testing.expectEqual(.ok, try harness.roundTrip(stop));
        try harness.log.waitFor(.prompts_returned, 1);
        try other_log.waitFor(.prompts_returned, 1);
        harness.log.collect();
        other_log.collect();

        const Returned = @FieldType(protocol.Message, "prompts_returned");
        var sender_returned: ?Returned = null;
        for (harness.log.events.items) |event| {
            if (event == .prompts_returned) sender_returned = event.prompts_returned;
        }
        var other_returned: ?Returned = null;
        for (other_log.events.items) |event| {
            if (event == .prompts_returned) other_returned = event.prompts_returned;
        }
        try testing.expectEqualStrings("queued text", sender_returned.?.text);
        try testing.expectEqual(@as(u32, 1), sender_returned.?.count);
        try testing.expectEqualStrings("", other_returned.?.text);
        try testing.expectEqual(@as(u32, 1), other_returned.?.count);
    }
}

test "root messaging a grandchild tracks the grandchild with a job without waking its parent" {
    var seeds: helpers.Sim.Seeds = .selected;
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = sim.io(0);
        try grandchildMessage(io, .never);
        try grandchildMessage(io, .immediately);
    }
}

fn grandchildMessage(io: std.Io, unload: Core.Unload) !void {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var jobs: Jobs = .init(testing.allocator, io);
    defer jobs.deinit();
    var kinds: tools.agent.Agents = .{};
    const registry = try agentRegistry(arena, &kinds);
    var options = testOptions(&.{});
    options.registry = &registry;
    options.jobs = &jobs;
    var store = try UnloadDir.init(io, &options, unload);
    defer store.deinit();

    var gate: std.Io.Event = .unset;
    var harness: Harness = undefined;
    try harness.initOptions(io, &.{
        // 0: child 1 initial spawn prompt
        .{ .text = &.{"c1 ready"}, .prompt = "init child" },
        // 1: root woken by child 1's initial spawn job
        .{ .text = &.{"c1 noted"} },
        // 2: grandchild 2 initial spawn prompt
        .{ .text = &.{"g2 ready"}, .prompt = "init grand" },
        // 3: child 1 woken by grandchild 2's initial spawn job
        .{ .text = &.{"g2 noted"}, .prompt = "init child" },
        // 4: root messages grandchild 2 directly
        .{
            .calls = &.{toolCall("m", "agent__message", "{\"to\":2,\"text\":\"direct to g\"}")},
            .finish = .tool_calls,
            .prompt = "go",
        },
        // 5: root ends turn waiting on its job for grandchild 2
        .{ .text = &.{"waiting"}, .prompt = "go" },
        // 6: grandchild 2 answers after root finishes step 5
        .{ .text = &.{"grandchild answer"}, .gate = &gate, .prompt = "init grand" },
        // 7: root wakes with grandchild 2's reply
        .{ .text = &.{"got grandchild"}, .prompt = "go" },
    }, options);
    defer harness.deinit();
    defer gate.set(io);
    harness.log.skip = helpers.isActionState;
    kinds.spawner = harness.core.spawner();

    try testing.expectEqual(
        @as(u32, 1),
        harness.core.spawnFrom(arena, UnloadDir.sid, "child", null, "init child", null).ok.number,
    );
    try harness.waitQuiescent(UnloadDir.sid ++ "/1");
    try harness.waitQuiescent(UnloadDir.sid);
    try testing.expectEqual(
        @as(u32, 2),
        harness.core.spawnFrom(arena, UnloadDir.sid ++ "/1", "grandchild", null, "init grand", null).ok.number,
    );
    try harness.waitQuiescent(UnloadDir.sid ++ "/2");
    try harness.waitQuiescent(UnloadDir.sid ++ "/1");
    try harness.waitQuiescent(UnloadDir.sid);

    try harness.submit("go");
    try harness.script.waitForStep(5);
    gate.set(io);
    try harness.script.waitForCount(8);
    try harness.waitQuiescent(UnloadDir.sid);
    try harness.waitQuiescent(UnloadDir.sid ++ "/2");

    const msg_res = harness.script.answered(5).?.messages;
    try testing.expectEqualStrings("job 3 tracks agent 2", msg_res[msg_res.len - 1].tool_result.text);
    // Parent (agent 1) was not woken by root->grandchild message: total requests == 8.
    try testing.expectEqual(@as(usize, 8), harness.script.count());
}

test "stop on an agent stops the agents whose work it owns, and interrupt leaves them running" {
    var seeds: helpers.Sim.Seeds = .selected;
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = sim.io(0);
        for ([_]Core.Unload{ .never, .immediately }) |unload| {
            try stopReach(io, unload, .stop);
            try stopReach(io, unload, .interrupt);
        }
    }
}

fn stopReach(io: std.Io, unload: Core.Unload, first: enum { stop, interrupt }) !void {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var jobs: Jobs = .init(testing.allocator, io);
    defer jobs.deinit();
    var kinds: tools.agent.Agents = .{};
    const registry = try agentRegistry(arena, &kinds);
    var options = testOptions(&.{});
    options.registry = &registry;
    options.jobs = &jobs;
    var store = try UnloadDir.init(io, &options, unload);
    defer store.deinit();

    // A job's end must come after its owner's request, or that request takes it and a step is left over.
    var gate: std.Io.Event = .unset;
    var harness: Harness = undefined;
    try harness.initOptions(io, &.{
        // 0, 1: the root starts agents 1 and 2
        .{
            .calls = &.{toolCall("a", "agent__spawn", "{\"title\":\"one\",\"prompt\":\"first\"}")},
            .finish = .tool_calls,
            .prompt = "go",
        },
        .{
            .calls = &.{toolCall("b", "agent__spawn", "{\"title\":\"two\",\"prompt\":\"second\"}")},
            .finish = .tool_calls,
            .prompt = "go",
        },
        // 2
        .{ .text = &.{"waiting"}, .prompt = "go" },
        // 3: agent 2
        .{ .text = &.{"two done"}, .gate = &gate, .prompt = "second" },
        // 4, 5: agent 1 starts agent 3 and runs on
        .{
            .calls = &.{toolCall("c", "agent__spawn", "{\"title\":\"three\",\"prompt\":\"third\"}")},
            .finish = .tool_calls,
            .gate = &gate,
            .prompt = "first",
        },
        .{ .text = &.{"waiting for three"}, .wait_for_abort = true, .prompt = "first" },
        // 6: agent 3
        .{ .text = &.{"working"}, .wait_for_abort = true, .prompt = "third" },
        // 7: the root, woken by job 2
        .{ .text = &.{"noted"}, .prompt = "go" },
        // 8: agent 2 works for the user
        .{ .text = &.{"busy"}, .wait_for_abort = true, .prompt = "second" },
    }, options);
    defer harness.deinit();
    defer gate.set(io);
    harness.log.skip = helpers.isActionState;
    kinds.spawner = harness.core.spawner();

    const s0 = UnloadDir.sid;
    const s1 = UnloadDir.sid ++ "/1";
    const s2 = UnloadDir.sid ++ "/2";
    const s3 = UnloadDir.sid ++ "/3";
    try harness.submit("go");
    try harness.script.waitForStep(2);
    gate.set(io);
    for ([_]usize{ 5, 6, 7 }) |step| try harness.script.waitForStep(step);
    try harness.log.waitForState(s0, .idle);
    try harness.send(.{ .send_prompt = .{
        .agent = try testing.allocator.dupe(u8, s2),
        .text = try testing.allocator.dupe(u8, "more"),
    } });
    try harness.script.waitForStep(8);
    try harness.log.waitForState(s2, .running);

    if (first == .interrupt) {
        const interrupted = harness.core.interruptFrom(arena, null, 1, null);
        try testing.expectEqualStrings("interrupted agent 1", interrupted.text);
        try testing.expect(!interrupted.is_error);
        try harness.log.waitForState(s1, .idle);
        try testing.expectEqual(.running, harness.log.lastState(s3));
    }
    const stopped = harness.core.stopFrom(arena, null, 0);
    try testing.expectEqualStrings("stopped agent 0", stopped.text);
    for ([_][]const u8{ s3, s1, s0 }) |id| try harness.waitQuiescent(id);
    try testing.expect(harness.inspect(s2).running);

    _ = harness.core.stopFrom(arena, null, 2);
    try harness.waitQuiescent(s2);
    try testing.expectEqual(9, harness.script.count());
}

test "interrupt returns a typed prompt and an agent message in queue order, the message in its frame" {
    var seeds: helpers.Sim.Seeds = .selected;
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = sim.io(0);
        try interruptReturns(io, .never);
        try interruptReturns(io, .immediately);
    }
}

fn interruptReturns(io: std.Io, unload: Core.Unload) !void {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var jobs: Jobs = .init(testing.allocator, io);
    defer jobs.deinit();
    var kinds: tools.agent.Agents = .{};
    const registry = try agentRegistry(arena, &kinds);
    var options = testOptions(&.{});
    options.registry = &registry;
    options.jobs = &jobs;
    var store = try UnloadDir.init(io, &options, unload);
    defer store.deinit();

    var harness: Harness = undefined;
    try harness.initOptions(io, &.{
        // 0
        .{
            .calls = &.{toolCall("a", "agent__spawn", "{\"title\":\"one\",\"prompt\":\"first\"}")},
            .finish = .tool_calls,
            .prompt = "go",
        },
        // 1
        .{ .text = &.{"waiting"}, .prompt = "go" },
        // 2: agent 1
        .{ .text = &.{"working"}, .wait_for_abort = true, .prompt = "first" },
        // 3: the root, woken by job 1
        .{ .text = &.{"noted"}, .prompt = "go" },
    }, options);
    defer harness.deinit();
    harness.log.skip = helpers.isActionState;
    kinds.spawner = harness.core.spawner();

    try harness.submit("go");
    try harness.script.waitForStep(2);
    try harness.log.waitForState(UnloadDir.sid, .idle);
    const typed: Request.Method = .{ .send_prompt = .{
        .agent = try testing.allocator.dupe(u8, UnloadDir.sid ++ "/1"),
        .text = try testing.allocator.dupe(u8, "typed"),
    } };
    try testing.expectEqual(.ok, try harness.roundTrip(typed));
    const sent = harness.core.sendFrom(arena, harness.core.id, &.{1}, "from the root", false);
    try testing.expectEqualStrings("job 1 tracks agent 1", sent.text);

    var given_up: Latch = .{};
    given_up.set(io);
    const ended = harness.core.waitFrom(arena, null, 1, &given_up);
    try testing.expectEqualStrings("the wait ended before agent 1 was quiescent", ended.text);
    try testing.expect(ended.is_error);
    try testing.expectEqual(.running, harness.log.lastState(UnloadDir.sid ++ "/1"));

    var wait_arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer wait_arena.deinit();
    var never: Latch = .{};
    var waiting = try io.concurrent(Core.waitFrom, .{ harness.core, wait_arena.allocator(), null, 1, &never });
    const interrupted = harness.core.interruptFrom(arena, null, 1, null);
    try testing.expectEqualStrings(
        "interrupted agent 1. These prompts were in its queue:\n\ntyped\n\n" ++
            "<message from=\"0\">from the root</message>",
        interrupted.text,
    );
    const waited = waiting.await(io);
    try testing.expectStringStartsWith(waited.text, "agent 1 finished\n\nworking");
    try harness.script.waitForCount(4);
    try harness.waitIdle(harness.core.id);
    try testing.expectEqual(4, harness.script.count());
}

test "a prompt queued on a child agent at run end keeps its owner job active until the next run finishes" {
    var seeds: helpers.Sim.Seeds = .selected;
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = sim.io(0);
        var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        var jobs: Jobs = .init(testing.allocator, io);
        defer jobs.deinit();
        var kinds: tools.agent.Agents = .{};
        const registry = try agentRegistry(arena, &kinds);
        var options = testOptions(&.{});
        options.registry = &registry;
        options.jobs = &jobs;
        var store = try UnloadDir.init(io, &options, .immediately);
        defer store.deinit();

        var child_hold: std.Io.Event = .unset;
        var harness: Harness = undefined;
        try harness.initOptions(io, &.{
            .{
                .calls = &.{toolCall("a", "agent__spawn", "{\"title\":\"one\",\"prompt\":\"first\"}")},
                .finish = .tool_calls,
                .prompt = "go",
            },
            .{ .text = &.{"waiting"}, .prompt = "go" },
            .{ .text = &.{"part one"}, .gate = &child_hold, .prompt = "first" },
            .{ .text = &.{"part two"}, .prompt = "first" },
            .{ .text = &.{"owner done"}, .prompt = "go" },
        }, options);
        defer harness.deinit();
        defer child_hold.set(io);
        harness.log.skip = helpers.isActionState;
        kinds.spawner = harness.core.spawner();

        try harness.submit("go");
        try harness.script.waitForStep(2);
        try harness.log.waitForState(UnloadDir.sid, .idle);

        const follow: Request.Method = .{ .send_prompt = .{
            .agent = try testing.allocator.dupe(u8, UnloadDir.sid ++ "/1"),
            .text = try testing.allocator.dupe(u8, "follow up"),
        } };
        try testing.expectEqual(.ok, try harness.roundTrip(follow));
        child_hold.set(io);
        try harness.script.waitForCount(5);
        try harness.waitQuiescent(UnloadDir.sid);
        try harness.log.waitFor(.job_end, 1);
        harness.log.collect();

        const woken = harness.script.answered(4).?.messages;
        try testing.expectEqualDeep(
            Message{ .event = .{ .source = "agent__spawn", .text = "agent 1 finished\n\npart two" } },
            woken[woken.len - 1],
        );
        var ends: usize = 0;
        for (harness.log.events.items) |event| {
            if (event == .job_end and std.mem.eql(u8, event.job_end.id, UnloadDir.sid ++ "/1")) ends += 1;
        }
        try testing.expectEqual(@as(usize, 1), ends);
    }
}

test "interrupting a running agent leaves its running bash job alive" {
    const io = testing.io;
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var dir = try tools.TestDir.init(io);
    defer dir.deinit();
    try testing.expect(!dir.call("bash", .{ .command = "mkfifo gate", .timeout = 10, .cwd = dir.root }).is_error);
    var jobs: Jobs = .init(testing.allocator, io);
    defer jobs.deinit();
    var kinds: tools.agent.Agents = .{};
    const registry = try agentRegistry(arena, &kinds);
    var options = testOptions(&.{});
    options.registry = &registry;
    options.cwd = dir.root;
    options.environ = testing.environ;
    options.jobs = &jobs;
    const bash_call = try std.json.Stringify.valueAlloc(
        arena,
        .{ .command = "read < gate", .cwd = dir.root, .background = true },
        .{},
    );

    var harness: Harness = undefined;
    try harness.initOptions(io, &.{
        .{ .calls = &.{toolCall("b", "bash", bash_call)}, .finish = .tool_calls, .prompt = "go" },
        .{ .text = &.{"still running"}, .wait_for_abort = true, .prompt = "go" },
    }, options);
    defer harness.deinit();
    harness.log.skip = helpers.isActionState;
    kinds.spawner = harness.core.spawner();

    try harness.submit("go");
    try harness.script.waitForStep(1);
    try testing.expectEqual(@as(usize, 1), jobs.running());

    const interrupted = harness.core.interruptFrom(arena, null, 0, null);
    try testing.expect(!interrupted.is_error);
    try testing.expectEqualStrings("interrupted agent 0", interrupted.text);
    try harness.log.waitForState("s", .idle);
    try testing.expectEqual(@as(usize, 1), jobs.running());

    const stopped = harness.core.stopFrom(arena, null, 0);
    try testing.expect(!stopped.is_error);
    try harness.waitQuiescent("s");
    try testing.expectEqual(@as(usize, 0), jobs.running());
}

test "readHistory and setTitle work on an unloaded quiescent child agent" {
    var seeds: helpers.Sim.Seeds = .selected;
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = sim.io(0);
        var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        var jobs: Jobs = .init(testing.allocator, io);
        defer jobs.deinit();
        var kinds: tools.agent.Agents = .{};
        const registry = try agentRegistry(arena, &kinds);
        var options = testOptions(&.{});
        options.registry = &registry;
        options.jobs = &jobs;
        var store = try UnloadDir.init(io, &options, .immediately);
        defer store.deinit();

        var gate: std.Io.Event = .unset;
        var harness: Harness = undefined;
        try harness.initOptions(io, &.{
            .{
                .calls = &.{toolCall("a", "agent__spawn", "{\"title\":\"one\",\"prompt\":\"hello\"}")},
                .finish = .tool_calls,
                .prompt = "go",
            },
            .{ .text = &.{"waiting"}, .prompt = "go" },
            .{ .text = &.{"child reply"}, .gate = &gate, .prompt = "hello" },
            .{ .text = &.{"noted"}, .prompt = "go" },
            .{ .text = &.{"second reply"}, .prompt = "hello" },
            .{ .text = &.{"noted 2"}, .prompt = "go" },
        }, options);
        defer harness.deinit();
        defer gate.set(io);
        harness.log.skip = helpers.isActionState;
        kinds.spawner = harness.core.spawner();

        const child_id = UnloadDir.sid ++ "/1";
        try harness.submit("go");
        try harness.script.waitForStep(1);
        gate.set(io);
        try harness.script.waitForCount(4);
        try harness.waitIdle(harness.core.id);
        try testing.expect(try harness.waitUnloaded(child_id, true));

        const entries = (try harness.core.readHistory(arena, child_id, null, false)).?;
        try testing.expectEqual(@as(usize, 2), entries.len);
        try testing.expectEqualStrings("child reply", entries[1].body.assistant.text);

        try harness.core.setTitle(child_id, "renamed while unloaded");
        const sent = harness.core.sendFrom(arena, UnloadDir.sid, &.{1}, "again", false);
        try testing.expect(!sent.is_error);
        try harness.script.waitForCount(6);
        try harness.waitIdle(harness.core.id);
        try testing.expect(try harness.waitUnloaded(child_id, true));
        try testing.expect(!harness.core.sessionWith(child_id).?.unrecorded.load(.acquire));
    }
}

test "stopping a quiescent child preserves its finished wait outcome and a second run clears prior failure" {
    var seeds: helpers.Sim.Seeds = .selected;
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = sim.io(0);
        var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();

        var jobs: tools.job.Jobs = .init(testing.allocator, io);
        defer jobs.deinit();
        var kinds: tools.agent.Agents = .{};
        const registry = try agentRegistry(arena, &kinds);
        var options = testOptions(&.{});
        options.registry = &registry;
        options.jobs = &jobs;

        var harness: Harness = undefined;
        try harness.initOptions(io, &.{
            .{
                .calls = &.{toolCall("a", "agent__spawn", "{\"title\":\"one\",\"prompt\":\"first\"}")},
                .finish = .tool_calls,
                .prompt = "go",
            },
            .{ .text = &.{"waiting"}, .prompt = "go" },
            .{ .fail = error.Provider, .detail = "boom", .hold = true, .prompt = "first" },
            .{ .text = &.{"saw fail"}, .prompt = "go" },
            .{ .text = &.{"recovered"}, .prompt = "first" },
            .{ .text = &.{"saw ok"}, .prompt = "go" },
        }, options);
        defer harness.deinit();
        harness.log.skip = helpers.isActionState;
        kinds.spawner = harness.core.spawner();

        try harness.runAndWake("go");
        try harness.script.waitForCount(4);
        try harness.waitIdle(harness.core.id);

        var abort: Latch = .{};
        const first_wait = harness.core.waitFrom(arena, null, 1, &abort);
        try testing.expect(first_wait.is_error);

        const sent = harness.core.sendFrom(arena, harness.core.id, &.{1}, "retry", false);
        try testing.expect(!sent.is_error);
        try testing.expectEqualStrings(
            "{\"recipients\":[{\"number\":1,\"agent\":\"s/1\",\"job\":2,\"sent\":true}]}",
            sent.details_json,
        );
        try harness.script.waitForCount(6);
        try harness.waitIdle(harness.core.id);

        const second_wait = harness.core.waitFrom(arena, null, 1, &abort);
        try testing.expect(!second_wait.is_error);
        try testing.expect(std.mem.find(u8, second_wait.text, "recovered") != null);

        const stop_res = harness.core.stopFrom(arena, null, 1);
        try testing.expect(!stop_res.is_error);
        const after_stop = harness.core.waitFrom(arena, null, 1, &abort);
        try testing.expect(!after_stop.is_error);
        try testing.expect(std.mem.find(u8, after_stop.text, "recovered") != null);
    }
}

test "an interrupted agent becomes quiescent after its remaining background job finishes" {
    var seeds: helpers.Sim.Seeds = .selected;
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = sim.io(0);
        var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();

        var jobs: tools.job.Jobs = .init(testing.allocator, io);
        defer jobs.deinit();
        var job_gate: std.Io.Event = .unset;
        const Runner = struct {
            const Self = @This();
            io: std.Io,
            gate: *std.Io.Event,
            fn run(_: tools.job.Jobs.Handle, ctx: *anyopaque) tools.job.Jobs.Outcome {
                const self: *Self = @ptrCast(@alignCast(ctx));
                self.gate.waitUncancelable(self.io);
                return .{ .status = .completed, .text = "ok" };
            }
            fn deinit(_: std.mem.Allocator, _: std.Io, _: *anyopaque) void {}
        };
        var runner: Runner = .{ .io = io, .gate = &job_gate };

        var turn_gate: std.Io.Event = .unset;
        var harness: Harness = undefined;
        try harness.initOptions(io, &.{
            .{ .text = &.{"running"}, .gate = &turn_gate },
        }, blk: {
            var opts = testOptions(&.{});
            opts.jobs = &jobs;
            break :blk opts;
        });
        defer harness.deinit();
        defer job_gate.set(io);
        defer turn_gate.set(io);

        const job_id = try jobs.startTask(harness.core.id, .{
            .tool = "bg",
            .label = "bg",
            .started = std.Io.Clock.awake.now(io),
            .state = &runner,
            .run = Runner.run,
            .deinit = Runner.deinit,
        });
        try testing.expect(job_id > 0);

        try harness.submit("go");
        try harness.script.waitForStep(0);
        _ = harness.core.interruptFrom(arena, null, 0, null);
        turn_gate.set(io);
        try harness.waitIdle(harness.core.id);
        try testing.expect(!harness.inspect(harness.core.id).quiescent);

        job_gate.set(io);
        try harness.waitQuiescent(harness.core.id);
        try testing.expect(harness.inspect(harness.core.id).quiescent);
    }
}

test "a message reaches a running child agent, a message to an unknown number fails, and job stop ends a child agent" {
    var seeds: helpers.Sim.Seeds = .selected;
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = sim.io(0);
        var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        var tmp = try helpers.TempDir.init(io);
        defer tmp.cleanup();
        var jobs: Jobs = .init(testing.allocator, io);
        defer jobs.deinit();
        var kinds: tools.agent.Agents = .{};
        const registry = try agentRegistry(arena, &kinds);
        var options = testOptions(&.{});
        options.registry = &registry;
        options.session_id = "20260102T030405-0123abcd";
        options.session_dir = tmp.dir;
        options.jobs = &jobs;

        var allow_step2: std.Io.Event = .unset;
        var harness: Harness = undefined;
        try harness.initOptions(io, &.{
            .{
                .calls = &.{toolCall("a1", "agent__spawn", "{\"title\":\"hold\",\"prompt\":\"hold on\"}")},
                .finish = .tool_calls,
                .prompt = "go",
            },
            .{ .text = &.{"holding"}, .hold = true, .prompt = "hold on" },
            .{
                .calls = &.{
                    toolCall("m_run", "agent__message", "{\"to\":1,\"text\":\"still there?\"}"),
                    toolCall("m_bad", "agent__message", "{\"to\":99,\"text\":\"missing\"}"),
                },
                .finish = .tool_calls,
                .gate = &allow_step2,
                .prompt = "go",
            },
            .{
                .calls = &.{toolCall("s1", "job__stop", "{\"id\":1}")},
                .finish = .tool_calls,
                .prompt = "go",
            },
            .{ .text = &.{"stopped"}, .prompt = "go" },
            .{ .text = &.{"done"}, .prompt = "go" },
        }, options);
        defer harness.deinit();
        kinds.spawner = harness.core.spawner();

        try harness.submit("go");
        try harness.script.waitForCount(3);
        allow_step2.set(io);
        try harness.script.waitForCount(5);
        try harness.log.waitForRunEnds(1);
        harness.script.release();
        try harness.waitIdle(harness.core.id);

        const step3 = harness.script.answered(3).?.messages;
        var sent: ?provider.ToolResult = null;
        var missing: ?provider.ToolResult = null;
        for (step3) |msg| switch (msg) {
            .tool_result => |res| {
                if (std.mem.eql(u8, res.call_id, "m_run")) sent = res;
                if (std.mem.eql(u8, res.call_id, "m_bad")) missing = res;
            },
            else => {},
        };
        try testing.expectEqualStrings("job 1 tracks agent 1", sent.?.text);
        try testing.expectEqualStrings("not sent to agent 99: there is no agent 99", missing.?.text);
        const step4 = harness.script.answered(4).?.messages;
        try testing.expect(std.mem.find(u8, step4[step4.len - 1].tool_result.text, "stopped job 1") != null);
    }
}

test "a message to a running child agent reaches it at its next turn boundary and stays when the user recalls" {
    var seeds: helpers.Sim.Seeds = .selected;
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = sim.io(0);
        var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        var kinds: tools.agent.Agents = .{};
        const registry = try agentRegistry(arena, &kinds);
        var options = testOptions(&.{});
        options.registry = &registry;

        var child_asked: std.Io.Event = .unset;
        var harness: Harness = undefined;
        try harness.initOptions(io, &.{
            .{
                .calls = &.{toolCall("a", "agent__spawn", "{\"title\":\"one\",\"prompt\":\"work\"}")},
                .finish = .tool_calls,
                .prompt = "go",
            },
            .{ .calls = &.{toolCall("e", "echo", "{}")}, .finish = .tool_calls, .hold = true, .prompt = "work" },
            .{
                .calls = &.{toolCall("m", "agent__message", "{\"to\":1,\"text\":\"also check b\"}")},
                .finish = .tool_calls,
                .gate = &child_asked,
                .prompt = "go",
            },
            .{ .text = &.{"sent"}, .prompt = "go" },
            .{ .text = &.{"done"}, .prompt = "work" },
            .{ .text = &.{"thanks"}, .prompt = "go" },
        }, options);
        defer harness.deinit();
        defer child_asked.set(io);
        kinds.spawner = harness.core.spawner();

        try harness.submit("go");
        try harness.script.waitForCount(3);
        child_asked.set(io);
        try harness.log.waitForRunEnds(1);
        const child_id = try std.mem.concat(arena, u8, &.{ harness.core.id, "/1" });
        const mine: Request.Method = .{ .send_prompt = .{
            .agent = try testing.allocator.dupe(u8, child_id),
            .text = try testing.allocator.dupe(u8, "mine"),
        } };
        try testing.expectEqual(.ok, try harness.roundTrip(mine));
        try testing.expectEqual(.ok, try harness.roundTrip(.{ .run_action = .{
            .agent = try testing.allocator.dupe(u8, child_id),
            .name = try testing.allocator.dupe(u8, "recall"),
        } }));
        harness.script.release();
        try harness.script.waitForCount(6);
        try harness.waitIdle(harness.core.id);

        for (harness.script.answered(1).?.messages[1..]) |msg| try testing.expect(msg != .user);
        const second = harness.script.answered(4).?.messages;
        try testing.expectEqualDeep(
            Message{ .user = .{ .text = "also check b", .from = harness.core.id } },
            second[second.len - 1],
        );
        try testing.expect(second[second.len - 2] == .tool_result);
        const root = harness.script.answered(3).?.messages;
        try testing.expectEqualStrings("job 1 tracks agent 1", root[root.len - 1].tool_result.text);
    }
}

test "a child agent's message to its parent runs the parent with the prompt and makes no job" {
    var seeds: helpers.Sim.Seeds = .selected;
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = sim.io(0);
        var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        var kinds: tools.agent.Agents = .{};
        const registry = try agentRegistry(arena, &kinds);
        var options = testOptions(&.{});
        options.registry = &registry;

        var root_waits: std.Io.Event = .unset;
        var root_prompted: std.Io.Event = .unset;
        var harness: Harness = undefined;
        try harness.initOptions(io, &.{
            .{
                .calls = &.{toolCall("a", "agent__spawn", "{\"title\":\"one\",\"prompt\":\"ask\"}")},
                .finish = .tool_calls,
                .prompt = "go",
            },
            .{ .text = &.{"waiting"}, .prompt = "go" },
            .{
                .calls = &.{toolCall("m", "agent__message", "{\"to\":0,\"text\":\"which file?\"}")},
                .finish = .tool_calls,
                .gate = &root_waits,
                .prompt = "ask",
            },
            .{ .text = &.{"asked"}, .gate = &root_prompted, .prompt = "ask" },
            .{ .text = &.{"use a.zig"}, .prompt = "go" },
            .{ .text = &.{"noted"}, .prompt = "go" },
        }, options);
        defer harness.deinit();
        defer root_waits.set(io);
        defer root_prompted.set(io);
        kinds.spawner = harness.core.spawner();

        try harness.submit("go");
        try harness.log.waitForRunEnds(1);
        root_waits.set(io);
        try harness.script.waitForStep(4);
        root_prompted.set(io);
        try harness.script.waitForCount(6);
        try harness.waitIdle(harness.core.id);

        const asked = harness.script.answered(3).?.messages;
        try testing.expectEqualStrings("sent to agent 0", asked[asked.len - 1].tool_result.text);
        const prompt: Message = .{ .user = .{ .text = "which file?", .from = "s/1" } };
        var prompted = false;
        for ([_]usize{ 4, 5 }) |step| {
            for (harness.script.answered(step).?.messages) |msg| {
                if (std.meta.eql(std.meta.activeTag(msg), .user) and std.mem.eql(u8, msg.user.from, "s/1")) {
                    try testing.expectEqualDeep(prompt, msg);
                    prompted = true;
                }
            }
        }
        try testing.expect(prompted);
        try testing.expectEqual(1, harness.log.count(.job_start));
        try testing.expectEqual(6, harness.script.count());
    }
}

test "job and agent ids use separate counters and agent ids advance past existing journals on resume" {
    const io = testing.io;
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var dir = try tools.TestDir.init(io);
    defer dir.deinit();
    try testing.expect(!dir.call("bash", .{ .command = "mkfifo gate", .timeout = 10, .cwd = dir.root }).is_error);
    const sid = "20260102T030405-0123abcd";
    var pre: Journal = undefined;
    try pre.createAgent(io, dir.tmp.dir, sid, 5, "/work", .{ .parent = sid });
    pre.close();

    var jobs: Jobs = .init(testing.allocator, io);
    defer jobs.deinit();
    var kinds: tools.agent.Agents = .{};
    const registry = try agentRegistry(arena, &kinds);
    var options = testOptions(&.{});
    options.registry = &registry;
    options.session_id = sid;
    options.session_dir = dir.tmp.dir;
    options.cwd = dir.root;
    options.environ = testing.environ;
    options.jobs = &jobs;
    const bg_bash = try std.json.Stringify.valueAlloc(
        arena,
        .{ .command = "read < gate", .cwd = dir.root, .background = true },
        .{},
    );

    var harness: Harness = undefined;
    try harness.initOptions(io, &.{
        .{
            .calls = &.{
                toolCall("b1", "bash", bg_bash),
                toolCall("a1", "agent__spawn", "{\"title\":\"next\",\"prompt\":\"hi\"}"),
            },
            .finish = .tool_calls,
            .prompt = "go",
        },
        .{ .text = &.{"ok"}, .prompt = "go" },
        .{ .text = &.{"from 6"}, .hold = true, .prompt = "hi" },
        .{ .text = &.{"done"}, .prompt = "go" },
    }, options);
    defer harness.deinit();
    kinds.spawner = harness.core.spawner();

    try harness.submit("go");
    try harness.script.waitForCount(3);
    try harness.log.waitForRunEnds(1);
    harness.script.release();
    try harness.script.waitForCount(4);
    try harness.log.waitForRunEnds(2);

    const step1 = harness.script.answered(1).?.messages;
    var bash_result: ?[]const u8 = null;
    var agent_result: ?[]const u8 = null;
    for (step1) |msg| switch (msg) {
        .tool_result => |res| {
            if (std.mem.eql(u8, res.call_id, "b1")) bash_result = res.text;
            if (std.mem.eql(u8, res.call_id, "a1")) agent_result = res.text;
        },
        else => {},
    };
    // Job ids start at 1 (bash=job 1, agent=job 2) while child agent ids advance past agents/5.jsonl to agent 6.
    try testing.expect(std.mem.find(u8, bash_result orelse "", "job 1") != null);
    try testing.expect(std.mem.find(u8, agent_result orelse "", "job 2") != null);
    const woken = harness.script.answered(3).?.messages;
    try testing.expectEqualStrings(
        "agent 6 finished\n\nfrom 6",
        woken[woken.len - 1].event.text,
    );
}

test "background jobs emit lifecycle messages, attach snapshots, replay tails, and removal notices" {
    const io = testing.io;
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var dir = try tools.TestDir.init(io);
    defer dir.deinit();
    try testing.expect(!dir.call("bash", .{ .command = "mkfifo gate", .timeout = 10, .cwd = dir.root }).is_error);

    var jobs: Jobs = .init(testing.allocator, io);
    defer jobs.deinit();
    var kinds: tools.agent.Agents = .{};
    const registry = try agentRegistry(arena, &kinds);
    var options = testOptions(&.{});
    options.registry = &registry;
    options.cwd = dir.root;
    options.environ = testing.environ;
    options.jobs = &jobs;

    const first_bash = try std.json.Stringify.valueAlloc(
        arena,
        .{ .command = "echo hello-stream; read < gate", .cwd = dir.root, .background = true },
        .{},
    );

    var release_root: std.Io.Event = .unset;
    defer release_root.set(io);
    var second: EventLog = .{ .io = io };
    defer second.deinit();
    var harness: Harness = undefined;
    try harness.initOptions(io, &.{
        .{ .calls = &.{toolCall("b1", "bash", first_bash)}, .finish = .tool_calls },
        .{ .text = &.{"started first"} },
        .{ .text = &.{"woken"}, .gate = &release_root },
        .{ .text = &.{"all done"} },
    }, options);
    defer harness.deinit();
    kinds.spawner = harness.core.spawner();

    try harness.submit("go");
    try harness.log.waitFor(.job_start, 1);
    try harness.log.waitFor(.tool_output, 1);
    try harness.log.waitForRunEnds(1);

    try harness.sendFrom(second.deliveries(), .{ .attach = .{} });
    try second.waitFor(.response, 1);
    const attached = second.events.items[0].response.outcome.result.attach;
    try testing.expectEqual(@as(usize, 1), attached.snapshot.jobs.len);
    try testing.expectEqualStrings("s/1", attached.snapshot.jobs[0].id);
    try testing.expectEqualStrings("s", attached.snapshot.jobs[0].agent);
    try testing.expectEqualStrings("b1", attached.snapshot.jobs[0].call);
    try testing.expectEqualStrings("bash", attached.snapshot.jobs[0].tool);
    try testing.expect(attached.snapshot.jobs[0].status == null);
    try testing.expect(attached.snapshot.jobs[0].ended_ms == null);

    try harness.sendFrom(second.deliveries(), .{ .subscribe = .{ .agent = try testing.allocator.dupe(u8, "s") } });
    try harness.sendFrom(second.deliveries(), .{ .replay = .{ .agent = try testing.allocator.dupe(u8, "s") } });
    try second.waitFor(.replay_end, 1);
    var saw_replay_output = false;
    for (second.events.items) |ev| {
        if (ev == .tool_output and std.mem.eql(u8, ev.tool_output.call_id, "b1") and
            std.mem.find(u8, ev.tool_output.text, "hello-stream") != null)
        {
            saw_replay_output = true;
        }
    }
    try testing.expect(saw_replay_output);

    const gate = try dir.tmp.dir.openFile(io, "gate", .{ .mode = .write_only });
    try gate.writeStreamingAll(io, "\n");
    gate.close(io);
    try harness.script.waitForCount(3);

    // More ended jobs than the table keeps remove job 1, whose end event the root read.
    const Quick = struct {
        fn run(_: Jobs.Handle, _: *anyopaque) Jobs.Outcome {
            return .{ .status = .completed };
        }

        fn deinit(_: std.mem.Allocator, _: std.Io, _: *anyopaque) void {}
    };
    var state: u8 = 0;
    for (0..tools.job.max_ended_jobs) |_| {
        _ = try jobs.startTask("s", .{
            .tool = "quick",
            .label = "quick",
            .started = std.Io.Clock.awake.now(io),
            .state = &state,
            .run = Quick.run,
            .deinit = Quick.deinit,
        });
    }
    try harness.log.waitFor(.job_end, tools.job.max_ended_jobs + 1);
    try harness.log.waitFor(.job_remove, 1);
    release_root.set(io);
    try harness.script.waitForCount(4);
    try harness.log.waitForRunEnds(2);

    var saw_end1 = false;
    var saw_remove1 = false;
    for (harness.log.events.items) |ev| switch (ev) {
        .job_end => |ended| if (std.mem.eql(u8, ended.id, "s/1")) {
            saw_end1 = true;
            try testing.expectEqual(protocol.Job.Status.exited, ended.status);
            try testing.expectEqual(@as(?u32, 0), ended.code);
            try testing.expect(std.mem.find(u8, ended.result[0].bundle.plain().?, "hello-stream") != null);
        },
        .job_remove => |removed| if (std.mem.eql(u8, removed, "s/1")) {
            saw_remove1 = true;
        },
        else => {},
    };
    try testing.expect(saw_end1);
    try testing.expect(saw_remove1);
}

test "the root and a child agent are idle while their jobs run and quiescent after" {
    const io = testing.io;
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var dir = try tools.TestDir.init(io);
    defer dir.deinit();
    const fifos = dir.call("bash", .{ .command = "mkfifo gate0 gate1", .timeout = 10, .cwd = dir.root });
    try testing.expect(!fifos.is_error);

    var jobs: Jobs = .init(testing.allocator, io);
    defer jobs.deinit();
    var kinds: tools.agent.Agents = .{};
    const registry = try agentRegistry(arena, &kinds);
    var options = testOptions(&.{});
    options.registry = &registry;
    options.cwd = dir.root;
    options.environ = testing.environ;
    options.jobs = &jobs;

    const job0 = try std.json.Stringify.valueAlloc(
        arena,
        .{ .command = "read < gate0", .cwd = dir.root, .background = true },
        .{},
    );
    const job1 = try std.json.Stringify.valueAlloc(
        arena,
        .{ .command = "read < gate1", .cwd = dir.root, .background = true },
        .{},
    );
    var harness: Harness = undefined;
    try harness.initOptions(io, &.{
        .{
            .calls = &.{
                toolCall("b0", "bash", job0),
                toolCall("a1", "agent__spawn", "{\"title\":\"worker\",\"prompt\":\"work\"}"),
            },
            .finish = .tool_calls,
            .prompt = "go",
        },
        .{ .text = &.{"0 waits"}, .prompt = "go" },
        .{ .calls = &.{toolCall("b1", "bash", job1)}, .finish = .tool_calls, .prompt = "work" },
        .{ .text = &.{"1 waits"}, .prompt = "work" },
        .{ .text = &.{"1 done"}, .prompt = "work" },
        .{ .text = &.{"0 read the reply"}, .prompt = "go" },
        .{ .text = &.{"0 done"}, .prompt = "go" },
    }, options);
    defer harness.deinit();
    harness.log.skip = helpers.isActionState;
    kinds.spawner = harness.core.spawner();

    try harness.submit("go");
    try harness.log.waitForState("s/1", .idle);
    try harness.log.waitForState("s", .idle);

    const gate1 = try dir.tmp.dir.openFile(io, "gate1", .{ .mode = .write_only });
    try gate1.writeStreamingAll(io, "\n");
    gate1.close(io);
    try harness.waitQuiescent("s/1");
    try harness.script.waitForCount(6);
    try harness.log.waitForState("s", .idle);

    const gate0 = try dir.tmp.dir.openFile(io, "gate0", .{ .mode = .write_only });
    try gate0.writeStreamingAll(io, "\n");
    gate0.close(io);
    try harness.waitQuiescent("s");
    try testing.expectEqual(7, harness.script.count());
}

test "a prompt queued when a run ends starts the next run without an idle state between" {
    var seeds: helpers.Sim.Seeds = .selected;
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = sim.io(0);
        var gate: std.Io.Event = .unset;
        defer gate.set(io);
        var harness: Harness = undefined;
        try harness.init(io, &.{
            .{ .text = &.{"one"}, .gate = &gate },
            .{ .text = &.{"two"} },
        });
        defer harness.deinit();
        harness.log.skip = helpers.isActionState;

        try harness.submit("first");
        try harness.script.waitForCount(1);
        try harness.log.waitForState("s", .running);
        try harness.submit("second");
        gate.set(io);
        try harness.script.waitForCount(2);
        try harness.waitQuiescent("s");
        try harness.log.waitForState("s", .idle);

        var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena_state.deinit();
        const states = try harness.log.states(arena_state.allocator(), "s");
        const running = std.mem.findScalar(helpers.State, states, .running).?;
        const idle_idx = std.mem.findScalarPos(helpers.State, states, running, .idle).?;
        try testing.expectEqual(states.len - 1, idle_idx);
    }
}

test "an interrupt of an agent without a run is a no-op and leaves its jobs running" {
    const io = testing.io;
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var dir = try tools.TestDir.init(io);
    defer dir.deinit();
    try testing.expect(!dir.call("bash", .{ .command = "mkfifo gate", .timeout = 10, .cwd = dir.root }).is_error);

    var jobs: Jobs = .init(testing.allocator, io);
    defer jobs.deinit();
    var kinds: tools.agent.Agents = .{};
    const registry = try agentRegistry(arena, &kinds);
    var options = testOptions(&.{});
    options.registry = &registry;
    options.cwd = dir.root;
    options.environ = testing.environ;
    options.jobs = &jobs;
    const job = try std.json.Stringify.valueAlloc(
        arena,
        .{ .command = "read < gate", .cwd = dir.root, .background = true },
        .{},
    );
    var harness: Harness = undefined;
    try harness.initOptions(io, &.{
        .{ .calls = &.{toolCall("b0", "bash", job)}, .finish = .tool_calls },
        .{ .text = &.{"waits"} },
        .{ .text = &.{"done"} },
    }, options);
    defer harness.deinit();
    harness.log.skip = helpers.isActionState;
    kinds.spawner = harness.core.spawner();

    try harness.submit("go");
    try harness.script.waitForCount(2);
    try harness.waitIdle(harness.core.id);
    try harness.log.waitForState("s", .idle);
    try testing.expectEqual(
        Answered.ok,
        try harness.roundTrip(.{ .interrupt = try testing.allocator.dupe(u8, "s") }),
    );
    try testing.expectEqual(1, jobs.runningFor("s"));
    try testing.expectEqual(helpers.State.idle, harness.log.lastState("s"));

    const gate = try dir.tmp.dir.openFile(io, "gate", .{ .mode = .write_only });
    try gate.writeStreamingAll(io, "\n");
    gate.close(io);
    try harness.waitQuiescent("s");
}

test "stop_job from any client stops a running job and validates job ids" {
    const io = testing.io;
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var dir = try tools.TestDir.init(io);
    defer dir.deinit();
    try testing.expect(!dir.call("bash", .{ .command = "mkfifo gate", .timeout = 10, .cwd = dir.root }).is_error);

    var jobs: Jobs = .init(testing.allocator, io);
    defer jobs.deinit();
    var kinds: tools.agent.Agents = .{};
    const registry = try agentRegistry(arena, &kinds);
    var options = testOptions(&.{});
    options.registry = &registry;
    options.cwd = dir.root;
    options.environ = testing.environ;
    options.jobs = &jobs;

    const bg_bash = try std.json.Stringify.valueAlloc(
        arena,
        .{ .command = "read < gate", .cwd = dir.root, .background = true },
        .{},
    );
    var harness: Harness = undefined;
    try harness.initOptions(io, &.{
        .{ .calls = &.{toolCall("b1", "bash", bg_bash)}, .finish = .tool_calls },
        .{ .text = &.{"started"} },
        .{ .text = &.{"stopped"} },
    }, options);
    defer harness.deinit();
    kinds.spawner = harness.core.spawner();

    try harness.submit("go");
    try harness.log.waitFor(.job_start, 1);
    try harness.log.waitForRunEnds(1);

    try testing.expectEqual(
        Answered.invalid,
        try harness.roundTrip(.{ .stop_job = .{ .id = try testing.allocator.dupe(u8, "bad") } }),
    );
    try testing.expectEqual(
        Answered.unknown_job,
        try harness.roundTrip(.{ .stop_job = .{ .id = try testing.allocator.dupe(u8, "s/99") } }),
    );
    var other: EventLog = .{ .io = io, .skip = helpers.isState };
    defer other.deinit();
    try harness.sendFrom(other.deliveries(), .{ .stop_job = .{ .id = try testing.allocator.dupe(u8, "s/1") } });
    try other.waitFor(.response, 1);
    try testing.expect(other.events.items[0].response.outcome == .result);

    try harness.log.waitFor(.job_end, 1);
    try harness.log.waitForRunEnds(2);

    var saw_stopped = false;
    for (harness.log.events.items) |ev| {
        if (ev == .job_end and std.mem.eql(u8, ev.job_end.id, "s/1")) {
            try testing.expectEqual(protocol.Job.Status.stopped, ev.job_end.status);
            saw_stopped = true;
        }
    }
    try testing.expect(saw_stopped);
}

test "background jobs use the tool call summary for generic tools and bash, and title for agents" {
    const io = testing.io;
    const Custom = struct {
        fn render(
            _: *const tools.Tool,
            _: tools.RenderContext,
            arena: std.mem.Allocator,
            _: []const u8,
        ) std.mem.Allocator.Error!?tools.RenderedCall {
            return .{ .summary = try tools.content.text(arena, "build release artifact  in the background") };
        }

        fn exec(_: *const tools.Tool, _: tools.Context, arena: std.mem.Allocator, _: []const u8) tools.Result {
            const part = tools.content.diffPart(arena, "-old\n+new\n") catch
                return tools.plainResult(arena, "diff text", false);
            return .{
                .text = "diff text",
                .body = arena.dupe(tools.content.Part, &.{part}) catch &.{},
            };
        }
    };
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var dir = try tools.TestDir.init(io);
    defer dir.deinit();
    const sub = try dir.write("sub/marker.txt", "ok");
    const sub_dir = std.Io.Dir.path.dirname(sub).?;

    var jobs: Jobs = .init(testing.allocator, io);
    defer jobs.deinit();
    var kinds: tools.agent.Agents = .{};
    var builder: Registry.Builder = try .init(arena);
    try builder.register(kinds.tool());
    var default_agent = agents.default;
    default_agent.prompt = "sub system";
    kinds.definitions = try arena.dupe(agents.Definition, &.{default_agent});
    try builder.register(.{
        .name = "build",
        .description = "build",
        .parameters_json = "{\"type\":\"object\",\"properties\":{}}",
        .execute = Custom.exec,
        .render_call = Custom.render,
        .background = .allowed,
    });
    const registry = builder.registry();
    var options = testOptions(&.{});
    options.registry = &registry;
    options.cwd = dir.root;
    options.environ = testing.environ;
    options.jobs = &jobs;

    const bg_bash = try std.json.Stringify.valueAlloc(
        arena,
        .{ .command = "echo hi", .cwd = sub_dir, .background = true },
        .{},
    );
    var harness: Harness = undefined;
    try harness.initOptions(io, &.{
        .{
            .calls = &.{
                toolCall("c1", "build", "{\"background\":true}"),
                toolCall("c2", "bash", bg_bash),
                toolCall("c3", "agent__spawn", "{\"title\":\"Audit protocol framing\",\"prompt\":\"check\"}"),
            },
            .finish = .tool_calls,
        },
        .{ .text = &.{"started"}, .prompt = "go" },
        .{ .text = &.{"sub reply"}, .prompt = "check" },
        .{ .text = &.{"after1"}, .prompt = "go" },
        .{ .text = &.{"after2"}, .prompt = "go" },
        .{ .text = &.{"after3"}, .prompt = "go" },
    }, options);
    defer harness.deinit();
    kinds.spawner = harness.core.spawner();

    var second: EventLog = .{ .io = io };
    defer second.deinit();
    const accept = try testing.allocator.alloc([]const u8, 2);
    accept[0] = try testing.allocator.dupe(u8, tools.content.mime_diff);
    accept[1] = try testing.allocator.dupe(u8, tools.content.mime_markdown);
    try harness.sendFrom(second.deliveries(), .{ .attach = .{ .accept = accept } });
    try second.waitFor(.response, 1);
    try harness.sendFrom(second.deliveries(), .{ .subscribe = .{
        .agent = try testing.allocator.dupe(u8, harness.core.id),
    } });
    try second.waitFor(.response, 2);

    try harness.submit("go");
    try second.waitFor(.job_end, 3);
    try second.waitFor(.event, 3);
    try harness.waitIdle(harness.core.id);
    try harness.sendFrom(second.deliveries(), .detach);
    try second.waitFor(.response, 3);

    var saw_build = false;
    var saw_bash = false;
    var saw_agent = false;
    var build_job_id: []const u8 = "";
    var agent_job_id: []const u8 = "";
    for (second.events.items) |ev| {
        if (ev != .job_start) continue;
        const job = ev.job_start;
        if (std.mem.eql(u8, job.call, "c1")) {
            try testing.expectEqualStrings("build release artifact", job.summary);
            build_job_id = job.id;
            saw_build = true;
        } else if (std.mem.eql(u8, job.call, "c2")) {
            try testing.expectEqualStrings("echo hi  in sub", job.summary);
            saw_bash = true;
        } else if (std.mem.eql(u8, job.call, "c3")) {
            try testing.expectEqualStrings("default: Audit protocol framing", job.summary);
            agent_job_id = job.id;
            saw_agent = true;
        }
    }
    try testing.expect(saw_build and saw_bash and saw_agent);
    var saw_build_diff = false;
    var saw_agent_md = false;
    for (second.events.items) |ev| {
        if (ev != .job_end) continue;
        if (std.mem.eql(u8, ev.job_end.id, build_job_id)) {
            try testing.expectEqualStrings("-old\n+new\n", ev.job_end.result[0].bundle.diff().?);
            saw_build_diff = true;
        } else if (std.mem.eql(u8, ev.job_end.id, agent_job_id)) {
            try testing.expectEqualStrings("sub reply", ev.job_end.result[0].bundle.markdown().?);
            saw_agent_md = true;
        }
    }
    try testing.expect(saw_build_diff and saw_agent_md);
    var saw_build_event_diff = false;
    var saw_agent_event_md = false;
    for (second.events.items) |ev| {
        if (ev != .event) continue;
        if (std.mem.eql(u8, ev.event.source, "build")) {
            try testing.expectEqualStrings("-old\n+new\n", ev.event.body[0].bundle.diff().?);
            saw_build_event_diff = true;
        } else if (std.mem.eql(u8, ev.event.source, "agent/spawn")) {
            try testing.expectEqualStrings("sub reply", ev.event.body[0].bundle.markdown().?);
            saw_agent_event_md = true;
        }
    }
    try testing.expect(saw_build_event_diff and saw_agent_event_md);
}

test "a nested child agent's reply goes to the agent that started it, whatever its call id" {
    var seeds: helpers.Sim.Seeds = .selected;
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = sim.io(0);
        var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        var kinds: tools.agent.Agents = .{};
        const registry = try agentRegistry(arena, &kinds);
        var options = testOptions(&.{});
        options.registry = &registry;
        var harness: Harness = undefined;
        try harness.initOptions(io, &.{
            .{
                .calls = &.{toolCall("a", "agent__spawn", "{\"title\":\"outer\",\"prompt\":\"outer\"}")},
                .finish = .tool_calls,
                .prompt = "go",
            },
            .{ .text = &.{"waiting"}, .prompt = "go" },
            .{
                .calls = &.{toolCall("p/q", "agent__spawn", "{\"title\":\"inner\",\"prompt\":\"inner\"}")},
                .finish = .tool_calls,
                .prompt = "outer",
            },
            .{ .text = &.{"a waits"}, .prompt = "outer" },
            .{ .text = &.{"deep"}, .hold = true, .prompt = "inner" },
            .{ .text = &.{"a done"}, .prompt = "outer" },
            .{ .text = &.{"thanks"}, .prompt = "go" },
        }, options);
        defer harness.deinit();
        kinds.spawner = harness.core.spawner();

        try harness.submit("go");
        try harness.script.waitForCount(5);
        try harness.log.waitForRunEnds(1);
        harness.script.release();
        try harness.log.waitForRunEnds(2);

        var started: std.ArrayList(protocol.Agent) = .empty;
        for (harness.log.events.items) |event| switch (event) {
            .agent_start => |snapshot| try started.append(arena, snapshot.agent),
            else => {},
        };
        try testing.expectEqualDeep(&[_]protocol.Agent{
            .{
                .id = "s/1",
                .parent = "s",
                .call = "a",
                .name = "default",
                .title = "outer",
                .cwd = "/work",
                .model = "fake/model",
            },
            .{
                .id = "s/2",
                .parent = "s/1",
                .call = "s/1/p/q",
                .name = "default",
                .title = "inner",
                .cwd = "/work",
                .model = "fake/model",
            },
        }, started.items);
        const middle = harness.script.answered(5).?.messages;
        try testing.expectEqualStrings("agent 2 finished\n\ndeep", middle[middle.len - 1].event.text);
        const back = harness.script.answered(6).?.messages;
        try testing.expectEqualStrings("agent 1 finished\n\na done", back[back.len - 1].event.text);
    }
}

test "consecutive read-only tool calls run concurrently while mutating calls run serially" {
    const State = struct {
        const Self = @This();
        active: std.atomic.Value(u32) = .init(0),
        overlap_during_mutate: std.atomic.Value(bool) = .init(false),
        batch1_ready: std.Io.Event = .unset,
        batch1_arrived: std.atomic.Value(u32) = .init(0),
        batch2_ready: std.Io.Event = .unset,
        batch2_arrived: std.atomic.Value(u32) = .init(0),
        lock: std.Io.Mutex = .init,
        events: [10]u8 = undefined,
        event_count: usize = 0,

        fn record(self: *Self, io: std.Io, tag: u8) void {
            self.lock.lockUncancelable(io);
            defer self.lock.unlock(io);
            self.events[self.event_count] = tag;
            self.event_count += 1;
        }

        fn lookup(
            tool: *const tools.Tool,
            ctx: tools.Context,
            arena: std.mem.Allocator,
            args_json: []const u8,
        ) tools.Result {
            const self: *Self = @ptrCast(@alignCast(tool.ctx.?));
            _ = self.active.fetchAdd(1, .acq_rel);
            defer _ = self.active.fetchSub(1, .acq_rel);
            const first_batch = std.mem.find(u8, args_json, "1") != null;
            const arrived = if (first_batch) &self.batch1_arrived else &self.batch2_arrived;
            const ready = if (first_batch) &self.batch1_ready else &self.batch2_ready;
            self.record(ctx.io, if (first_batch) '1' else '2');
            if (arrived.fetchAdd(1, .acq_rel) + 1 == 2) {
                ready.set(ctx.io);
            } else {
                ready.waitTimeout(ctx.io, .{ .duration = .{ .raw = .fromMilliseconds(500), .clock = .awake } }) catch
                    return tools.plainResult(arena, "timed out waiting for peer", true);
            }
            return tools.plainResult(arena, arena.dupe(u8, args_json) catch "", false);
        }

        fn mutate(
            tool: *const tools.Tool,
            ctx: tools.Context,
            arena: std.mem.Allocator,
            args_json: []const u8,
        ) tools.Result {
            const self: *Self = @ptrCast(@alignCast(tool.ctx.?));
            if (self.active.fetchAdd(1, .acq_rel) != 0) self.overlap_during_mutate.store(true, .release);
            defer _ = self.active.fetchSub(1, .acq_rel);
            self.record(ctx.io, 'm');
            return tools.plainResult(arena, arena.dupe(u8, args_json) catch "", false);
        }
    };

    var seeds: helpers.Sim.Seeds = .selected;
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = sim.io(0);

        var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        var state: State = .{};
        var builder: Registry.Builder = try .init(arena);
        try builder.register(.{
            .name = "lookup",
            .description = "Reads.",
            .parameters_json = "{}",
            .annotations = .{ .read_only = true },
            .ctx = &state,
            .execute = State.lookup,
        });
        try builder.register(.{
            .name = "mutate",
            .description = "Writes.",
            .parameters_json = "{}",
            .ctx = &state,
            .execute = State.mutate,
        });
        const registry = builder.registry();
        var options = testOptions(&.{});
        options.registry = &registry;

        const calls = [_]ToolCall{
            toolCall("c1", "lookup", "{\"b\":\"1a\"}"),
            toolCall("c2", "lookup", "{\"b\":\"1b\"}"),
            toolCall("c3", "mutate", "{\"m\":1}"),
            toolCall("c4", "lookup", "{\"b\":\"2a\"}"),
            toolCall("c5", "lookup", "{\"b\":\"2b\"}"),
        };
        var harness: Harness = undefined;
        try harness.initOptions(io, &.{
            .{ .calls = &calls, .finish = .tool_calls },
            .{ .text = &.{"done"} },
        }, options);
        defer harness.deinit();

        try harness.run("go");

        try testing.expect(!state.overlap_during_mutate.load(.acquire));
        try testing.expectEqualStrings("11m22", state.events[0..state.event_count]);
        try expectMessages(&.{
            .{ .user = .{ .text = "go" } },
            .{ .assistant = .{ .text = "", .tool_calls = &calls } },
            .{ .tool_result = .{ .call_id = "c1", .text = "{\"b\":\"1a\"}" } },
            .{ .tool_result = .{ .call_id = "c2", .text = "{\"b\":\"1b\"}" } },
            .{ .tool_result = .{ .call_id = "c3", .text = "{\"m\":1}" } },
            .{ .tool_result = .{ .call_id = "c4", .text = "{\"b\":\"2a\"}" } },
            .{ .tool_result = .{ .call_id = "c5", .text = "{\"b\":\"2b\"}" } },
        }, harness.request(1).messages);
    }
}

test "parallel read calls record known files for stale-edit detection" {
    var seeds: helpers.Sim.Seeds = .selected;
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = sim.io(0);
        var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        var dir = try tools.TestDir.init(io);
        defer dir.deinit();
        const a_path = try dir.write("a.txt", "alpha\n");
        const b_path = try dir.write("b.txt", "beta\n");

        const Mutator = struct {
            const Self = @This();
            path: []const u8,

            fn run(
                tool: *const tools.Tool,
                ctx: tools.Context,
                out_arena: std.mem.Allocator,
                _: []const u8,
            ) tools.Result {
                const self: *Self = @ptrCast(@alignCast(tool.ctx.?));
                std.Io.Dir.cwd().writeFile(ctx.io, .{ .sub_path = self.path, .data = "changed!\n" }) catch
                    return tools.plainResult(out_arena, "write failed", true);
                return tools.plainResult(out_arena, "touched", false);
            }
        };
        var mutator: Mutator = .{ .path = b_path };
        var builder: Registry.Builder = try .init(arena);
        try builder.register(.{
            .name = "touch",
            .description = "Mutates b.txt externally.",
            .parameters_json = "{}",
            .ctx = &mutator,
            .execute = Mutator.run,
        });
        const registry = builder.registry();
        var options = testOptions(&.{});
        options.registry = &registry;
        options.cwd = dir.root;

        const a_args = try std.json.Stringify.valueAlloc(arena, .{ .path = a_path }, .{});
        const b_args = try std.json.Stringify.valueAlloc(arena, .{ .path = b_path }, .{});
        var harness: Harness = undefined;
        try harness.initOptions(io, &.{
            .{ .calls = &.{
                toolCall("r1", "read", a_args),
                toolCall("r2", "read", b_args),
            }, .finish = .tool_calls },
            .{ .calls = &.{toolCall("t1", "touch", "{}")}, .finish = .tool_calls },
            .{ .text = &.{"done"} },
        }, options);
        defer harness.deinit();

        try harness.run("go");

        const req2 = harness.request(2).messages;
        const touch_result = req2[req2.len - 1].tool_result.text;
        try testing.expect(std.mem.find(u8, touch_result, "b.txt") != null);
        try testing.expect(std.mem.find(u8, touch_result, "changed since you read it") != null);
    }
}

test "read-only tool with interactive actions runs serially with action queue" {
    var seeds: helpers.Sim.Seeds = .selected;
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = sim.io(0);
        const State = struct {
            const Self = @This();
            saw_queue: std.atomic.Value(u32) = .init(0),
            active: std.atomic.Value(u32) = .init(0),
            overlapped: std.atomic.Value(bool) = .init(false),

            fn run(tool: *const tools.Tool, ctx: tools.Context, arena: std.mem.Allocator, _: []const u8) tools.Result {
                const self: *Self = @ptrCast(@alignCast(tool.ctx.?));
                if (self.active.fetchAdd(1, .acq_rel) != 0) self.overlapped.store(true, .release);
                defer _ = self.active.fetchSub(1, .acq_rel);
                if (ctx.actions != null) _ = self.saw_queue.fetchAdd(1, .acq_rel);
                return tools.plainResult(arena, "ok", false);
            }
        };
        var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        var state: State = .{};
        var builder: Registry.Builder = try .init(arena);
        try builder.register(.{
            .name = "watch",
            .description = "Watches.",
            .parameters_json = "{}",
            .actions = &.{.{ .name = "stop", .label = "Stop" }},
            .annotations = .{ .read_only = true },
            .ctx = &state,
            .execute = State.run,
        });
        const registry = builder.registry();
        var options = testOptions(&.{});
        options.registry = &registry;
        var harness: Harness = undefined;
        try harness.initOptions(io, &.{
            .{ .calls = &.{ toolCall("w1", "watch", "{}"), toolCall("w2", "watch", "{}") }, .finish = .tool_calls },
            .{ .text = &.{"done"} },
        }, options);
        defer harness.deinit();

        try harness.run("go");

        try testing.expect(!state.overlapped.load(.acquire));
        try testing.expectEqual(@as(u32, 2), state.saw_queue.load(.acquire));
    }
}

test "each agent holds the state of its own run" {
    var seeds: helpers.Sim.Seeds = .selected;
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = sim.io(0);
        var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena_state.deinit();
        var kinds: tools.agent.Agents = .{};
        const registry = try agentRegistry(arena_state.allocator(), &kinds);
        var options = testOptions(&.{});
        options.registry = &registry;
        var harness: Harness = undefined;
        try harness.initOptions(io, &.{
            .{
                .calls = &.{toolCall("a", "agent__spawn", "{\"title\":\"look\",\"prompt\":\"look\"}")},
                .finish = .tool_calls,
                .prompt = "go",
            },
            .{ .text = &.{"waiting"}, .prompt = "go" },
            .{ .text = &.{"half"}, .hold = true, .prompt = "look" },
            .{ .text = &.{"ok"}, .prompt = "go" },
        }, options);
        defer harness.deinit();
        kinds.spawner = harness.core.spawner();

        try harness.submit("go");
        try harness.log.waitForRunEnds(1);
        try harness.script.waitForCount(3);

        var child = harness.inspect("s/1");
        for (0..10_000) |_| {
            if (child.streamed().len > 0) break;
            try std.Io.sleep(io, .fromMilliseconds(1), .awake);
            child = harness.inspect("s/1");
        } else return error.Timeout;
        try testing.expect(child.running);
        try testing.expect(child.started);
        try testing.expectEqualStrings("half", child.streamed());
        const root = harness.inspect(harness.core.root.agentId());
        try testing.expect(!root.running);
        try testing.expect(!root.started);
        try testing.expectEqualStrings("", root.streamed());
        harness.script.release();
        try harness.log.waitForRunEnds(2);
    }
}

test "an interrupt ends the run of any agent and leaves the agents below it running" {
    var seeds: helpers.Sim.Seeds = .selected;
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = sim.io(0);
        for ([_]?[]const u8{ null, "s/1" }) |target| {
            var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
            defer arena_state.deinit();
            var kinds: tools.agent.Agents = .{};
            var runs: AgentRuns = .{ .io = io };
            const registry = try agentRunsRegistry(arena_state.allocator(), &kinds, &runs);
            var options = testOptions(&.{});
            options.registry = &registry;
            var harness: Harness = undefined;
            try harness.initOptions(io, &.{
                .{
                    .calls = &.{toolCall("a", "agent__spawn", "{\"title\":\"look\",\"prompt\":\"look\"}")},
                    .finish = .tool_calls,
                    .prompt = "go",
                },
                .{ .text = &.{"waiting"}, .wait_for_abort = true, .prompt = "go" },
                .{
                    .calls = &.{toolCall("b", "agent__spawn", "{\"title\":\"dig\",\"prompt\":\"dig\"}")},
                    .finish = .tool_calls,
                    .prompt = "look",
                },
                .{ .text = &.{"half"}, .wait_for_abort = true, .prompt = "look" },
                .{ .calls = &.{toolCall("c", "nope", "{}")}, .finish = .tool_calls, .hold = true, .prompt = "dig" },
                .{ .text = &.{"deep"}, .prompt = "dig" },
            }, options);
            defer harness.deinit();
            harness.log.skip = helpers.isActionState;
            kinds.spawner = harness.core.spawner();
            const id = target orelse harness.core.root.agentId();

            try harness.submit("go");
            try harness.script.waitForCount(5);
            try testing.expectEqual(.ok, try harness.roundTrip(.{ .interrupt = try testing.allocator.dupe(u8, id) }));
            const ended = try arena_state.allocator().print("end {s};", .{id});
            for (0..10_000) |_| {
                if (runs.count(ended) == 1) break;
                try std.Io.sleep(io, .fromMilliseconds(1), .awake);
            } else return error.Timeout;
            harness.script.release();
            try harness.script.waitForCount(6);
            try harness.waitQuiescent("s/2");
        }
    }
}

test "after a restart, the child agents of the session's files are in the tree, replay and run with their history" {
    var seeds: helpers.Sim.Seeds = .selected;
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = sim.io(0);
        var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        var tmp = try helpers.TempDir.init(io);
        defer tmp.cleanup();
        try tmp.dir.createDirPath(io, "sessions");
        const sessions_dir = try tmp.dir.openDir(io, "sessions", .{ .iterate = true });
        defer sessions_dir.close(io);
        const sid = "20260102T030405-0123abcd";
        const first_id = sid ++ "/1";
        const second_id = sid ++ "/2";
        var kinds: tools.agent.Agents = .{};
        const registry = try agentRegistry(arena, &kinds);
        var options = testOptions(&.{});
        options.registry = &registry;
        options.session_id = sid;
        options.session_dir = sessions_dir;
        {
            var gates: [2]std.Io.Event = @splat(.unset);
            var harness: Harness = undefined;
            try harness.initOptions(io, &.{
                .{
                    .calls = &.{toolCall("a", "agent__spawn", "{\"title\":\"look around\",\"prompt\":\"look\"}")},
                    .finish = .tool_calls,
                    .prompt = "go",
                },
                .{ .text = &.{"waiting"}, .prompt = "go" },
                .{
                    .calls = &.{toolCall("b", "agent__spawn", "{\"title\":\"dig\",\"prompt\":\"dig\"}")},
                    .finish = .tool_calls,
                    .prompt = "look",
                },
                .{ .text = &.{"a waits"}, .prompt = "look" },
                .{ .text = &.{"deep"}, .gate = &gates[0], .prompt = "dig" },
                .{ .text = &.{"a done"}, .gate = &gates[1], .prompt = "look" },
                .{ .text = &.{"thanks"}, .prompt = "go" },
            }, options);
            defer harness.deinit();
            defer for (&gates) |*gate| gate.set(io);
            kinds.spawner = harness.core.spawner();
            try harness.submit("go");
            try harness.script.waitForStep(3);
            gates[0].set(io);
            try harness.script.waitForStep(1);
            gates[1].set(io);
            try harness.script.waitForCount(7);
            try harness.waitIdle(harness.core.id);
        }

        var listing: EventLog = .{ .io = io };
        defer listing.deinit();
        var later: EventLog = .{ .io = io };
        defer later.deinit();
        var harness: Harness = undefined;
        try harness.initOptions(io, &.{
            .{ .text = &.{"deeper"}, .prompt = "dig" },
        }, options);
        defer harness.deinit();
        kinds.spawner = harness.core.spawner();

        try harness.sendFrom(listing.deliveries(), .{ .attach = .{} });
        try listing.waitFor(.response, 1);
        const listed = try attachedAgents(arena, &listing);
        for (listed, 0..) |*agent, idx| {
            if (idx > 0) try testing.expect(attachedRun(&listing, agent.id).?.active_ms > 0);
            agent.model = "";
        }
        try testing.expectEqualDeep(&[_]protocol.Agent{
            .{ .id = sid, .parent = "", .call = "", .name = "default", .title = "", .cwd = "/work", .model = "" },
            .{
                .id = first_id,
                .parent = sid,
                .call = "a",
                .name = "default",
                .title = "look around",
                .cwd = "/work",
                .model = "",
            },
            .{
                .id = second_id,
                .parent = first_id,
                .call = first_id ++ "/b",
                .name = "default",
                .title = "dig",
                .cwd = "/work",
                .model = "",
            },
        }, listed);

        try harness.sendFrom(
            later.deliveries(),
            .{ .replay = .{ .agent = try testing.allocator.dupe(u8, second_id) } },
        );
        try later.waitFor(.replay_end, 1);
        try testing.expectEqualStrings("deep", try later.text(arena));

        const prompt: Request.Method = .{ .send_prompt = .{
            .agent = try testing.allocator.dupe(u8, second_id),
            .text = try testing.allocator.dupe(u8, "more"),
        } };
        try testing.expectEqual(.ok, try harness.roundTrip(prompt));
        try harness.script.waitForCount(1);
        try harness.waitIdle(harness.core.id);
        const messages = harness.script.answered(0).?.messages;
        try testing.expectEqualStrings("deep", messages[messages.len - 2].assistant.text);
        try testing.expectEqualStrings("more", messages[messages.len - 1].user.text);
    }
}

test "a message is a prompt from its sender, framed only in the model request, and keeps its sender after a restart" {
    var seeds: helpers.Sim.Seeds = .selected;
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = sim.io(0);
        try messageFromSender(io, .never);
        try messageFromSender(io, .immediately);
    }
}

fn messageFromSender(io: std.Io, unload: Core.Unload) !void {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = try helpers.TempDir.init(io);
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "sessions");
    const sessions_dir = try tmp.dir.openDir(io, "sessions", .{ .iterate = true });
    defer sessions_dir.close(io);
    const sid = "20260102T030405-0123abcd";
    const child_id = sid ++ "/1";
    var kinds: tools.agent.Agents = .{};
    const registry = try agentRegistry(arena, &kinds);
    var options = testOptions(&.{});
    options.registry = &registry;
    options.session_id = sid;
    options.session_dir = sessions_dir;
    options.unload_quiescent = unload;
    {
        var replayed: EventLog = .{ .io = io };
        defer replayed.deinit();
        var harness: Harness = undefined;
        try harness.initOptions(io, &.{
            .{
                .calls = &.{toolCall("a", "agent__spawn", "{\"title\":\"look around\",\"prompt\":\"look\"}")},
                .finish = .tool_calls,
                .prompt = "go",
            },
            .{ .text = &.{"waiting"}, .prompt = "go" },
            .{ .text = &.{"looked"}, .hold = true, .prompt = "look" },
            .{
                .calls = &.{toolCall("m", "agent__message", "{\"to\":1,\"text\":\"again\"}")},
                .finish = .tool_calls,
                .prompt = "go",
            },
            .{ .text = &.{"sent"}, .prompt = "go" },
            .{ .text = &.{"looked again"}, .prompt = "look" },
        }, options);
        defer harness.deinit();
        kinds.spawner = harness.core.spawner();
        try harness.runAndWake("go");
        try harness.script.waitForCount(6);
        try harness.waitIdle(harness.core.id);

        const messages = harness.script.answered(5).?.messages;
        try testing.expectEqualDeep(provider.Prompt{ .text = "again", .from = sid }, messages[messages.len - 1].user);

        const replay: Request.Method = .{ .replay = .{ .agent = try testing.allocator.dupe(u8, child_id) } };
        try harness.sendFrom(replayed.deliveries(), replay);
        try replayed.waitFor(.replay_end, 1);
        try expectPrompts(&replayed, sid);
    }

    var restored: EventLog = .{ .io = io };
    defer restored.deinit();
    var harness: Harness = undefined;
    try harness.initOptions(io, &.{}, options);
    defer harness.deinit();
    kinds.spawner = harness.core.spawner();
    try harness.sendFrom(restored.deliveries(), .{ .replay = .{ .agent = try testing.allocator.dupe(u8, child_id) } });
    try restored.waitFor(.replay_end, 1);
    try expectPrompts(&restored, sid);
}

/// Expects the user messages that replayed into `log` to be a prompt from
/// the user, then "again" from the session's root agent.
fn expectPrompts(log: *const EventLog, root_id: []const u8) !void {
    var found: std.ArrayList(protocol.Prompt) = .empty;
    defer found.deinit(testing.allocator);
    for (log.events.items) |event| if (event == .user_message) try found.append(testing.allocator, event.user_message);
    try testing.expectEqual(2, found.items.len);
    try testing.expectEqualStrings(root_id, found.items[0].from);
    try testing.expectEqualStrings("again", found.items[1].text);
    try testing.expectEqualStrings(root_id, found.items[1].from);
}

test "UIs learn when an agent joins the tree, and it stays after its work ends" {
    var seeds: helpers.Sim.Seeds = .selected;
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = sim.io(0);
        var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        var kinds: tools.agent.Agents = .{};
        const registry = try agentRegistry(arena, &kinds);
        var options = testOptions(&.{});
        options.registry = &registry;
        var second: EventLog = .{ .io = io };
        defer second.deinit();
        var harness: Harness = undefined;
        try harness.initOptions(io, &.{
            .{
                .calls = &.{toolCall("a", "agent__spawn", "{\"title\":\"look around\",\"prompt\":\"look\"}")},
                .finish = .tool_calls,
                .prompt = "go",
            },
            .{ .text = &.{"waiting"}, .prompt = "go" },
            .{
                .calls = &.{toolCall("b", "agent__spawn", "{\"title\":\"dig\",\"prompt\":\"dig\"}")},
                .finish = .tool_calls,
                .prompt = "look",
            },
            .{ .text = &.{"a waits"}, .prompt = "look" },
            .{ .text = &.{"deep"}, .hold = true, .prompt = "dig" },
            .{ .text = &.{"a done"}, .prompt = "look" },
            .{ .text = &.{"thanks"}, .prompt = "go" },
        }, options);
        defer harness.deinit();
        kinds.spawner = harness.core.spawner();

        try harness.submit("go");
        try harness.script.waitForCount(5);
        try harness.sendFrom(second.deliveries(), .{ .attach = .{} });
        try second.waitFor(.response, 1);
        try harness.subscribeFrom(second.deliveries());
        const listed = try attachedAgents(arena, &second);
        try testing.expect(attachedRun(&second, listed[2].id).?.started_ms != null);
        try testing.expectEqual(1, attachedRun(&second, "s").?.calls);
        try testing.expectEqual(1, attachedRun(&second, "s/1").?.calls);
        try testing.expectEqualDeep(&[_]protocol.Agent{
            .{
                .id = "s",
                .parent = "",
                .call = "",
                .name = "default",
                .title = "",
                .cwd = "/work",
                .model = "fake/model",
            },
            .{
                .id = "s/1",
                .parent = "s",
                .call = "a",
                .name = "default",
                .title = "look around",
                .cwd = "/work",
                .model = "fake/model",
            },
            .{
                .id = "s/2",
                .parent = "s/1",
                .call = "s/1/b",
                .name = "default",
                .title = "dig",
                .cwd = "/work",
                .model = "fake/model",
            },
        }, listed);
        harness.script.release();
        try harness.log.waitForRunEnds(2);

        var changes: std.ArrayList(protocol.Agent) = .empty;
        for (harness.log.events.items) |event| switch (event) {
            .agent_start => |snapshot| try changes.append(arena, snapshot.agent),
            else => {},
        };
        try testing.expectEqualDeep(&[_]protocol.Agent{
            .{
                .id = "s/1",
                .parent = "s",
                .call = "a",
                .name = "default",
                .title = "look around",
                .cwd = "/work",
                .model = "fake/model",
            },
            .{
                .id = "s/2",
                .parent = "s/1",
                .call = "s/1/b",
                .name = "default",
                .title = "dig",
                .cwd = "/work",
                .model = "fake/model",
            },
        }, changes.items);
        for (second.events.items) |event| try testing.expect(event != .agent_start);

        var third: EventLog = .{ .io = io };
        defer third.deinit();
        try harness.sendFrom(third.deliveries(), .{ .attach = .{} });
        try third.waitFor(.response, 1);
        const kept = third.events.items[0].response.outcome.result.attach.snapshot.agents;
        try testing.expectEqual(3, kept.len);
        try third.waitFor(.response, 1);
    }
}

test "set_title updates an agent's title for every UI, updates status, persists across resume, and rejects bad ids" {
    var seeds: helpers.Sim.Seeds = .selected;
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = sim.io(0);
        var tmp = try helpers.TempDir.init(io);
        defer tmp.cleanup();
        const sid = "20260102T030405-0123abcd";
        const journal = try testing.allocator.create(Journal);
        try journal.create(io, tmp.dir, sid, "/work");

        {
            var second: EventLog = .{ .io = io };
            defer second.deinit();

            var harness: Harness = undefined;
            var options = testOptions(&.{});
            options.session_id = sid;
            options.journal = journal;
            try harness.initOptions(io, &.{}, options);
            defer harness.deinit();
            harness.log.skip = helpers.isActionState;

            try harness.sendFrom(second.deliveries(), .{ .attach = .{} });
            try second.waitFor(.response, 1);
            try harness.subscribeFrom(second.deliveries());
            const attached = second.events.items[0].response.outcome.result.attach;
            try testing.expectEqual(@as(usize, 1), attached.snapshot.agents.len);
            try testing.expectEqualStrings(sid, attached.snapshot.agents[0].agent.id);
            try testing.expectEqualStrings("", attached.snapshot.agents[0].agent.parent);
            try testing.expectEqualStrings("", attached.snapshot.agents[0].agent.title);

            try testing.expectEqual(
                .unknown_agent,
                try harness.roundTrip(.{ .set_title = .{
                    .agent = try testing.allocator.dupe(u8, "nope"),
                    .title = try testing.allocator.dupe(u8, "ignored"),
                } }),
            );

            try testing.expectEqual(
                .ok,
                try harness.roundTrip(.{ .set_title = .{
                    .agent = try testing.allocator.dupe(u8, sid),
                    .title = try testing.allocator.dupe(u8, "Ship titles"),
                } }),
            );
            try harness.log.waitFor(.agent_update, 1);
            try second.waitFor(.agent_update, 1);
            for (&[_]*EventLog{ &harness.log, &second }) |log_buf| {
                const updated = blk: {
                    for (log_buf.events.items) |ev| if (ev == .agent_update) break :blk ev.agent_update.agent;
                    return error.TestUnexpectedResult;
                };
                try testing.expectEqualStrings(sid, updated.id);
                try testing.expectEqualStrings("", updated.parent);
                try testing.expectEqualStrings("Ship titles", updated.title);
            }

            var probe: EventLog = .{ .io = io };
            defer probe.deinit();
            try harness.sendFrom(probe.deliveries(), .{ .status = .{} });
            try probe.waitFor(.response, 1);
            const reported = probe.events.items[0].response.outcome.result.status;
            try testing.expectEqualStrings("Ship titles", reported.session.title);

            try testing.expectEqual(
                .ok,
                try harness.roundTrip(.{ .set_title = .{
                    .agent = try testing.allocator.dupe(u8, sid),
                    .title = try testing.allocator.dupe(u8, ""),
                } }),
            );
            try harness.log.waitFor(.agent_update, 2);

            try testing.expectEqual(
                .ok,
                try harness.roundTrip(.{ .set_title = .{
                    .agent = try testing.allocator.dupe(u8, sid),
                    .title = try testing.allocator.dupe(u8, "Resumed title"),
                } }),
            );
            try harness.log.waitFor(.agent_update, 3);
        }

        var reopened: Journal = undefined;
        const loaded = try reopened.open(testing.allocator, io, tmp.dir, sid, null);
        defer loaded.deinit(testing.allocator);
        defer reopened.close();
        try testing.expectEqualStrings("Resumed title", loaded.title.?);
    }
}

test "Core.chat resolves models, applies max_output and thinking, records usage, and returns errors" {
    var seeds: helpers.Sim.Seeds = .selected;
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = sim.io(0);
        var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();

        var harness: Harness = undefined;
        try harness.init(io, &.{
            .{
                .thinking = &.{"brief thought"},
                .text = &.{ "Fix ", "titles" },
                .usage = .{ .input = 15, .output = 7 },
            },
            .{ .fail = error.Provider, .detail = "upstream overloaded" },
        });
        defer harness.deinit();

        const messages = [_]Message{.{ .user = .{ .text = "Fix session title persistence" } }};
        const root = harness.core.root.agentId();
        const outcome = harness.core.chat(arena, .{
            .agent = root,
            .system = "Write a title.",
            .messages = &messages,
            .thinking = .off,
            .max_output = 32,
        });
        const reply = switch (outcome) {
            .ok => |r| r,
            else => return error.TestUnexpectedResult,
        };
        try testing.expectEqualStrings("Fix titles", reply.text);
        try testing.expectEqualStrings("brief thought", reply.thinking);
        try testing.expectEqual(provider.Finish.stop, reply.finish);
        try testing.expectEqualStrings("fake/model", reply.model);
        try testing.expectEqual(@as(u64, 15), reply.usage.input);
        try testing.expectEqual(@as(u64, 7), reply.usage.output);

        try testing.expectEqualStrings("Write a title.", harness.request(0).system);
        try testing.expectEqual(@as(?u32, 32), harness.request(0).max_output);
        try testing.expectEqual(@as(usize, 0), harness.request(0).tools.len);

        try harness.log.waitFor(.usage, 1);

        const unknown = harness.core.chat(arena, .{
            .model = "nope/model",
            .messages = &messages,
        });
        try testing.expectEqualStrings("unknown model nope/model", unknown.err);

        const agentless = harness.core.chat(arena, .{ .messages = &messages });
        try testing.expectEqualStrings("name a model when no agent asks", agentless.err);

        const failed = harness.core.chat(arena, .{ .agent = root, .messages = &messages });
        try testing.expectEqualStrings("upstream overloaded", failed.err);

        var aborted: Latch = .{};
        aborted.set(io);
        const canceled = harness.core.chat(arena, .{
            .agent = root,
            .messages = &messages,
            .abort = &aborted,
        });
        try testing.expectEqualStrings("request aborted", canceled.err);
    }
}

test "invalid UTF-8 in a tool result reaches the model and the UI as U+FFFD" {
    var seeds: helpers.Sim.Seeds = .selected;
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = sim.io(0);
        var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        var dir = try tools.TestDir.init(io);
        defer dir.deinit();
        const path = try dir.write("latin1.txt", "caf\xe9\n");
        const args = try std.json.Stringify.valueAlloc(arena, .{ .path = path }, .{});

        var harness: Harness = undefined;
        var options = testOptions(&.{});
        options.registry = &dir.registry;
        try harness.initOptions(io, &.{
            .{ .calls = &.{toolCall("call-1", "read", args)}, .finish = .tool_calls },
            .{ .text = &.{"done"} },
        }, options);
        defer harness.deinit();

        try harness.run("go");

        const shown = harness.log.events.items[6].tool_result.body[0].bundle.plain().?;
        const sent = harness.request(1).messages[2].tool_result.text;
        try testing.expect(std.unicode.utf8ValidateSlice(shown));
        try testing.expect(std.mem.find(u8, shown, "caf\u{fffd}\n") != null);
        try testing.expect(std.unicode.utf8ValidateSlice(sent));
        try testing.expect(std.mem.find(u8, sent, "1│ caf\u{fffd}\n") != null);
    }
}

test "a failed tool call is a result for the model, not the end of the run" {
    var seeds: helpers.Sim.Seeds = .selected;
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = sim.io(0);
        var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        var harness: Harness = undefined;
        try harness.init(io, &.{
            .{ .calls = &.{toolCall("call-1", "nope", "{}")}, .finish = .tool_calls },
            .{ .text = &.{"sorry"} },
        });
        defer harness.deinit();

        try harness.run("go");

        try testing.expectEqualSlices(
            Tag,
            &.{
                .response,
                .agent_update,
                .prompt_start,
                .reply_start,
                .tool_call,
                .tool_result,
                .reply_start,
                .text_delta,
                .agent_update,
            },
            try harness.log.tags(arena),
        );
        const result = harness.log.events.items[5].tool_result;
        try testing.expect(result.is_error);
        try expectMessages(&.{
            .{ .user = .{ .text = "go" } },
            .{ .assistant = .{ .text = "", .tool_calls = &.{toolCall("call-1", "nope", "{}")} } },
            .{ .tool_result = .{
                .call_id = "call-1",
                .text = "not run: the request did not offer the tool",
            } },
        }, harness.request(1).messages);
    }
}

/// Fails one allocation, the one with index `fail_index`.
const OneFailure = struct {
    fail_index: usize,
    index: usize = 0,

    fn allocator(self: *OneFailure) std.mem.Allocator {
        return .{
            .ptr = self,
            .vtable = &.{
                .alloc = alloc,
                .resize = std.mem.Allocator.noResize,
                .remap = std.mem.Allocator.noRemap,
                .free = free,
            },
        };
    }

    fn alloc(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ret_addr: usize) ?[*]u8 {
        const self: *OneFailure = @ptrCast(@alignCast(ctx));
        defer self.index += 1;
        if (self.index == self.fail_index) {
            return null;
        }
        return testing.allocator.rawAlloc(len, alignment, ret_addr);
    }

    fn free(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ret_addr: usize) void {
        _ = ctx;
        testing.allocator.rawFree(memory, alignment, ret_addr);
    }
};

/// Drives `session`'s run on the test's task until it ends.
fn driveRun(session: *Session) !void {
    session.run_context = .{ .waited = null, .prompt_arena = .init(session.core.gpa) };
    defer session.release();
    var run: Run = .{};
    var buffer: [Run.max_commands]Run.Command = undefined;
    var out: Run.Commands = .initBuffer(&buffer);
    run.begin(&out);
    while (true) {
        const event: Run.Event = for (out.items) |command| {
            const answer: ?Run.Event = switch (command) {
                .end => |outcome| return switch (outcome) {
                    .done, .paused => {},
                    .out_of_memory => error.OutOfMemory,
                },
                .check => |index| callStep(session, index, .check),
                .call => callStep(session, null, .run),
                .change => callStep(session, null, .change),
                .add_prompts, .add_events => null,
                else => session.execute(command) catch .out_of_memory,
            };
            if (answer) |found| break found;
        } else unreachable;
        out.clearRetainingCapacity();
        run.handle(event, &out);
    }
}

/// Runs one step of the session's batch, which starts at `index`.
fn callStep(session: *Session, index: ?u32, step: Session.Batch.Step) Run.Event {
    if (index) |first| session.batch = Session.Batch.init(session, first) catch return .out_of_memory;
    const batch = &session.batch.?;
    batch.step = step;
    if (step == .run) for (batch.calls, batch.results) |call, outcome| {
        // ziglint-ignore: Z026
        if (outcome.state == .allowed) session.sendStart(batch.stream, call) catch {};
    };
    session.runStep(batch);
    switch (step) {
        .check => return .checked,
        .run => return .ran,
        .change => {},
    }
    defer {
        batch.deinit();
        session.batch = null;
    }
    session.recordBatch(batch) catch return .out_of_memory;
    return .{ .called = @intCast(batch.calls.len) };
}

test "allocation failure during a run leaks nothing" {
    var seeds: helpers.Sim.Seeds = .selected;
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = sim.io(0);
        var fail_index: usize = 0;
        while (true) : (fail_index += 1) {
            var failing: OneFailure = .{ .fail_index = fail_index };
            const gpa = failing.allocator();
            var log: EventLog = .{ .io = io, .skip = helpers.isState };
            defer log.deinit();
            var script: Scripted = .init(io, &.{
                .{ .text = &.{ "a", "b" }, .calls = &.{toolCall("call-1", "nope", "{}")}, .finish = .tool_calls },
                .{ .text = &.{"done"} },
            });
            defer script.deinit();
            const options = testOptions(&.{named(script.asProvider())});
            const core = Core.init(gpa, io, options) catch continue;
            defer core.deinit();

            const prompt = gpa.dupe(u8, "go") catch continue;
            const root = &core.root;
            root.out = log.sink();
            root.addPrompt(.{ .text = prompt }, 0) catch continue;
            driveRun(root) catch |err| {
                try testing.expectEqual(error.OutOfMemory, err);
                continue;
            };
            const history = root.history.items(.message);
            try testing.expectEqual(4, history.len);
            try expectMessages(
                &.{.{ .assistant = .{ .text = "ab", .tool_calls = &.{toolCall("call-1", "nope", "{}")} } }},
                history[1..2],
            );
            try expectMessages(&.{.{ .assistant = .{ .text = "done", .tool_calls = &.{} } }}, history[3..]);
            if (failing.index <= fail_index) {
                break;
            }
        }
    }
}

test "truncated and filtered replies answer tool calls without running them" {
    var seeds: helpers.Sim.Seeds = .selected;
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = sim.io(0);
        var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        var dir = try tools.TestDir.init(io);
        defer dir.deinit();
        const args = try std.json.Stringify.valueAlloc(
            arena,
            .{ .path = try dir.path("out.txt"), .content = "hi" },
            .{},
        );

        {
            var harness: Harness = undefined;
            try harness.init(io, &.{
                .{ .calls = &.{toolCall("call-1", "write", args)}, .finish = .length },
                .{ .text = &.{"done"} },
            });
            defer harness.deinit();
            try harness.run("go");
            try testing.expectError(error.FileNotFound, dir.read("out.txt"));
            const result = harness.log.events.items[5].tool_result;
            try testing.expect(result.is_error);
            try testing.expect(std.mem.find(u8, result.body[0].bundle.plain().?, "truncated") != null);
            const messages = harness.request(1).messages;
            try testing.expectEqual(@as(usize, 3), messages.len);
            try testing.expectEqualStrings("call-1", messages[2].tool_result.call_id);
        }

        {
            var harness: Harness = undefined;
            try harness.init(io, &.{
                .{ .text = &.{"par"}, .calls = &.{toolCall("call-1", "write", args)}, .finish = .filtered },
                .{ .text = &.{"next"} },
            });
            defer harness.deinit();
            try harness.run("go");
            try testing.expectEqualSlices(
                Tag,
                &.{
                    .response,  .agent_update, .prompt_start, .reply_start,  .text_delta,
                    .tool_call, .tool_result,  .notice,       .agent_update,
                },
                try harness.log.tags(arena),
            );
            try testing.expectError(error.FileNotFound, dir.read("out.txt"));
            try testing.expect(harness.log.events.items[6].tool_result.is_error);
            try testing.expectEqualStrings(
                "not run: the reply ended early",
                harness.log.events.items[6].tool_result.body[0].bundle.plain().?,
            );
            try testing.expectEqual(Notice.Kind.err, harness.log.events.items[7].notice.kind);
            try testing.expectEqualStrings(
                "the provider's content filter stopped the reply",
                harness.log.events.items[7].notice.text(),
            );

            try harness.run("again");
            try expectMessages(&.{
                .{ .user = .{ .text = "go" } },
                .{ .assistant = .{ .text = "par", .tool_calls = &.{toolCall("call-1", "write", args)} } },
                .{ .tool_result = .{ .call_id = "call-1", .text = "not run: the reply ended early" } },
                .{ .user = .{ .text = "again" } },
            }, harness.request(1).messages);
        }
    }
}

test "abnormal reply endings and provider errors end the run with an error notice" {
    var seeds: helpers.Sim.Seeds = .selected;
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = sim.io(0);
        var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const Case = struct { step: Scripted.Step, tags: []const Tag, notice: []const u8 };
        const cases = [_]Case{
            .{
                .step = .{ .text = &.{"par"}, .finish = .length },
                .tags = &.{
                    .response,   .agent_update, .prompt_start, .reply_start,
                    .text_delta, .notice,       .agent_update,
                },
                .notice = "the reply reached the token limit",
            },
            .{
                .step = .{ .text = &.{"par"}, .finish = .other, .detail = "finish reason: overloaded" },
                .tags = &.{
                    .response,   .agent_update, .prompt_start, .reply_start,
                    .text_delta, .notice,       .agent_update,
                },
                .notice = "the reply ended early: finish reason: overloaded",
            },
            .{
                .step = .{ .fail = error.Http, .detail = "503 overloaded \xff" },
                .tags = &.{ .response, .agent_update, .prompt_start, .notice, .agent_update },
                .notice = "503 overloaded \u{FFFD}",
            },
        };
        for (cases) |case| {
            var harness: Harness = undefined;
            try harness.init(io, &.{case.step});
            defer harness.deinit();
            try harness.run("go");
            try testing.expectEqualSlices(Tag, case.tags, try harness.log.tags(arena));
            const notice = harness.log.events.items[case.tags.len - 2].notice;
            try testing.expectEqual(Notice.Kind.err, notice.kind);
            try testing.expectEqualStrings(case.notice, notice.text());
        }
    }
}

test "a run goes on until the model answers without a call" {
    var seeds: helpers.Sim.Seeds = .selected;
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = sim.io(0);
        var harness: Harness = undefined;
        const step: Scripted.Step = .{ .calls = &.{toolCall("call-1", "nope", "{}")}, .finish = .tool_calls };
        var steps: [61]Scripted.Step = @splat(step);
        steps[60] = .{ .text = &.{"done"} };
        try harness.init(io, &steps);
        defer harness.deinit();

        try harness.run("go");

        try testing.expectEqual(@as(usize, 61), harness.script.requests.items.len);
        for (harness.log.events.items) |event| try testing.expect(event != .notice);
    }
}

test "an interrupt while streaming keeps the partial text without the thinking" {
    var seeds: helpers.Sim.Seeds = .selected;
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = sim.io(0);
        var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        var harness: Harness = undefined;
        try harness.init(io, &.{
            .{ .thinking = &.{"hm"}, .text = &.{"par"}, .wait_for_abort = true },
            .{ .text = &.{"pong"} },
        });
        defer harness.deinit();

        try harness.submit("first");
        try harness.log.waitFor(.text_delta, 1);
        try harness.interrupt();
        try harness.log.waitForRunEnds(1);

        try testing.expectEqualSlices(
            Tag,
            &.{
                .response,
                .agent_update,
                .prompt_start,
                .reply_start,
                .thinking_delta,
                .text_delta,
                .response,
                .notice,
                .agent_update,
            },
            try harness.log.tags(arena),
        );
        try testing.expectEqual(
            protocol.Response{ .id = 2, .outcome = .{ .result = .interrupt } },
            harness.log.events.items[6].response,
        );
        try testing.expectEqual(Notice.Kind.warning, harness.log.events.items[7].notice.kind);

        try harness.run("second");
        try expectMessages(
            &.{
                .{ .user = .{ .text = "first" } },
                .{ .assistant = .{ .text = "par", .tool_calls = &.{} } },
                .{ .event = .{ .source = "user", .text = "interrupted" } },
                .{ .user = .{ .text = "second" } },
            },
            harness.request(1).messages,
        );
    }
}

test "an interrupt that the provider does not report keeps the text and drops the calls" {
    var seeds: helpers.Sim.Seeds = .selected;
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = sim.io(0);
        var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        var dir = try tools.TestDir.init(io);
        defer dir.deinit();
        const args = try std.json.Stringify.valueAlloc(
            arena,
            .{ .path = try dir.path("out.txt"), .content = "hi" },
            .{},
        );

        var harness: Harness = undefined;
        try harness.init(io, &.{
            .{ .text = &.{"par"}, .calls = &.{toolCall("call-1", "write", args)}, .hold = true, .finish = .tool_calls },
            .{ .text = &.{"pong"} },
        });
        defer harness.deinit();

        try harness.submit("first");
        try harness.log.waitFor(.tool_call, 1);
        try harness.interrupt();
        harness.script.release();
        try harness.log.waitForRunEnds(1);

        try testing.expectEqualSlices(
            Tag,
            &.{
                .response,
                .agent_update,
                .prompt_start,
                .reply_start,
                .text_delta,
                .tool_call,
                .response,
                .tool_result,
                .notice,
                .agent_update,
            },
            try harness.log.tags(arena),
        );
        try testing.expect(harness.log.events.items[7].tool_result.is_error);
        try testing.expectEqual(Notice.Kind.warning, harness.log.events.items[8].notice.kind);
        try testing.expectError(error.FileNotFound, dir.read("out.txt"));

        try harness.run("second");
        try expectMessages(
            &.{
                .{ .user = .{ .text = "first" } },
                .{ .assistant = .{ .text = "par", .tool_calls = &.{} } },
                .{ .event = .{ .source = "user", .text = "interrupted" } },
                .{ .user = .{ .text = "second" } },
            },
            harness.request(1).messages,
        );
    }
}

test "an interrupt during a tool call keeps its own result and skips the calls after it" {
    const io = testing.io;
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var dir = try tools.TestDir.init(io);
    defer dir.deinit();
    try testing.expect(!dir.call("bash", .{ .command = "mkfifo started", .timeout = 10, .cwd = dir.root }).is_error);
    const slow = try std.json.Stringify.valueAlloc(
        arena,
        .{ .command = "echo partial; echo > started; sleep 30", .timeout = 60, .cwd = dir.root },
        .{},
    );
    const fast = try std.json.Stringify.valueAlloc(
        arena,
        .{ .command = "echo two", .timeout = 10, .cwd = dir.root },
        .{},
    );
    const calls = [_]ToolCall{ toolCall("call-1", "bash", slow), toolCall("call-2", "bash", fast) };

    var harness: Harness = undefined;
    var options = testOptions(&.{});
    options.registry = &dir.registry;
    try harness.initOptions(io, &.{
        .{ .calls = &calls, .finish = .tool_calls },
        .{ .text = &.{"after"} },
    }, options);
    defer harness.deinit();

    const started = std.Io.Timestamp.now(io, .awake);
    try harness.submit("go");
    try waitForLine(io, dir.tmp.dir, "started");
    try harness.log.waitFor(.tool_output, 1);
    try harness.interrupt();
    try harness.log.waitForRunEnds(1);
    try testing.expect(started.untilNow(io, .awake).nanoseconds < 10 * std.time.ns_per_s);

    // Only the first call starts; the second is answered without running.
    try testing.expectEqualSlices(
        Tag,
        &.{
            .response,
            .agent_update,
            .prompt_start,
            .reply_start,
            .tool_call,
            .tool_call,
            .tool_start,
            .tool_output,
            .response,
            .tool_result,
            .tool_result,
            .notice,
            .agent_update,
        },
        try harness.log.tags(arena),
    );
    try testing.expectEqual(Notice.Kind.warning, harness.log.events.items[11].notice.kind);
    const first = harness.log.events.items[9].tool_result;
    try testing.expect(first.is_error);
    try testing.expectStringStartsWith(first.body[0].bundle.plain().?, "partial\n");
    try testing.expectStringStartsWith(first.summary.text, "aborted after ");
    const second = harness.log.events.items[10].tool_result;
    try testing.expect(second.is_error);
    try testing.expectEqualStrings("not run: aborted by user", second.body[0].bundle.plain().?);

    try harness.run("next");
    const messages = harness.request(1).messages;
    try testing.expectEqual(6, messages.len);
    try testing.expectStringStartsWith(messages[2].tool_result.text, "partial\n[aborted by user, elapsed ");
    try expectMessages(&.{
        .{ .tool_result = .{ .call_id = "call-2", .text = "not run: aborted by user" } },
        .{ .event = .{ .source = "user", .text = "interrupted" } },
        .{ .user = .{ .text = "next" } },
    }, messages[3..]);
}

test "thinking and the state of the provider go back to the model with their reply" {
    var seeds: helpers.Sim.Seeds = .selected;
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = sim.io(0);
        var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        var harness: Harness = undefined;
        try harness.init(io, &.{
            .{
                .thinking = &.{ "h", "m" },
                .state = .{ .shape = .anthropic_messages, .json = "[1]" },
                .calls = &.{toolCall("call-1", "nope", "{}")},
                .finish = .tool_calls,
            },
            .{ .text = &.{"answer"} },
            .{ .text = &.{"two"} },
        });
        defer harness.deinit();

        try harness.run("first");
        try testing.expectEqualSlices(
            Tag,
            &.{
                .response,
                .agent_update,
                .prompt_start,
                .reply_start,
                .thinking_delta,
                .tool_call,
                .tool_result,
                .reply_start,
                .text_delta,
                .agent_update,
            },
            try joinedTags(arena, &harness.log),
        );
        const sent = harness.request(1).messages;
        try testing.expectEqualStrings("hm", sent[1].assistant.thinking);
        try testing.expectEqualDeep(
            provider.State{ .shape = .anthropic_messages, .model = "fake/model", .json = "[1]" },
            sent[1].assistant.state.?,
        );

        try harness.run("second");
        try testing.expectEqualStrings("hm", harness.request(2).messages[1].assistant.thinking);
        try testing.expectEqualStrings("[1]", harness.request(2).messages[1].assistant.state.?.json);
        try testing.expectEqualStrings("", harness.request(2).messages[3].assistant.thinking);
        try testing.expectEqual(null, harness.request(2).messages[3].assistant.state);
    }
}

test "each request names the model and a reasoning level that the model supports" {
    var seeds: helpers.Sim.Seeds = .selected;
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = sim.io(0);
        const leveled: models.Entry = .{
            .name = "leveled",
            .id = "provider/leveled",
            .provider = "fake",
            .levels = .init(.{ .off = null, .low = "l", .medium = null, .high = "h", .max = null }),
            .max_output = 0,
        };
        var harness: Harness = undefined;
        try harness.initWith(io, &.{.{ .text = &.{"a"} }}, &leveled);
        defer harness.deinit();

        try harness.run("go");

        try testing.expectEqualStrings("leveled", harness.request(0).model);
        try testing.expectEqual(protocol.Level.high, harness.request(0).level);
    }
}

const choices = [_]models.Entry{
    .{
        .name = "wide",
        .id = "provider/wide",
        .provider = "fake",
        .levels = .init(.{ .off = "none", .low = "low", .medium = null, .high = "high", .max = null }),
        .max_output = 0,
    },
    // Its provider is not set.
    .{ .name = "away", .id = "provider/away", .provider = "away", .max_output = 0 },
    .{ .name = "plain", .id = "provider/plain", .provider = "fake", .max_output = 0 },
    .{
        .name = "narrow",
        .id = "provider/narrow",
        .provider = "fake",
        .levels = .init(.{ .off = null, .low = "low", .medium = "medium", .high = null, .max = null }),
        .max_output = 0,
    },
};

const catalog_models = [_]models.Entry{
    .{ .name = "a", .id = "a", .provider = "fake", .max_output = 0 },
    .{
        .name = "b",
        .id = "b",
        .provider = "fake",
        .levels = .init(.{ .off = null, .low = null, .medium = null, .high = "high", .max = null }),
        .max_output = 0,
    },
};

fn replaceWith(arena: std.mem.Allocator, core: *Core, entries: []const models.Entry, fallback: []const u8) !void {
    core.replaceModels(entries, try models.fullNames(arena, entries), fallback);
}

/// The names in the last list of models that the UI got.
fn lastModels(harness: *Harness, arena: std.mem.Allocator) ![]const []const u8 {
    try harness.log.waitFor(.models, 1);
    var names: std.ArrayList([]const u8) = .empty;
    var index = harness.log.events.items.len;
    while (index > 0) {
        index -= 1;
        switch (harness.log.events.items[index]) {
            .models => |list| {
                for (list) |choice| try names.append(arena, choice.name);
                return names.items;
            },
            else => {},
        }
    }
    unreachable;
}

fn expectNotice(harness: *Harness, text: []const u8) !void {
    for (harness.log.events.items) |event| {
        if (event == .notice and std.mem.eql(u8, event.notice.text(), text)) return;
    }
    return error.TestExpectedNotice;
}

fn noticeTexts(harness: *Harness, arena: std.mem.Allocator) ![]const []const u8 {
    var texts: std.ArrayList([]const u8) = .empty;
    for (harness.log.events.items) |event| if (event == .notice) try texts.append(arena, event.notice.text());
    return texts.items;
}

test "replaceModels keeps selection by full name and notifies UI of selectable models" {
    var seeds: helpers.Sim.Seeds = .selected;
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = sim.io(0);
        var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        var harness: Harness = undefined;
        try harness.initModels(io, &.{.{ .text = &.{"hi"} }}, &catalog_models, .high);
        defer harness.deinit();
        try testing.expectEqual(.ok, try harness.setModel("b"));

        const next = [_]models.Entry{
            .{ .name = "c", .id = "c", .provider = "fake", .max_output = 0 },
            .{ .name = "later", .id = "later", .provider = "fake", .pending = true, .max_output = 0 },
            catalog_models[0],
            catalog_models[1],
        };
        try replaceWith(arena, harness.core, &next, "fake/a");
        const names = try lastModels(&harness, arena);
        try testing.expectEqual(3, names.len);
        try testing.expectEqualStrings("fake/c", names[0]);
        try testing.expectEqualStrings("fake/b", names[2]);
        try testing.expectEqualStrings("fake/b", harness.core.current("").model);
        try testing.expectEqual(protocol.Level.high, harness.core.current("").level);
        try testing.expectError(error.UnknownModel, harness.core.choose(harness.core.id, "later", null));

        try harness.run("go");
        try testing.expectEqualStrings("b", harness.request(0).model);
    }
}

test "core without a model refuses work until models arrive" {
    var seeds: helpers.Sim.Seeds = .selected;
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = sim.io(0);
        var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        var options = testOptions(&.{});
        options.models = &.{};
        options.model = null;
        var harness: Harness = undefined;
        try harness.initOptions(io, &.{.{ .text = &.{"hi"} }}, options);
        defer harness.deinit();

        try testing.expectEqualStrings("", harness.core.current("").model);
        try testing.expectEqual(.no_model, try harness.roundTrip(try harness.rootPrompt("go")));
        try testing.expectEqual(.no_model, try harness.setThinking(.high));
        try testing.expectError(error.NoModel, harness.core.choose(harness.core.id, null, .high));
        try testing.expect(!harness.core.trigger("", actions.compact.name));

        try replaceWith(arena, harness.core, &catalog_models, "fake/b");
        _ = try lastModels(&harness, arena);
        try testing.expectEqualStrings("fake/b", harness.core.current("").model);
        try testing.expectEqual(0, (try noticeTexts(&harness, arena)).len);
        var tries: usize = 0;
        while (!hasAction(try harness.core.actionList(arena, ""), actions.compact.name)) : (tries += 1) {
            if (tries == 500) return error.Timeout;
            try io.sleep(.fromMilliseconds(10), .awake);
        }
        try harness.run("go");
        try testing.expectEqualStrings("b", harness.request(0).model);
    }
}

test "core without a model restarts with null model" {
    var seeds: helpers.Sim.Seeds = .selected;
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = sim.io(0);
        var restart: FailingRestart = .{ .io = io };
        var options = testOptions(&.{});
        options.models = &.{};
        options.model = null;
        options.restart = restart.hook();
        var harness: Harness = undefined;
        try harness.initOptions(io, &.{}, options);
        defer harness.deinit();

        try testing.expectEqual(.ok, try harness.roundTrip(.{ .restart = .{} }));
        try restart.called.waitTimeout(io, .{ .duration = .{ .raw = .fromSeconds(5), .clock = .awake } });
        try testing.expect(restart.asked);
        try testing.expectEqual(null, restart.model);
    }
}

const late_pending: models.Entry = .{
    .name = "late",
    .id = "late",
    .provider = "fake",
    .pending = true,
    .max_output = 0,
};
const late_came: models.Entry = .{ .name = "late", .id = "vendor/late", .provider = "fake", .max_output = 0 };

test "prompt waits for a pending model and runs once it arrives" {
    var seeds: helpers.Sim.Seeds = .selected;
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = sim.io(0);
        var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const waiting = [_]models.Entry{ catalog_models[0], late_pending };
        var options = testOptions(&.{});
        options.models = &waiting;
        options.model = 1;
        var harness: Harness = undefined;
        try harness.initOptions(io, &.{.{ .text = &.{"hi"} }}, options);
        defer harness.deinit();

        try harness.submit("go");
        const other = [_]models.Entry{ catalog_models[0], catalog_models[1], late_pending };
        try replaceWith(arena, harness.core, &other, "fake/a");
        _ = try lastModels(&harness, arena);
        _ = try harness.roundTrip(.{ .status = .{} });
        harness.log.collect();
        try testing.expectEqual(0, harness.log.runEnds());
        try testing.expectEqualStrings("fake/late", harness.core.current("").model);

        const came = [_]models.Entry{ catalog_models[0], catalog_models[1], late_came };
        try replaceWith(arena, harness.core, &came, "fake/a");
        try harness.log.waitForRunEnds(1);
        try testing.expectEqualStrings("vendor/late", harness.request(0).id);
        try testing.expectEqual(0, (try noticeTexts(&harness, arena)).len);
    }
}

test "prompt for a missing pending model emits notice and falls back to default" {
    var seeds: helpers.Sim.Seeds = .selected;
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = sim.io(0);
        var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const waiting = [_]models.Entry{ catalog_models[0], late_pending };
        var options = testOptions(&.{});
        options.models = &waiting;
        options.model = 1;
        var harness: Harness = undefined;
        try harness.initOptions(io, &.{.{ .text = &.{"hi"} }}, options);
        defer harness.deinit();

        try harness.submit("go");
        try replaceWith(arena, harness.core, catalog_models[0..1], "fake/a");
        try harness.log.waitForRunEnds(1);
        const texts = try noticeTexts(&harness, arena);
        try testing.expectEqual(2, texts.len);
        try testing.expectEqualStrings("the model fake/late is not known any more; using fake/a", texts[0]);
        try testing.expectEqualStrings("the prompt did not run: the model fake/late is not available", texts[1]);
        try testing.expectEqual(0, harness.script.requests.items.len);
        try testing.expectEqualStrings("fake/a", harness.core.current("").model);
    }
}

test "interrupt ends a prompt waiting on a pending model" {
    var seeds: helpers.Sim.Seeds = .selected;
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = sim.io(0);
        var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const waiting = [_]models.Entry{ catalog_models[0], late_pending };
        var options = testOptions(&.{});
        options.models = &waiting;
        options.model = 1;
        var harness: Harness = undefined;
        try harness.initOptions(io, &.{.{ .text = &.{"hi"} }}, options);
        defer harness.deinit();

        try harness.submit("go");
        try harness.interrupt();
        try harness.log.waitForRunEnds(1);
        const texts = try noticeTexts(&harness, arena);
        try testing.expectEqual(1, texts.len);
        try testing.expectEqualStrings("interrupted", texts[0]);
        try testing.expectEqual(0, harness.script.requests.items.len);
    }
}

/// A `run_start` hook that holds the run of the agent `id` until `open` is set.
const RunGate = struct {
    io: std.Io,
    id: []const u8,
    entered: std.Io.Event = .unset,
    open: std.Io.Event = .unset,

    fn start(ctx: ?*anyopaque, run: tools.Context.Metadata, _: ?*const Latch, _: *Diagnostics) anyerror!void {
        const self: *RunGate = @ptrCast(@alignCast(ctx.?));
        if (!std.mem.eql(u8, run.agent_id.?, self.id)) return;
        self.entered.set(self.io);
        self.open.waitUncancelable(self.io);
    }
};

test "stop ends a child agent that waits for a pending model along with its idle parent" {
    var seeds: helpers.Sim.Seeds = .selected;
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = sim.io(0);
        var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        var kinds: tools.agent.Agents = .{};
        var gate: RunGate = .{ .io = io, .id = "s/2" };
        var builder: Registry.Builder = try .init(arena);
        try builder.register(kinds.tool());
        try builder.hook(.{ .name = "gate", .ctx = &gate, .run_start = RunGate.start });
        const registry = builder.registry();
        var options = testOptions(&.{});
        options.registry = &registry;
        options.models = catalog_models[0..1];
        var harness: Harness = undefined;
        try harness.initOptions(io, &.{
            .{
                .calls = &.{toolCall("call-1", "agent__spawn", "{\"title\":\"d\",\"prompt\":\"outer\"}")},
                .finish = .tool_calls,
                .prompt = "go",
            },
            .{ .text = &.{"waiting"}, .prompt = "go" },
            .{
                .calls = &.{toolCall("sub-1", "agent__spawn", "{\"title\":\"d\",\"prompt\":\"inner\"}")},
                .finish = .tool_calls,
                .prompt = "outer",
            },
            .{ .text = &.{"waiting"}, .prompt = "outer" },
        }, options);
        defer harness.deinit();
        defer gate.open.set(io);
        kinds.spawner = harness.core.spawner();

        try harness.run("go");
        gate.entered.waitUncancelable(io);
        try harness.script.waitForCount(4);
        for (0..10_000) |_| {
            if (!harness.inspect("s/1").running) break;
            try io.sleep(.fromMilliseconds(1), .awake);
        } else return error.Timeout;
        const pending: models.Entry = .{ .name = "a", .id = "a", .provider = "fake", .pending = true, .max_output = 0 };
        try replaceWith(arena, harness.core, &.{pending}, "fake/a");
        gate.open.set(io);
        for (0..10_000) |_| {
            if (harness.inspect("s/2").waiting_model) break;
            try io.sleep(.fromMilliseconds(1), .awake);
        } else return error.Timeout;

        try testing.expectEqual(.ok, try harness.roundTrip(.stop));
    }
}

test "subscribing after a detached interrupt delivers the notice once and returns queued prompts" {
    var seeds: helpers.Sim.Seeds = .selected;
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = sim.io(0);
        var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        var second: EventLog = .{ .io = io, .skip = helpers.isState };
        defer second.deinit();
        var harness: Harness = undefined;
        try harness.init(io, &.{.{ .text = &.{"par"}, .wait_for_abort = true }});
        defer harness.deinit();
        try harness.submit("one");
        try harness.log.waitFor(.text_delta, 1);
        try harness.submit("two");
        try harness.send(.detach);
        try harness.log.waitFor(.response, 3);
        try harness.interrupt();
        try harness.waitIdle(harness.core.id);

        try harness.sendFrom(second.deliveries(), .{ .attach = .{} });
        try harness.subscribeFrom(second.deliveries());
        try second.waitFor(.replay_end, 1);

        try testing.expectEqualSlices(Tag, &.{
            .response, .response, .prompts_returned, .notice, .response, .replay_start, .replay_end,
        }, try second.tags(arena));
        const got = second.events.items;
        try testing.expectEqual(0, got[2].prompts_returned.count);
        try testing.expectEqualStrings("two", got[2].prompts_returned.text);
        try testing.expectEqual(.warning, got[3].notice.kind);
    }
}

test "the calls of a reply that failed show as not run" {
    var seeds: helpers.Sim.Seeds = .selected;
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = sim.io(0);
        var harness: Harness = undefined;
        try harness.init(io, &.{.{ .calls = &.{toolCall("call-1", "nope", "{}")}, .fail = error.Provider }});
        defer harness.deinit();
        try harness.run("go");

        const result = for (harness.log.events.items) |event| {
            if (event == .tool_result) break event.tool_result;
        } else return error.TestUnexpectedResult;
        try testing.expectEqualStrings("call-1", result.call_id);
        try testing.expect(result.is_error);
        try testing.expectEqualStrings("not run", result.summary.text);
    }
}

/// The function of the action `hold`, which runs until `finish` or a stop ends it.
const Holding = struct {
    io: std.Io,
    entered: std.Io.Event = .unset,
    stopped: std.Io.Event = .unset,
    mutex: std.Io.Mutex = .init,
    ended: ?actions.Ended = null,

    fn caller(self: *Holding) actions.Caller {
        return .{ .ctx = self, .call = call, .stop = stop, .lookup = lookup };
    }

    fn lookup(_: *anyopaque, name: []const u8) ?i32 {
        return if (std.mem.eql(u8, name, "hold")) 1 else null;
    }

    fn call(
        ctx: *anyopaque,
        _: i32,
        _: []const u8,
        _: ?u32,
        _: []const u8,
        ended: actions.Ended,
    ) error{OutOfMemory}!void {
        const self: *Holding = @ptrCast(@alignCast(ctx));
        {
            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);
            self.ended = ended;
        }
        self.entered.set(self.io);
    }

    fn stop(ctx: *anyopaque) void {
        const self: *Holding = @ptrCast(@alignCast(ctx));
        self.stopped.set(self.io);
        self.finish();
    }

    /// Ends the function that runs, if one runs.
    fn finish(self: *Holding) void {
        const ended = ended: {
            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);
            const ended = self.ended orelse return;
            self.ended = null;
            break :ended ended;
        };
        ended.call();
    }
};

const within: std.Io.Timeout = .{ .duration = .{ .raw = .fromSeconds(5), .clock = .awake } };

/// Runs the action `hold` and waits until its function runs.
fn hold(harness: *Harness, holding: *Holding) !void {
    try testing.expectEqual(.ok, try harness.roundTrip(try runAction("hold", "")));
    try holding.entered.waitTimeout(harness.io, within);
}

/// The function of an action that a stop does not end. It raises an event when
/// `finish` ends it.
const Late = struct {
    holding: Holding,
    core: ?*Core = null,

    fn caller(self: *Late) actions.Caller {
        return .{ .ctx = self, .call = call, .stop = stop, .lookup = Holding.lookup };
    }

    fn call(
        ctx: *anyopaque,
        function: i32,
        args_json: []const u8,
        peer: ?u32,
        _: []const u8,
        ended: actions.Ended,
    ) error{OutOfMemory}!void {
        const self: *Late = @ptrCast(@alignCast(ctx));
        try Holding.call(&self.holding, function, args_json, peer, "", ended);
    }

    fn stop(ctx: *anyopaque) void {
        const self: *Late = @ptrCast(@alignCast(ctx));
        self.holding.stopped.set(self.holding.io);
    }

    fn finish(self: *Late) void {
        self.core.?.raise("", "test", "late");
        self.holding.finish();
    }
};

test "stop cancels open dialogs and waits for the functions of actions" {
    var seeds: helpers.Sim.Seeds = .selected;
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = sim.io(0);
        var received: DialogReplies = .{ .io = io };
        defer received.deinit();
        var late: Late = .{ .holding = .{ .io = io } };
        var options = testOptions(&.{});
        options.caller = late.caller();
        var harness: Harness = undefined;
        try harness.initOptions(io, &.{}, options);
        defer harness.deinit();
        late.core = harness.core;

        const open = try harness.core.openDialog(picked_dialog, received.handler());
        try harness.log.waitFor(.dialog_open, 1);
        try hold(&harness, &late.holding);
        var stopping = try io.concurrent(Core.stop, .{harness.core});
        var stopped = false;
        defer if (!stopped) {
            late.finish();
            stopping.await(io);
        };
        try late.holding.stopped.waitTimeout(io, within);
        late.finish();
        stopping.await(io);
        stopped = true;

        try harness.log.waitFor(.event, 1);
        try testing.expectEqual(1, harness.log.count(.event));
        try testing.expectEqual(1, received.replies.items.len);
        try testing.expectEqual(open, received.replies.items[0].id);
        try testing.expectEqual(dialogs.Answer.cancel, received.replies.items[0].answer);
    }
}

test "notices that come while no client subscribes reach the next client that subscribes" {
    var seeds: helpers.Sim.Seeds = .selected;
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = sim.io(0);
        var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const waiting = [_]models.Entry{ catalog_models[0], late_pending };
        var options = testOptions(&.{});
        options.models = &waiting;
        options.model = 1;
        var next: EventLog = .{ .io = io, .skip = helpers.isState };
        defer next.deinit();
        var harness: Harness = undefined;
        try harness.initOptions(io, &.{}, options);
        defer harness.deinit();
        try harness.send(.detach);
        try harness.log.waitFor(.response, 1);
        const notify = harness.core.notifier();
        notify.send(notify.ctx, .err, "the catalog could not be fetched");
        try replaceWith(arena, harness.core, catalog_models[0..1], "fake/a");
        const deadline = std.Io.Clock.awake.now(io).addDuration(.fromSeconds(5));
        while (!std.mem.eql(u8, harness.core.current("").model, "fake/a")) {
            if (!std.Io.Clock.awake.now(io).compare(.lt, deadline)) return error.Timeout;
            try io.sleep(.fromMilliseconds(1), .awake);
        }

        try harness.subscribeFrom(next.deliveries());
        try next.waitFor(.notice, 2);
        var texts: std.ArrayList([]const u8) = .empty;
        for (next.events.items) |event| if (event == .notice) try texts.append(arena, event.notice.text());
        try testing.expectEqualStrings("the catalog could not be fetched", texts.items[0]);
        try testing.expectEqualStrings("the model fake/late is not known any more; using fake/a", texts.items[1]);
    }
}

test "a UI receives catalog download progress" {
    var seeds: helpers.Sim.Seeds = .selected;
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = sim.io(0);
        const options = testOptions(&.{});
        var harness: Harness = undefined;
        try harness.initOptions(io, &.{}, options);
        defer harness.deinit();
        harness.log.skip = null;

        harness.core.catalogProgress(.{ .loading = 40 });
        try expectActivityOf(&harness.log, .{ .text = "Downloading model catalog", .progress = 40 }, true);
        harness.core.catalogProgress(.idle);
        try expectActivity(&harness.log, null);
    }
}

fn expectSelection(harness: *Harness, model: []const u8, level: ?protocol.Level) !void {
    const selected = harness.selection().?;
    try testing.expectEqualStrings(model, selected.model);
    try testing.expectEqual(level, selected.level);
}

test "attach reports model catalog and reasoning level, and selection validates agent ids" {
    var seeds: helpers.Sim.Seeds = .selected;
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = sim.io(0);
        var log: EventLog = .{ .io = io, .skip = helpers.isState };
        defer log.deinit();
        var second: EventLog = .{ .io = io, .skip = helpers.isState };
        defer second.deinit();
        var harness: Harness = undefined;
        try harness.initModels(io, &.{}, &choices, .medium);
        defer harness.deinit();

        try harness.send(.detach);
        try harness.log.waitFor(.response, 1);
        try harness.sendFrom(log.deliveries(), .{ .attach = .{} });
        try log.waitFor(.response, 1);

        const session = log.events.items[0].response.outcome.result.attach.snapshot.session;
        try testing.expectEqualStrings("fake/wide", session.model);
        try testing.expectEqual(protocol.Level.high, session.level.?);
        try testing.expectEqual(@as(usize, 3), session.models.len);
        try testing.expectEqualStrings("fake/wide", session.models[0].name);
        try testing.expectEqualSlices(protocol.Level, &.{ .off, .low, .high }, session.models[0].levels);
        try testing.expectEqualStrings("fake/plain", session.models[1].name);
        try testing.expectEqual(@as(usize, 0), session.models[1].levels.len);
        try testing.expectEqualStrings("fake/narrow", session.models[2].name);
        try testing.expectEqualSlices(protocol.Level, &.{ .low, .medium }, session.models[2].levels);

        try harness.sendFrom(log.deliveries(), .detach);
        try log.waitFor(.response, 2);
        try harness.attachAgain();

        try testing.expectEqual(
            .unknown_agent,
            try harness.roundTrip(.{ .set_model = .{
                .agent = try testing.allocator.dupe(u8, "call-9"),
                .model = try testing.allocator.dupe(u8, "plain"),
            } }),
        );
        for ([_][]const u8{ "call-9", "s/1", "s/", "t/0", "/0" }) |id| {
            try testing.expectEqual(
                .unknown_agent,
                try harness.roundTrip(.{ .set_thinking = .{
                    .agent = try testing.allocator.dupe(u8, id),
                    .level = .low,
                } }),
            );
        }
        for ([_][]const u8{ "s", "s/0" }, [_]protocol.Level{ .off, .low }) |id, level| {
            try testing.expectEqual(
                .ok,
                try harness.roundTrip(.{ .set_thinking = .{
                    .agent = try testing.allocator.dupe(u8, id),
                    .level = level,
                } }),
            );
            try expectSelection(&harness, "fake/wide", level);
        }
        try harness.sendFrom(second.deliveries(), .{ .attach = .{} });
        try harness.sendFrom(second.deliveries(), .{ .subscribe = .{
            .agent = try testing.allocator.dupe(u8, "s/0"),
        } });
        try harness.sendFrom(second.deliveries(), .{ .replay = .{ .agent = try testing.allocator.dupe(u8, "s/0") } });
        try second.waitFor(.replay_end, 1);
    }
}

test "model and thinking selection clamp levels, preserve requested level, and reject unknown models" {
    var seeds: helpers.Sim.Seeds = .selected;
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = sim.io(0);
        var harness: Harness = undefined;
        try harness.initModels(io, &.{}, &choices, .high);
        defer harness.deinit();

        try testing.expectEqual(.ok, try harness.setThinking(.off));
        try expectSelection(&harness, "fake/wide", .off);
        _ = try harness.setThinking(.low);
        try expectSelection(&harness, "fake/wide", .low);
        try testing.expectEqual(.ok, try harness.setModel("fake/plain"));
        try expectSelection(&harness, "fake/plain", null);
        try testing.expectEqual(.ok, try harness.setModel("narrow"));
        try expectSelection(&harness, "fake/narrow", .low);

        try testing.expectEqual(.ok, try harness.setModel("wide"));
        _ = try harness.setThinking(.medium);
        try expectSelection(&harness, "fake/wide", .high);
        try testing.expectEqual(.ok, try harness.setModel("narrow"));
        try expectSelection(&harness, "fake/narrow", .medium);

        const before = harness.log.count(.selection);
        for ([_][]const u8{ "nope", "away/narrow", "away" }) |bad| {
            try testing.expectEqual(.unknown_model, try harness.setModel(bad));
        }
        try testing.expectEqual(before, harness.log.count(.selection));
        try expectSelection(&harness, "fake/narrow", .medium);
    }
}

test "external model choice notifies UI and applies to next request" {
    var seeds: helpers.Sim.Seeds = .selected;
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = sim.io(0);
        var harness: Harness = undefined;
        try harness.initModels(io, &.{.{ .text = &.{"a"} }}, &choices, .high);
        defer harness.deinit();

        try harness.core.choose(harness.core.id, "narrow", null);
        try testing.expectEqualStrings("fake/narrow", harness.core.current("").model);
        try testing.expectEqual(protocol.Level.medium, harness.core.current("").level);
        try harness.log.waitFor(.selection, 1);
        try expectSelection(&harness, "fake/narrow", .medium);

        try harness.core.choose(harness.core.id, null, .low);
        try harness.log.waitFor(.selection, 2);
        try expectSelection(&harness, "fake/narrow", .low);

        try testing.expectError(error.UnknownModel, harness.core.choose(harness.core.id, "nope", null));
        try testing.expectError(error.ProviderUnavailable, harness.core.choose(harness.core.id, "away", null));
        try testing.expectEqualStrings("fake/narrow", harness.core.current("").model);

        try harness.run("go");
        try testing.expectEqualStrings("narrow", harness.request(0).model);
        try testing.expectEqual(protocol.Level.low, harness.request(0).level);

        _ = try harness.setModel("wide");
        try expectSelection(&harness, "fake/wide", .low);
    }
}

test "a change during a request applies from the next request of the same prompt" {
    var seeds: helpers.Sim.Seeds = .selected;
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = sim.io(0);
        var harness: Harness = undefined;
        try harness.initModels(io, &.{
            .{ .text = &.{"a"}, .calls = &.{toolCall("call-1", "nope", "{}")}, .hold = true, .finish = .tool_calls },
            .{ .text = &.{"done"} },
        }, &choices, .high);
        defer harness.deinit();

        try harness.submit("go");
        try harness.log.waitFor(.text_delta, 1);
        _ = try harness.setThinking(.off);
        _ = try harness.setModel("narrow");
        harness.script.release();
        try harness.log.waitForRunEnds(1);

        try testing.expectEqualStrings("wide", harness.request(0).model);
        try testing.expectEqual(protocol.Level.high, harness.request(0).level);
        try testing.expectEqualStrings("narrow", harness.request(1).model);
        try testing.expectEqual(protocol.Level.low, harness.request(1).level);
    }
}

const priced_model: models.Entry = .{
    .name = "priced",
    .id = "provider/priced",
    .provider = "fake",
    .context_window = 2000,
    .max_output = 0,
    .cost = .{ .input = 2, .output = 10, .cache_read = 1 },
};

test "each request reports its usage, what each model used in the session and its cost" {
    var seeds: helpers.Sim.Seeds = .selected;
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = sim.io(0);
        var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        var harness: Harness = undefined;
        try harness.initWith(io, &.{
            .{
                .calls = &.{toolCall("call-1", "nope", "{}")},
                .usage = .{ .input = 1000, .output = 100, .cache_read = 0 },
                .finish = .tool_calls,
            },
            .{ .text = &.{"done"}, .usage = .{ .input = 200, .output = 50, .cache_read = 1000 } },
            .{ .text = &.{"again"}, .usage = .{ .input = 10, .output = 5, .cache_read = 1250 } },
        }, &priced_model);
        defer harness.deinit();

        try harness.run("go");
        try harness.run("more");

        const reports = try harness.usage(arena);
        try testing.expectEqual(@as(usize, 3), reports.len);

        try testing.expectEqualStrings("fake/priced", reports[0].model);
        try testing.expectEqual(provider.Usage{ .input = 1000, .output = 100 }, reports[0].request);
        try testing.expectEqual(1, reports[0].session.map.count());
        try testing.expectEqual(reports[0].request, reports[0].session.map.get("fake/priced").?);
        try testing.expectEqual(@as(u64, 1100), reports[0].context_tokens);
        try testing.expectEqual(@as(u32, 2000), reports[0].context_window);

        try testing.expectEqual(provider.Usage{ .input = 200, .output = 50, .cache_read = 1000 }, reports[1].request);
        try testing.expectEqual(
            provider.Usage{ .input = 1200, .output = 150, .cache_read = 1000 },
            reports[1].session.map.get("fake/priced").?,
        );
        try testing.expectEqual(@as(u64, 1250), reports[1].context_tokens);

        try testing.expectEqual(
            provider.Usage{ .input = 1210, .output = 155, .cache_read = 2250 },
            reports[2].session.map.get("fake/priced").?,
        );
        try testing.expectEqual(@as(u64, 1265), reports[2].context_tokens);
        try testing.expectApproxEqAbs(@as(f64, 0.00622), reports[2].cost.usd, 1e-12);
        try testing.expectEqual(0, reports[2].cost.unpriced);
        try testing.expectApproxEqAbs(@as(f64, 0.00622), reports[2].costs.map.get("fake/priced").?, 1e-12);

        var status: ui_status.Status = .{ .model = "", .cwd = "" };
        try harness.core.fillUsage(arena, &status);
        try testing.expectEqual(provider.Usage{ .input = 1210, .output = 155, .cache_read = 2250 }, status.usage);
        try testing.expectApproxEqAbs(@as(f64, 0.00622), status.cost.usd, 1e-12);
        try testing.expectEqual(0, status.cost.unpriced);
        try testing.expectEqualStrings("fake/priced", status.models[0].name);
        try testing.expectApproxEqAbs(@as(f64, 0.00622), status.models[0].cost.?, 1e-12);
        try testing.expectEqual(ui_status.Status.Context{ .tokens = 1265, .window = 2000 }, status.context.?);
    }
}

test "an agent's usage counts its child agents' and keeps its own context size" {
    var seeds: helpers.Sim.Seeds = .selected;
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = sim.io(0);
        var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        var kinds: tools.agent.Agents = .{};
        const registry = try agentRegistry(arena, &kinds);
        var options = testOptions(&.{});
        options.registry = &registry;
        var harness: Harness = undefined;
        try harness.initOptions(io, &.{
            .{
                .calls = &.{toolCall("call-1", "agent__spawn", "{\"title\":\"look\",\"prompt\":\"find x\"}")},
                .usage = .{ .input = 300 },
                .finish = .tool_calls,
                .prompt = "go",
            },
            .{ .text = &.{"waiting"}, .hold = true, .prompt = "go" },
            .{ .text = &.{"found"}, .usage = .{ .input = 7 }, .hold = true, .prompt = "find x" },
            .{ .text = &.{"done"}, .usage = .{ .input = 320 }, .prompt = "go" },
        }, options);
        defer harness.deinit();
        kinds.spawner = harness.core.spawner();

        try harness.submit("go");
        try harness.script.waitForCount(3);
        const root = harness.core.id;
        const child = try arena.print("{s}/1", .{root});
        try testing.expectEqual(.ok, try harness.roundTrip(.{ .subscribe = .{
            .agent = try testing.allocator.dupe(u8, child),
        } }));
        harness.script.release();
        try harness.log.waitFor(.usage, 4);

        var mine: std.ArrayList(protocol.UsageReport) = .empty;
        var theirs: std.ArrayList(protocol.UsageReport) = .empty;
        for (harness.log.events.items, harness.log.agents.items) |event, agent| switch (event) {
            .usage => |report| try (if (std.mem.eql(u8, agent.?, child)) &theirs else &mine).append(arena, report),
            else => {},
        };
        try testing.expectEqual(1, theirs.items.len);
        try testing.expectEqual(provider.Usage{ .input = 7 }, theirs.items[0].request);
        try testing.expectEqual(7, meter.totalOf(theirs.items[0].session).input);
        try testing.expectEqual(@as(u64, 7), theirs.items[0].context_tokens);

        try testing.expectEqual(3, mine.items.len);
        try testing.expectEqual(provider.Usage{ .input = 300 }, mine.items[1].request);
        try testing.expectEqual(307, meter.totalOf(mine.items[1].session).input);
        try testing.expectEqual(@as(u64, 300), mine.items[1].context_tokens);
        try testing.expectEqual(627, meter.totalOf(mine.items[2].session).input);
        try testing.expectEqual(@as(u64, 320), mine.items[2].context_tokens);

        var status: ui_status.Status = .{ .model = "", .cwd = "" };
        try testing.expect(try harness.core.fillAgentUsage(arena, child, &status));
        try testing.expectEqual(7, status.usage.input);
        try testing.expect(try harness.core.fillAgentUsage(arena, root, &status));
        try testing.expectEqual(627, status.usage.input);
    }
}

test "usage arrives after the reply it belongs to and before the tool results" {
    var seeds: helpers.Sim.Seeds = .selected;
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = sim.io(0);
        var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        var harness: Harness = undefined;
        try harness.init(io, &.{
            .{
                .text = &.{"a"},
                .calls = &.{toolCall("call-1", "nope", "{}")},
                .usage = .{ .input = 1 },
                .finish = .tool_calls,
            },
            .{ .text = &.{"b"} },
        });
        defer harness.deinit();

        try harness.run("go");

        try testing.expectEqualSlices(
            Tag,
            &.{
                .response,
                .agent_update,
                .prompt_start,
                .reply_start,
                .text_delta,
                .tool_call,
                .usage,
                .tool_result,
                .reply_start,
                .text_delta,
                .agent_update,
            },
            try harness.log.tags(arena),
        );
    }
}

test "a model without a price leaves its use out of the cost until it has a price" {
    var seeds: helpers.Sim.Seeds = .selected;
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = sim.io(0);
        var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        var harness: Harness = undefined;
        try harness.init(io, &.{.{ .text = &.{"hi"}, .usage = .{ .input = 7, .output = 2 } }});
        defer harness.deinit();

        try harness.run("go");

        var status: ui_status.Status = .{ .model = "", .cwd = "" };
        try harness.core.fillUsage(arena, &status);
        try testing.expectEqual(meter.Spent{ .unpriced = 1 }, status.cost);
        try testing.expectEqual(null, status.models[0].cost);
        try testing.expectEqual(null, status.context);

        var priced = test_model;
        priced.cost = .{ .input = 1000, .output = 1000 };
        try replaceWith(arena, harness.core, try arena.dupe(models.Entry, &.{priced}), "");
        try harness.log.waitFor(.models, 1);
        try harness.core.fillUsage(arena, &status);
        try testing.expectApproxEqAbs(@as(f64, 0.009), status.cost.usd, 1e-12);
        try testing.expectEqual(0, status.cost.unpriced);
        try harness.log.waitFor(.usage, 2);
        const reports = try harness.usage(arena);
        try testing.expectEqual(meter.Spent{ .unpriced = 1 }, reports[0].cost);
        try testing.expectEqual(0, reports[0].costs.map.count());
        try testing.expectApproxEqAbs(@as(f64, 0.009), reports[1].cost.usd, 1e-12);
    }
}

test "an interrupted request and a failed request still report their usage" {
    var seeds: helpers.Sim.Seeds = .selected;
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = sim.io(0);
        var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        var harness: Harness = undefined;
        try harness.initWith(io, &.{
            .{ .text = &.{"par"}, .usage = .{ .input = 30, .output = 3 }, .wait_for_abort = true },
            .{ .usage = .{ .input = 40, .output = 4 }, .fail = error.Provider },
        }, &priced_model);
        defer harness.deinit();

        try harness.submit("first");
        try harness.log.waitFor(.text_delta, 1);
        try harness.interrupt();
        try harness.log.waitForRunEnds(1);
        try harness.run("second");

        const reports = try harness.usage(arena);
        try testing.expectEqual(@as(usize, 2), reports.len);
        try testing.expectEqual(provider.Usage{ .input = 30, .output = 3 }, reports[0].request);
        try testing.expectEqual(
            provider.Usage{ .input = 70, .output = 7 },
            reports[1].session.map.get("fake/priced").?,
        );
    }
}

/// Hooks that count the starts and ends of runs.
const RunCounts = struct {
    starts: std.atomic.Value(u32) = .init(0),
    ends: std.atomic.Value(u32) = .init(0),

    fn hook(self: *RunCounts) Hook {
        return .{ .name = "counts", .ctx = self, .run_start = start, .run_end = end };
    }

    fn start(ctx: ?*anyopaque, _: tools.Context.Metadata, _: ?*const Latch, _: *Diagnostics) anyerror!void {
        const self: *RunCounts = @ptrCast(@alignCast(ctx.?));
        _ = self.starts.fetchAdd(1, .monotonic);
    }

    fn end(ctx: ?*anyopaque, _: tools.Context.Metadata, _: *Diagnostics) anyerror!void {
        const self: *RunCounts = @ptrCast(@alignCast(ctx.?));
        _ = self.ends.fetchAdd(1, .monotonic);
    }
};

/// Hooks that log the agent of each `run_start` and `run_end`, and continue
/// the run of the agent `again` once.
const AgentRuns = struct {
    io: std.Io,
    again: ?[]const u8 = null,
    lock: std.Io.Mutex = .init,
    buffer: [1024]u8 = undefined,
    log: std.ArrayList(u8) = .empty,
    continued: bool = false,

    fn hook(self: *AgentRuns) Hook {
        self.log = .initBuffer(&self.buffer);
        return .{ .name = "agents", .ctx = self, .run_start = start, .before_run_end = beforeEnd, .run_end = end };
    }

    fn start(ctx: ?*anyopaque, run: tools.Context.Metadata, _: ?*const Latch, _: *Diagnostics) anyerror!void {
        const self: *AgentRuns = @ptrCast(@alignCast(ctx.?));
        self.note("start", run);
    }

    fn beforeEnd(
        ctx: ?*anyopaque,
        _: std.mem.Allocator,
        run: tools.Context.Metadata,
        _: ?*const Latch,
        _: *Diagnostics,
    ) !?[]const u8 {
        const self: *AgentRuns = @ptrCast(@alignCast(ctx.?));
        self.lock.lockUncancelable(self.io);
        defer self.lock.unlock(self.io);
        const again = self.again orelse return null;
        if (self.continued or !std.mem.eql(u8, run.agent_id.?, again)) return null;
        self.continued = true;
        return "check again";
    }

    fn end(ctx: ?*anyopaque, run: tools.Context.Metadata, _: *Diagnostics) anyerror!void {
        const self: *AgentRuns = @ptrCast(@alignCast(ctx.?));
        self.note("end", run);
    }

    fn note(self: *AgentRuns, what: []const u8, run: tools.Context.Metadata) void {
        self.lock.lockUncancelable(self.io);
        defer self.lock.unlock(self.io);
        self.log.printAssumeCapacity("{s} {s};", .{ what, run.agent_id.? });
    }

    fn count(self: *AgentRuns, entry: []const u8) usize {
        self.lock.lockUncancelable(self.io);
        defer self.lock.unlock(self.io);
        return std.mem.count(u8, self.log.items, entry);
    }
};

fn agentRunsRegistry(arena: std.mem.Allocator, kinds: *tools.agent.Agents, runs: *AgentRuns) !Registry {
    var builder: Registry.Builder = try .init(arena);
    try builder.register(kinds.tool());
    try builder.hook(runs.hook());
    return builder.registry();
}

test "the run hooks fire for each agent's run and name its agent" {
    var seeds: helpers.Sim.Seeds = .selected;
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = sim.io(0);
        var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        var kinds: tools.agent.Agents = .{};
        var runs: AgentRuns = .{ .io = io };
        const registry = try agentRunsRegistry(arena, &kinds, &runs);
        var options = testOptions(&.{});
        options.registry = &registry;
        var harness: Harness = undefined;
        try harness.initOptions(io, &.{
            .{
                .calls = &.{toolCall("call-1", "agent__spawn", "{\"title\":\"look\",\"prompt\":\"find x\"}")},
                .finish = .tool_calls,
                .prompt = "go",
            },
            .{ .text = &.{"waiting"}, .prompt = "go" },
            .{ .text = &.{"x is here"}, .hold = true, .prompt = "find x" },
            .{ .text = &.{"done"}, .prompt = "go" },
        }, options);
        defer harness.deinit();
        kinds.spawner = harness.core.spawner();

        try harness.runAndWake("go");

        try testing.expectEqual(1, runs.count("start s/1;"));
        try testing.expectEqual(1, runs.count("end s/1;"));
        const root = harness.core.id;
        try testing.expectEqual(2, runs.count(try arena.print("start {s};", .{root})));
        try testing.expectEqual(2, runs.count(try arena.print("end {s};", .{root})));
    }
}

test "a before_run_end hook continues a child agent's run" {
    var seeds: helpers.Sim.Seeds = .selected;
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = sim.io(0);
        var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        var kinds: tools.agent.Agents = .{};
        var runs: AgentRuns = .{ .io = io, .again = "s/1" };
        const registry = try agentRunsRegistry(arena, &kinds, &runs);
        var options = testOptions(&.{});
        options.registry = &registry;
        var harness: Harness = undefined;
        try harness.initOptions(io, &.{
            .{
                .calls = &.{toolCall("call-1", "agent__spawn", "{\"title\":\"look\",\"prompt\":\"find x\"}")},
                .finish = .tool_calls,
                .prompt = "go",
            },
            .{ .text = &.{"waiting"}, .prompt = "go" },
            .{ .text = &.{"x is here"}, .prompt = "find x" },
            .{ .text = &.{"x is still here"}, .hold = true, .prompt = "find x" },
            .{ .text = &.{"done"}, .prompt = "go" },
        }, options);
        defer harness.deinit();
        kinds.spawner = harness.core.spawner();

        try harness.runAndWake("go");

        const again = harness.script.answered(3).?.messages;
        try testing.expectEqualStrings("check again", again[again.len - 1].user.text);
        const back = harness.script.answered(4).?.messages;
        try testing.expectEqualStrings("agent 1 finished\n\nx is still here", back[back.len - 1].event.text);
        try testing.expectEqual(1, runs.count("start s/1;"));
        try testing.expectEqual(1, runs.count("end s/1;"));
    }
}

/// A `run_start` hook that holds each child agent's run until `open` is set.
const ChildGate = struct {
    io: std.Io,
    entered: std.Io.Event = .unset,
    open: std.Io.Event = .unset,

    fn start(ctx: ?*anyopaque, run: tools.Context.Metadata, _: ?*const Latch, _: *Diagnostics) anyerror!void {
        const self: *ChildGate = @ptrCast(@alignCast(ctx.?));
        if (run.parent == null) return;
        self.entered.set(self.io);
        self.open.waitUncancelable(self.io);
    }
};

test "a child agent interrupted during its run_start hooks ends its run" {
    var seeds: helpers.Sim.Seeds = .selected;
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = sim.io(0);
        var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena_state.deinit();
        var kinds: tools.agent.Agents = .{};
        var gate: ChildGate = .{ .io = io };
        var builder: Registry.Builder = try .init(arena_state.allocator());
        try builder.register(kinds.tool());
        try builder.hook(.{ .name = "gate", .ctx = &gate, .run_start = ChildGate.start });
        const registry = builder.registry();
        var options = testOptions(&.{});
        options.registry = &registry;
        var harness: Harness = undefined;
        try harness.initOptions(io, &.{
            .{
                .calls = &.{toolCall("call-1", "agent__spawn", "{\"title\":\"look\",\"prompt\":\"find x\"}")},
                .finish = .tool_calls,
                .prompt = "go",
            },
            .{ .text = &.{"waiting"}, .hold = true, .prompt = "go" },
            .{ .text = &.{"done"}, .prompt = "go" },
        }, options);
        defer harness.deinit();
        defer gate.open.set(io);
        kinds.spawner = harness.core.spawner();

        try harness.submit("go");
        gate.entered.waitUncancelable(io);
        try harness.script.waitForCount(2);
        try testing.expectEqual(.ok, try harness.roundTrip(.{ .interrupt = try testing.allocator.dupe(u8, "s/1") }));
        gate.open.set(io);
        try harness.log.waitFor(.job_end, 1);
        harness.script.release();
        try harness.script.waitForCount(3);
        try harness.log.waitForRunEnds(1);

        const woken = harness.script.answered(2).?.messages;
        try testing.expectStringEndsWith(woken[woken.len - 1].event.text, "[the child agent was stopped]");
    }
}

/// A `run_start` hook that selects a thinking level for the agent of the run.
const StartSelect = struct {
    core: *Core = undefined,

    fn start(ctx: ?*anyopaque, run: tools.Context.Metadata, _: ?*const Latch, _: *Diagnostics) anyerror!void {
        const self: *StartSelect = @ptrCast(@alignCast(ctx.?));
        try self.core.choose(run.agent_id.?, null, .high);
    }
};

test "a run_start hook can select the model of its agent" {
    var seeds: helpers.Sim.Seeds = .selected;
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = sim.io(0);
        var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena_state.deinit();
        var kinds: tools.agent.Agents = .{};
        var select: StartSelect = .{};
        var builder: Registry.Builder = try .init(arena_state.allocator());
        try builder.register(kinds.tool());
        try builder.hook(.{ .name = "select", .ctx = &select, .run_start = StartSelect.start });
        const registry = builder.registry();
        var options = testOptions(&.{});
        options.registry = &registry;
        var harness: Harness = undefined;
        try harness.initOptions(io, &.{
            .{
                .calls = &.{toolCall("call-1", "agent__spawn", "{\"title\":\"look\",\"prompt\":\"find x\"}")},
                .finish = .tool_calls,
                .prompt = "go",
            },
            .{ .text = &.{"waiting"}, .prompt = "go" },
            .{ .text = &.{"x is here"}, .hold = true, .prompt = "find x" },
            .{ .text = &.{"done"}, .prompt = "go" },
        }, options);
        defer harness.deinit();
        select.core = harness.core;
        kinds.spawner = harness.core.spawner();

        try harness.runAndWake("go");
        try testing.expectEqual(4, harness.script.count());
    }
}

test "prompts queued during the last reply of a run continue the run" {
    var seeds: helpers.Sim.Seeds = .selected;
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = sim.io(0);
        var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        var counts: RunCounts = .{};
        var builder: Registry.Builder = try .init(arena);
        try builder.hook(counts.hook());
        const registry = builder.registry();
        var options = testOptions(&.{});
        options.registry = &registry;
        var harness: Harness = undefined;
        try harness.initOptions(io, &.{
            .{ .text = &.{"one"}, .hold = true },
            .{ .text = &.{"two"} },
        }, options);
        defer harness.deinit();

        try harness.submit("first");
        try harness.log.waitFor(.text_delta, 1);
        try harness.submit("second");
        try harness.submit("third");
        harness.script.release();
        try harness.log.waitForRunEnds(1);

        try testing.expectEqualSlices(
            Tag,
            &.{
                .response,
                .agent_update,
                .prompt_start,
                .reply_start,
                .text_delta,
                .response,
                .response,
                .prompt_start,
                .prompt_start,
                .reply_start,
                .text_delta,
                .agent_update,
            },
            try harness.log.tags(arena),
        );
        try testing.expectEqual(
            protocol.Response{ .id = 2, .outcome = .{ .result = .send_prompt } },
            harness.log.events.items[5].response,
        );
        try testing.expectEqual(2, harness.script.requests.items.len);
        try expectMessages(&.{
            .{ .user = .{ .text = "first" } },
            .{ .assistant = .{ .text = "one", .tool_calls = &.{} } },
            .{ .user = .{ .text = "second" } },
            .{ .user = .{ .text = "third" } },
        }, harness.request(1).messages);
        try testing.expectEqual(1, counts.starts.load(.monotonic));
        try testing.expectEqual(1, counts.ends.load(.monotonic));
    }
}

/// Continues a run with the prompt "again" while `left` is above zero.
const Continuer = struct {
    left: std.atomic.Value(u32),
    calls: std.atomic.Value(u32) = .init(0),
    /// The id of the only agent whose runs it continues. Null continues
    /// the runs of every agent.
    agent: ?[]const u8 = null,

    fn hook(self: *Continuer) Hook {
        return .{ .name = "continuer", .ctx = self, .before_run_end = beforeEnd };
    }

    fn beforeEnd(
        ctx: ?*anyopaque,
        _: std.mem.Allocator,
        run: tools.Context.Metadata,
        _: ?*const Latch,
        _: *Diagnostics,
    ) anyerror!?[]const u8 {
        const self: *Continuer = @ptrCast(@alignCast(ctx.?));
        if (self.agent) |only| if (!std.mem.eql(u8, only, run.agent_id.?)) return null;
        _ = self.calls.fetchAdd(1, .monotonic);
        if (self.left.load(.monotonic) == 0) return null;
        _ = self.left.fetchSub(1, .monotonic);
        return "again";
    }
};

fn continuingRegistry(arena: std.mem.Allocator, counts: *RunCounts, continuer: *Continuer) !Registry {
    var builder: Registry.Builder = try .init(arena);
    try builder.hook(counts.hook());
    try builder.hook(continuer.hook());
    return builder.registry();
}

test "a before_run_end hook continues the run with its prompt" {
    var seeds: helpers.Sim.Seeds = .selected;
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = sim.io(0);
        var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        var counts: RunCounts = .{};
        var continuer: Continuer = .{ .left = .init(1) };
        const registry = try continuingRegistry(arena, &counts, &continuer);
        var options = testOptions(&.{});
        options.registry = &registry;
        var harness: Harness = undefined;
        try harness.initOptions(io, &.{ .{ .text = &.{"one"} }, .{ .text = &.{"two"} } }, options);
        defer harness.deinit();

        try harness.run("first");
        try testing.expectEqual(2, harness.script.requests.items.len);
        try expectMessages(&.{
            .{ .user = .{ .text = "first" } },
            .{ .assistant = .{ .text = "one", .tool_calls = &.{} } },
            .{ .user = .{ .text = "again" } },
        }, harness.request(1).messages);
        try testing.expectEqual(1, counts.starts.load(.monotonic));
        try testing.expectEqual(1, counts.ends.load(.monotonic));
        try testing.expectEqual(2, continuer.calls.load(.monotonic));
        try testing.expectEqual(1, harness.log.runEnds());
        var shown = false;
        for (harness.log.events.items) |event| switch (event) {
            .user_message => |prompt| shown = shown or std.mem.eql(u8, prompt.text, "again"),
            else => {},
        };
        try testing.expect(shown);
    }
}

test "before_run_end hooks continue any agent's run a limited number of times in a row" {
    var seeds: helpers.Sim.Seeds = .selected;
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = sim.io(0);
        const call: Scripted.Step = .{
            .calls = &.{toolCall("call-1", "agent__spawn", "{\"title\":\"look\",\"prompt\":\"find x\"}")},
            .finish = .tool_calls,
            .prompt = "go",
        };
        const first_look: Scripted.Step = .{ .text = &.{"more"}, .hold = true, .prompt = "find x" };
        const looks: [Loop.max_continues]Scripted.Step = @splat(.{ .text = &.{"more"}, .prompt = "find x" });
        const goes: [Loop.max_continues + 1]Scripted.Step = @splat(.{ .text = &.{"more"}, .prompt = "go" });
        const waits: [2]Scripted.Step = .{
            .{ .text = &.{"waiting"}, .prompt = "go" },
            .{ .text = &.{"done"}, .prompt = "go" },
        };
        const Case = struct { agent: ?[]const u8, steps: []const Scripted.Step, runs: usize };
        const cases = [_]Case{
            .{ .agent = null, .steps = &goes, .runs = 1 },
            .{ .agent = "s/1", .steps = &(.{ call, first_look } ++ looks ++ waits), .runs = 2 },
        };
        for (cases) |case| {
            var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
            defer arena_state.deinit();
            var kinds: tools.agent.Agents = .{};
            var continuer: Continuer = .{ .left = .init(1000) };
            var builder: Registry.Builder = try .init(arena_state.allocator());
            try builder.register(kinds.tool());
            try builder.hook(continuer.hook());
            const registry = builder.registry();
            var options = testOptions(&.{});
            options.registry = &registry;
            var sub: EventLog = .{ .io = io };
            defer sub.deinit();
            var harness: Harness = undefined;
            try harness.initOptions(io, case.steps, options);
            defer harness.deinit();
            kinds.spawner = harness.core.spawner();
            continuer.agent = case.agent orelse harness.core.root.agentId();

            try harness.submit("go");
            if (case.agent) |id| {
                try harness.log.waitFor(.agent_start, 1);
                try harness.sendFrom(sub.deliveries(), .{ .subscribe = .{
                    .agent = try testing.allocator.dupe(u8, id),
                } });
                try harness.log.waitForRunEnds(1);
            }
            harness.script.release();
            try harness.script.waitForCount(case.steps.len);
            try harness.log.waitForRunEnds(case.runs);

            const target = if (case.agent != null) &sub else &harness.log;
            try target.waitFor(.notice, 1);
            try testing.expectEqual(case.steps.len, harness.script.count());
            try testing.expectEqual(Loop.max_continues, continuer.calls.load(.monotonic));
            try testing.expectEqual(1, target.count(.notice));
            if (case.agent != null) try testing.expectEqual(0, harness.log.count(.notice));
            try testing.expectEqualStrings(
                "before_run_end hooks continued a run 8 times in a row, so it ends",
                firstNotice(target).?,
            );
        }
    }
}

test "a new run of any agent resets how often before_run_end hooks continued it" {
    var seeds: helpers.Sim.Seeds = .selected;
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = sim.io(0);
        const twice = 2 * (Loop.max_continues + 1);
        const goes: [twice]Scripted.Step = @splat(.{ .text = &.{"more"}, .prompt = "go" });
        const looks: [twice]Scripted.Step = @splat(.{ .text = &.{"more"}, .prompt = "find x" });
        const tree: [4]Scripted.Step = .{
            .{
                .calls = &.{toolCall("call-1", "agent__spawn", "{\"title\":\"look\",\"prompt\":\"find x\"}")},
                .finish = .tool_calls,
                .prompt = "go",
            },
            .{
                .calls = &.{toolCall("call-2", "agent__spawn", "{\"title\":\"dig\",\"prompt\":\"dig\"}")},
                .finish = .tool_calls,
                .prompt = "find x",
            },
            .{ .text = &.{"deep"}, .hold = true, .prompt = "dig" },
            .{ .text = &.{"waiting"}, .prompt = "go" },
        };
        const done: Scripted.Step = .{ .text = &.{"done"}, .prompt = "go" };
        const Case = struct { agent: ?[]const u8, steps: []const Scripted.Step };
        const cases = [_]Case{
            .{ .agent = null, .steps = &goes },
            .{ .agent = "s/1", .steps = &(tree ++ looks ++ .{done}) },
        };
        for (cases) |case| {
            var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
            defer arena_state.deinit();
            var kinds: tools.agent.Agents = .{};
            var continuer: Continuer = .{ .left = .init(1000) };
            var builder: Registry.Builder = try .init(arena_state.allocator());
            try builder.register(kinds.tool());
            try builder.hook(continuer.hook());
            const registry = builder.registry();
            var options = testOptions(&.{});
            options.registry = &registry;
            var sub: EventLog = .{ .io = io };
            defer sub.deinit();
            var harness: Harness = undefined;
            try harness.initOptions(io, case.steps, options);
            defer harness.deinit();
            kinds.spawner = harness.core.spawner();
            continuer.agent = case.agent orelse harness.core.root.agentId();

            try harness.submit("go");
            if (case.agent) |id| {
                try harness.log.waitFor(.agent_start, 1);
                try harness.sendFrom(sub.deliveries(), .{ .subscribe = .{
                    .agent = try testing.allocator.dupe(u8, id),
                } });
            }
            const target = if (case.agent != null) &sub else &harness.log;
            try target.waitFor(.notice, 1);
            if (case.agent == null) {
                try harness.log.waitForRunEnds(1);
                harness.core.raise("", "bash", "job 1 ended");
            } else harness.script.release();
            try target.waitFor(.notice, 2);
            try harness.log.waitForRunEnds(2);

            try testing.expectEqual(2 * Loop.max_continues, continuer.calls.load(.monotonic));
        }
    }
}

fn firstNotice(log: *EventLog) ?[]const u8 {
    for (log.events.items) |event| switch (event) {
        .notice => |notice| return notice.text(),
        else => {},
    };
    return null;
}

test "an interrupted run ends without the before_run_end hooks" {
    var seeds: helpers.Sim.Seeds = .selected;
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = sim.io(0);
        var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        var counts: RunCounts = .{};
        var continuer: Continuer = .{ .left = .init(1) };
        const registry = try continuingRegistry(arena, &counts, &continuer);
        var options = testOptions(&.{});
        options.registry = &registry;
        var harness: Harness = undefined;
        try harness.initOptions(io, &.{.{ .text = &.{"par"}, .wait_for_abort = true }}, options);
        defer harness.deinit();

        try harness.submit("go");
        try harness.log.waitFor(.text_delta, 1);
        try harness.interrupt();
        try harness.log.waitForRunEnds(1);
        try testing.expectEqual(1, harness.script.requests.items.len);
        try testing.expectEqual(0, continuer.calls.load(.monotonic));
        try testing.expectEqual(1, counts.ends.load(.monotonic));
    }
}

/// Holds its first `before_run_end` call until `go` is set. Returns no prompt.
const HeldEnd = struct {
    io: std.Io,
    entered: std.Io.Event = .unset,
    go: std.Io.Event = .unset,
    calls: std.atomic.Value(u32) = .init(0),

    fn hook(self: *HeldEnd) Hook {
        return .{ .name = "held", .ctx = self, .before_run_end = beforeEnd };
    }

    fn beforeEnd(
        ctx: ?*anyopaque,
        _: std.mem.Allocator,
        _: tools.Context.Metadata,
        _: ?*const Latch,
        _: *Diagnostics,
    ) anyerror!?[]const u8 {
        const self: *HeldEnd = @ptrCast(@alignCast(ctx.?));
        if (self.calls.fetchAdd(1, .monotonic) == 0) {
            self.entered.set(self.io);
            self.go.waitUncancelable(self.io);
        }
        return null;
    }
};

test "a prompt queued during before_run_end hooks continues the run" {
    var seeds: helpers.Sim.Seeds = .selected;
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = sim.io(0);
        var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        var counts: RunCounts = .{};
        var held: HeldEnd = .{ .io = io };
        var builder: Registry.Builder = try .init(arena);
        try builder.hook(counts.hook());
        try builder.hook(held.hook());
        const registry = builder.registry();
        var options = testOptions(&.{});
        options.registry = &registry;
        var harness: Harness = undefined;
        try harness.initOptions(io, &.{ .{ .text = &.{"one"} }, .{ .text = &.{"two"} } }, options);
        defer harness.deinit();

        try harness.submit("first");
        held.entered.waitUncancelable(io);
        try harness.submit("second");
        held.go.set(io);
        try harness.log.waitForRunEnds(1);

        try testing.expectEqual(2, harness.script.requests.items.len);
        try expectMessages(&.{
            .{ .user = .{ .text = "first" } },
            .{ .assistant = .{ .text = "one", .tool_calls = &.{} } },
            .{ .user = .{ .text = "second" } },
        }, harness.request(1).messages);
        try testing.expectEqual(1, counts.starts.load(.monotonic));
        try testing.expectEqual(1, counts.ends.load(.monotonic));
        try testing.expectEqual(1, harness.log.runEnds());
    }
}

/// A tool that holds its call until `go` is set.
const Blocker = struct {
    io: std.Io,
    entered: std.Io.Event = .unset,
    go: std.Io.Event = .unset,

    fn execute(tool: *const tools.Tool, _: tools.Context, arena: std.mem.Allocator, _: []const u8) tools.Result {
        const self: *Blocker = @ptrCast(@alignCast(tool.ctx.?));
        self.entered.set(self.io);
        self.go.waitUncancelable(self.io);
        return tools.plainResult(arena, "blocked", false);
    }

    fn registry(self: *Blocker, arena: std.mem.Allocator) !Registry {
        var builder: Registry.Builder = try .init(arena);
        try builder.register(
            .{
                .name = "block",
                .description = "Blocks.",
                .parameters_json = "{\"type\":\"object\"}",
                .ctx = self,
                .execute = execute,
            },
        );
        return builder.registry();
    }
};

/// A tool that sets the activity text, then waits like `Blocker`.
const Stating = struct {
    io: std.Io,
    entered: std.Io.Event = .unset,
    go: std.Io.Event = .unset,

    fn execute(tool: *const tools.Tool, ctx: tools.Context, arena: std.mem.Allocator, _: []const u8) tools.Result {
        const self: *Stating = @ptrCast(@alignCast(tool.ctx.?));
        if (ctx.activity) |activity| activity.set(activity.ctx, "Reading tests");
        self.entered.set(self.io);
        self.go.waitUncancelable(self.io);
        return tools.plainResult(arena, "ok", false);
    }
};

test "tool activity text reaches current and attaching UIs without persisting across runs" {
    var seeds: helpers.Sim.Seeds = .selected;
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = sim.io(0);
        var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena_state.deinit();
        var stating: Stating = .{ .io = io };
        var builder: Registry.Builder = try .init(arena_state.allocator());
        try builder.register(
            .{
                .name = "status",
                .description = "",
                .parameters_json = "{\"type\":\"object\"}",
                .ctx = &stating,
                .execute = Stating.execute,
            },
        );
        const registry = builder.registry();
        var options = testOptions(&.{});
        options.registry = &registry;
        var next: EventLog = .{ .io = io, .skip = helpers.isActionState };
        defer next.deinit();
        var harness: Harness = undefined;
        try harness.initOptions(io, &.{
            .{ .calls = &.{toolCall("call-1", "status", "{}")}, .finish = .tool_calls },
            .{ .text = &.{"done"} },
            .{ .text = &.{"partial"}, .wait_for_abort = true },
        }, options);
        defer harness.deinit();
        defer stating.go.set(io);
        harness.log.skip = null;

        try harness.submit("go");
        try stating.entered.waitTimeout(io, within);
        try expectActivity(&harness.log, "Reading tests");
        stating.go.set(io);
        try expectActivity(&harness.log, null);

        try harness.submit("again");
        try expectActivity(&harness.log, "Working");

        try harness.send(.detach);
        try harness.log.waitFor(.response, harness.log.count(.response) + 1);
        try harness.sendFrom(next.deliveries(), .{ .attach = .{} });
        try next.waitFor(.response, 1);
        try testing.expectEqualStrings("Working", attachedRun(&next, harness.core.id).?.activity.?.text);
        try harness.subscribeFrom(next.deliveries());
        try testing.expect(harness.core.trigger("", "interrupt"));
        try harness.sendFrom(next.deliveries(), .detach);
        try next.waitFor(.response, 3);
    }
}

test "a UI that attaches during a run gets the activity, and a repeated activity is sent once" {
    var seeds: helpers.Sim.Seeds = .selected;
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = sim.io(0);
        const Repeating = struct {
            const Self = @This();
            io: std.Io,
            go: std.Io.Event = .unset,

            fn execute(
                tool: *const tools.Tool,
                ctx: tools.Context,
                arena: std.mem.Allocator,
                _: []const u8,
            ) tools.Result {
                const self: *Self = @ptrCast(@alignCast(tool.ctx.?));
                if (ctx.activity) |activity| activity.set(activity.ctx, "Reading tests");
                self.go.waitUncancelable(self.io);
                if (ctx.activity) |activity| activity.set(activity.ctx, "Reading tests");
                return tools.plainResult(arena, "ok", false);
            }
        };

        var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena_state.deinit();
        var repeating: Repeating = .{ .io = io };
        var builder: Registry.Builder = try .init(arena_state.allocator());
        try builder.register(.{
            .name = "status",
            .description = "",
            .parameters_json = "{\"type\":\"object\"}",
            .ctx = &repeating,
            .execute = Repeating.execute,
        });
        const registry = builder.registry();
        var options = testOptions(&.{});
        options.registry = &registry;
        var next: EventLog = .{ .io = io, .skip = helpers.isActionState };
        defer next.deinit();
        var harness: Harness = undefined;
        try harness.initOptions(io, &.{
            .{ .calls = &.{toolCall("call-1", "status", "{}")}, .finish = .tool_calls },
            .{ .text = &.{"done"} },
        }, options);
        defer harness.deinit();
        defer repeating.go.set(io);
        harness.log.skip = null;

        try harness.submit("go");
        try expectActivity(&harness.log, "Reading tests");

        try harness.send(.detach);
        try harness.log.waitFor(.response, harness.log.count(.response) + 1);
        try harness.sendFrom(next.deliveries(), .{ .attach = .{} });
        try next.waitFor(.response, 1);
        try testing.expectEqualStrings("Reading tests", attachedRun(&next, harness.core.id).?.activity.?.text);
        try harness.subscribeFrom(next.deliveries());
        const shown = next.events.items.len;
        repeating.go.set(io);
        try next.waitForRunEnds(1);
        var reading: usize = 0;
        for (next.events.items[shown..]) |event| if (event == .agent_update) {
            const activity = event.agent_update.state.activity orelse continue;
            reading += @intFromBool(std.mem.eql(u8, activity.text, "Reading tests"));
        };
        try testing.expectEqual(0, reading);
        try harness.sendFrom(next.deliveries(), .detach);
        try next.waitFor(.response, 2);
    }
}

test "prompts submitted during a call join the next request of the same run, in order" {
    var seeds: helpers.Sim.Seeds = .selected;
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = sim.io(0);
        var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        var tmp = try helpers.TempDir.init(io);
        defer tmp.cleanup();
        const journal = try testing.allocator.create(Journal);
        try journal.create(io, tmp.dir, session_id, "/work");
        var blocker: Blocker = .{ .io = io };
        const registry = try blocker.registry(arena);
        var options = testOptions(&.{});
        options.registry = &registry;
        options.journal = journal;
        var harness: Harness = undefined;
        try harness.initOptions(io, &.{
            .{ .calls = &.{toolCall("call-1", "block", "{}")}, .finish = .tool_calls },
            .{ .text = &.{"steered"} },
        }, options);
        defer harness.deinit();
        defer blocker.go.set(io);

        try harness.submit("go");
        try blocker.entered.waitTimeout(io, within);
        try harness.submit("left");
        try harness.submit("right");
        blocker.go.set(io);
        try harness.log.waitForRunEnds(1);

        try testing.expectEqualSlices(
            Tag,
            &.{
                .response,
                .agent_update,
                .prompt_start,
                .reply_start,
                .tool_call,
                .tool_start,
                .response,
                .response,
                .tool_result,
                .prompt_start,
                .prompt_start,
                .reply_start,
                .text_delta,
                .agent_update,
            },
            try harness.log.tags(arena),
        );
        try testing.expectEqual(2, harness.script.requests.items.len);
        const sent = harness.request(1).messages;
        try testing.expectEqual(5, sent.len);
        try testing.expectEqualStrings("blocked", sent[2].tool_result.text);
        try testing.expectEqualStrings("left", sent[3].user.text);
        try testing.expectEqualStrings("right", sent[4].user.text);

        harness.core.stop();
        const text = try tmp.dir.readFileAlloc(io, session_id ++ ".jsonl", arena, .limited(1 << 20));
        const file = try Journal.read(arena, text);
        try testing.expectEqual(7, file.path.len);
        try testing.expectEqualStrings("go", file.path[0].user.text);
        try testing.expect(file.path[1] == .selection);
        try testing.expect(file.path[3] == .tool_result);
        try testing.expectEqualStrings("left", file.path[4].user.text);
        try testing.expectEqualStrings("right", file.path[5].user.text);
        try testing.expectEqualStrings("steered", file.path[6].assistant.text);
    }
}

test "an interrupt during a call returns the prompts that wait for its next request" {
    var seeds: helpers.Sim.Seeds = .selected;
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = sim.io(0);
        var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        var blocker: Blocker = .{ .io = io };
        const registry = try blocker.registry(arena);
        var options = testOptions(&.{});
        options.registry = &registry;
        var harness: Harness = undefined;
        try harness.initOptions(
            io,
            &.{.{ .calls = &.{toolCall("call-1", "block", "{}")}, .finish = .tool_calls }},
            options,
        );
        defer harness.deinit();
        defer blocker.go.set(io);

        try harness.submit("go");
        try blocker.entered.waitTimeout(io, within);
        try harness.submit("left");
        try harness.submit("right");
        try harness.interrupt();
        blocker.go.set(io);
        try harness.log.waitForRunEnds(1);

        try testing.expectEqual(1, harness.log.count(.prompt_start));
        try testing.expectEqual(1, harness.script.requests.items.len);
        const returned = for (harness.log.events.items) |event| {
            if (event == .prompts_returned) break event.prompts_returned;
        } else return error.TestUnexpectedResult;
        try testing.expectEqual(2, returned.count);
        try testing.expectEqualStrings("left\n\nright", returned.text);
    }
}

test "recall returns queued prompts to editor while run continues" {
    var seeds: helpers.Sim.Seeds = .selected;
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = sim.io(0);
        var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        var blocker: Blocker = .{ .io = io };
        const registry = try blocker.registry(arena);
        var options = testOptions(&.{});
        options.registry = &registry;
        var harness: Harness = undefined;
        try harness.initOptions(io, &.{
            .{ .calls = &.{toolCall("call-1", "block", "{}")}, .finish = .tool_calls },
            .{ .text = &.{"done"} },
        }, options);
        defer harness.deinit();
        defer blocker.go.set(io);

        try harness.submit("go");
        try blocker.entered.waitTimeout(io, within);
        try testing.expect(!harness.core.trigger("", "recall"));
        try harness.submit("left");
        try harness.submit("right");
        try testing.expect(harness.core.trigger("", "recall"));
        try harness.log.waitFor(.prompts_returned, 1);
        blocker.go.set(io);
        try harness.log.waitForRunEnds(1);

        try testing.expectEqual(1, harness.log.count(.prompt_start));
        try testing.expectEqual(0, harness.log.count(.notice));
        try testing.expectEqual(2, harness.script.requests.items.len);
        try testing.expectEqualStrings("blocked", harness.request(1).messages[2].tool_result.text);
        const returned = for (harness.log.events.items) |event| {
            if (event == .prompts_returned) break event.prompts_returned;
        } else return error.TestUnexpectedResult;
        try testing.expectEqual(2, returned.count);
        try testing.expectEqualStrings("left\n\nright", returned.text);
        try testing.expect(!harness.core.trigger("", "recall"));
    }
}

test "submit with interrupt redirects a stream mid-turn without an interrupted notice" {
    var seeds: helpers.Sim.Seeds = .selected;
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = sim.io(0);
        var harness: Harness = undefined;
        try harness.init(io, &.{
            .{ .text = &.{"partial"}, .wait_for_abort = true },
            .{ .text = &.{"redirected"} },
        });
        defer harness.deinit();

        try harness.submit("first");
        try harness.log.waitFor(.text_delta, 1);

        const req: Request.Method = .{ .send_prompt = .{
            .agent = try testing.allocator.dupe(u8, harness.core.id),
            .text = try testing.allocator.dupe(u8, "actually do B"),
            .interrupt = true,
        } };
        try testing.expectEqual(.ok, try harness.roundTrip(req));
        try harness.log.waitForRunEnds(1);

        try testing.expectEqual(0, harness.log.count(.notice));
        try testing.expectEqual(1, harness.log.runEnds());
        try testing.expectEqual(2, harness.script.requests.items.len);
        try expectMessages(&.{
            .{ .user = .{ .text = "first" } },
            .{ .assistant = .{ .text = "partial", .tool_calls = &.{} } },
            .{ .user = .{ .text = "actually do B" } },
        }, harness.request(1).messages);
    }
}

test "send_now interrupts a running tool call and sends queued prompts in the same run" {
    var seeds: helpers.Sim.Seeds = .selected;
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = sim.io(0);
        var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();

        const Abortable = struct {
            entered: std.Io.Event = .unset,

            const Self = @This();

            fn exec(tool: *const tools.Tool, ctx: tools.Context, a: std.mem.Allocator, _: []const u8) tools.Result {
                const self: *Self = @ptrCast(@alignCast(tool.ctx.?));
                var wake: std.Io.Event = .unset;
                var listener: Latch.Listener = .{ .event = &wake };
                ctx.abort.listen(ctx.io, &listener);
                defer ctx.abort.unlisten(ctx.io, &listener);
                self.entered.set(ctx.io);
                while (!ctx.abort.isSet()) {
                    wake.waitUncancelable(ctx.io);
                    wake.reset();
                }
                return tools.plainResult(a, "aborted by user", true);
            }
        };

        var tool_state: Abortable = .{};
        var builder: Registry.Builder = try .init(arena);
        try builder.register(.{
            .name = "wait_abort",
            .description = "Waits until aborted.",
            .parameters_json = "{}",
            .ctx = &tool_state,
            .execute = Abortable.exec,
        });
        const registry = builder.registry();
        var options = testOptions(&.{});
        options.registry = &registry;
        var harness: Harness = undefined;
        try harness.initOptions(io, &.{
            .{
                .calls = &.{
                    toolCall("call-1", "wait_abort", "{}"),
                    toolCall("call-2", "wait_abort", "{}"),
                },
                .finish = .tool_calls,
            },
            .{ .text = &.{"done"} },
        }, options);
        defer harness.deinit();

        try harness.submit("go");
        try tool_state.entered.waitTimeout(io, within);
        try testing.expect(!harness.core.trigger("", "send_now"));

        try harness.submit("switch course");
        try testing.expect(harness.core.trigger("", "send_now"));
        try harness.log.waitForRunEnds(1);

        try testing.expectEqual(0, harness.log.count(.notice));
        try testing.expectEqual(1, harness.log.runEnds());
        try testing.expectEqual(2, harness.script.requests.items.len);
        const msgs = harness.request(1).messages;
        try testing.expectEqualStrings("aborted by user", msgs[2].tool_result.text);
        try testing.expectEqualStrings("not run: aborted by user", msgs[3].tool_result.text);
        try testing.expectEqualStrings("switch course", msgs[4].user.text);
        try testing.expect(!harness.core.trigger("", "send_now"));
    }
}

test "submit with interrupt starts a normal run when idle" {
    var seeds: helpers.Sim.Seeds = .selected;
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = sim.io(0);
        var harness: Harness = undefined;
        try harness.init(io, &.{.{ .text = &.{"ok"} }});
        defer harness.deinit();

        const req: Request.Method = .{ .send_prompt = .{
            .agent = try testing.allocator.dupe(u8, harness.core.id),
            .text = try testing.allocator.dupe(u8, "hello"),
            .interrupt = true,
        } };
        try testing.expectEqual(.ok, try harness.roundTrip(req));
        try harness.log.waitForRunEnds(1);

        try testing.expectEqual(0, harness.log.count(.notice));
        try testing.expectEqual(1, harness.script.requests.items.len);
        try expectMessages(&.{.{ .user = .{ .text = "hello" } }}, harness.request(0).messages);
    }
}

fn sendEvent(targets: []const []const u8, interrupt: bool, run_if_idle: bool) !Request.Method {
    return owned_mem.dupe(testing.allocator, Request.Method{ .send_event = .{
        .agents = targets,
        .source = "watcher",
        .text = "changed",
        .interrupt = interrupt,
        .run_if_idle = run_if_idle,
    } });
}

test "send_event with visible false delivers to the model while skipping live UI and replay" {
    var seeds: helpers.Sim.Seeds = .selected;
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = sim.io(0);
        var tmp = try helpers.TempDir.init(io);
        defer tmp.cleanup();
        const journal = try testing.allocator.create(Journal);
        try journal.create(io, tmp.dir, "20261210T120000-abcdef01", tmp.path());

        var options = testOptions(&.{});
        options.journal = journal;
        options.session_dir = tmp.dir;
        options.cwd = tmp.path();

        var harness: Harness = undefined;
        try harness.initOptions(io, &.{.{ .text = &.{"handled"} }}, options);
        defer harness.deinit();

        const req = try owned_mem.dupe(testing.allocator, Request.Method{ .send_event = .{
            .agents = &.{harness.core.id},
            .source = "watcher",
            .text = "silent signal",
            .visible = false,
        } });
        try testing.expectEqual(.ok, try harness.roundTrip(req));
        try harness.log.waitForRunEnds(1);

        try testing.expectEqual(0, harness.log.count(.event));
        try expectMessages(
            &.{.{ .event = .{ .source = "watcher", .text = "silent signal" } }},
            harness.request(0).messages,
        );

        var replay_log: EventLog = .{ .io = io };
        defer replay_log.deinit();
        const second = try harness.core.connect(replay_log.deliveries(), null);
        defer second.close();
        try testing.expect(second.requests().send(.{
            .id = 1,
            .method = .{ .subscribe = .{ .agent = try testing.allocator.dupe(u8, harness.core.id) } },
        }));
        try replay_log.waitFor(.response, 1);
        try testing.expect(second.requests().send(.{
            .id = 2,
            .method = .{ .replay = .{ .agent = try testing.allocator.dupe(u8, harness.core.id) } },
        }));
        try replay_log.waitFor(.replay_end, 1);
        try testing.expectEqual(0, replay_log.count(.event));
    }
}

test "send_event to an idle agent starts a run" {
    var seeds: helpers.Sim.Seeds = .selected;
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = sim.io(0);
        var harness: Harness = undefined;
        try harness.init(io, &.{.{ .text = &.{"seen"} }});
        defer harness.deinit();

        try testing.expectEqual(.ok, try harness.roundTrip(try sendEvent(&.{harness.core.id}, false, true)));
        try harness.log.waitForRunEnds(1);
        try expectMessages(&.{
            .{ .event = .{ .source = "watcher", .text = "changed" } },
        }, harness.request(0).messages);
    }
}

test "send_event without run_if_idle waits for the next run" {
    var seeds: helpers.Sim.Seeds = .selected;
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = sim.io(0);
        var harness: Harness = undefined;
        try harness.init(io, &.{.{ .text = &.{"answer"} }});
        defer harness.deinit();

        try testing.expectEqual(.ok, try harness.roundTrip(try sendEvent(&.{harness.core.id}, false, false)));
        try testing.expectEqual(1, harness.log.count(.event));
        try testing.expectEqual(0, harness.script.requests.items.len);
        try harness.run("go");
        try expectMessages(&.{
            .{ .event = .{ .source = "watcher", .text = "changed" } },
            .{ .user = .{ .text = "go" } },
        }, harness.request(0).messages);
    }
}

test "send_event with an unknown agent delivers to no agent" {
    var seeds: helpers.Sim.Seeds = .selected;
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = sim.io(0);
        var harness: Harness = undefined;
        try harness.init(io, &.{});
        defer harness.deinit();

        const unknown = try testing.allocator.print("{s}/9", .{harness.core.id});
        defer testing.allocator.free(unknown);
        try testing.expectEqual(
            .unknown_agent,
            try harness.roundTrip(try sendEvent(&.{ harness.core.id, unknown }, false, true)),
        );
        try testing.expectEqual(.invalid, try harness.roundTrip(try sendEvent(&.{}, false, true)));
        try testing.expectEqual(
            .invalid,
            try harness.roundTrip(try sendEvent(&.{ harness.core.id, harness.core.id }, false, true)),
        );
        try testing.expectEqual(0, harness.log.count(.event));
        try testing.expectEqual(0, harness.script.requests.items.len);
    }
}

test "send_event to an agent whose event list is full is refused with busy" {
    var seeds: helpers.Sim.Seeds = .selected;
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = sim.io(0);
        var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        var harness: Harness = undefined;
        try harness.init(io, &.{
            .{ .text = &.{"busy"}, .hold = true },
            .{ .text = &.{"done"} },
        });
        defer harness.deinit();

        try harness.submit("go");
        try harness.log.waitFor(.text_delta, 1);
        const event: Core.Sending.Payload = .{ .event = .{ .source = "watcher", .text = "changed" } };
        for (0..Core.max_events) |_| {
            try testing.expect(!harness.core.sendPayloadFrom(arena, null, &.{0}, event, false, true).is_error);
        }
        try testing.expectEqual(.busy, try harness.roundTrip(try sendEvent(&.{harness.core.id}, false, true)));
        harness.script.release();
        try harness.log.waitForRunEnds(1);
        try testing.expectEqual(Core.max_events, harness.log.count(.event));
    }
}

test "send_event with interrupt steers a running agent" {
    var seeds: helpers.Sim.Seeds = .selected;
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = sim.io(0);
        var harness: Harness = undefined;
        try harness.init(io, &.{
            .{ .text = &.{"partial"}, .wait_for_abort = true },
            .{ .text = &.{"handled"} },
        });
        defer harness.deinit();

        try harness.submit("go");
        try harness.log.waitFor(.text_delta, 1);
        try testing.expectEqual(.ok, try harness.roundTrip(try sendEvent(&.{harness.core.id}, true, true)));
        try harness.log.waitForRunEnds(1);
        try testing.expectEqual(1, harness.log.runEnds());
        try expectMessages(&.{
            .{ .user = .{ .text = "go" } },
            .{ .assistant = .{ .text = "partial", .tool_calls = &.{} } },
            .{ .event = .{ .source = "watcher", .text = "changed" } },
        }, harness.request(1).messages);
    }
}

test "send_event reaches every agent it names" {
    var seeds: helpers.Sim.Seeds = .selected;
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = sim.io(0);
        var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        var kinds: tools.agent.Agents = .{};
        const registry = try agentRegistry(arena, &kinds);
        var options = testOptions(&.{});
        options.registry = &registry;
        var harness: Harness = undefined;
        try harness.initOptions(io, &.{
            .{
                .calls = &.{toolCall("a", "agent__spawn", "{\"title\":\"one\",\"prompt\":\"look\"}")},
                .finish = .tool_calls,
                .prompt = "go",
            },
            .{ .text = &.{"looking"}, .prompt = "look", .hold = true },
            .{ .text = &.{"waiting"}, .prompt = "go" },
            .{ .text = &.{"root saw"}, .prompt = "go" },
            .{ .text = &.{"child saw"}, .prompt = "look" },
            .{ .text = &.{"noted"}, .prompt = "go" },
        }, options);
        defer harness.deinit();
        kinds.spawner = harness.core.spawner();

        try harness.run("go");
        try harness.script.waitForCount(3);
        const child = try arena.print("{s}/1", .{harness.core.id});
        try testing.expectEqual(.ok, try harness.roundTrip(try sendEvent(&.{ harness.core.id, child }, false, true)));
        try harness.script.waitForCount(4);
        harness.script.release();
        try harness.script.waitForCount(6);
        for (harness.script.requests.items[3..5]) |request| {
            const watched = for (request.messages) |message| {
                if (message == .event and std.mem.eql(u8, message.event.source, "watcher")) break true;
            } else false;
            try testing.expect(watched);
        }
    }
}

test "sendPayloadFrom with run_if_idle false to a quiescent child ignores agent limit and creates no work" {
    var seeds: helpers.Sim.Seeds = .selected;
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = sim.io(0);
        var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        var kinds: tools.agent.Agents = .{};
        const registry = try agentRegistry(arena, &kinds);
        var options = testOptions(&.{});
        options.registry = &registry;
        options.limits.agents = 1;
        var harness: Harness = undefined;
        try harness.initOptions(io, &.{
            .{
                .calls = &.{toolCall("a", "agent__spawn", "{\"title\":\"one\",\"prompt\":\"look\"}")},
                .finish = .tool_calls,
                .prompt = "go",
            },
            .{ .text = &.{"child1 done"}, .prompt = "look", .hold = true },
            .{ .text = &.{"root saw spawn"}, .prompt = "go" },
            .{ .text = &.{"root saw child1"}, .prompt = "go" },
            .{
                .calls = &.{toolCall("b", "agent__spawn", "{\"title\":\"two\",\"prompt\":\"stay\"}")},
                .finish = .tool_calls,
                .prompt = "go",
            },
            .{ .text = &.{"child2 busy"}, .prompt = "stay", .hold = true },
            .{ .text = &.{"root saw spawn2"}, .prompt = "go" },
            .{ .text = &.{"root saw child2"}, .prompt = "go" },
        }, options);
        defer harness.deinit();
        kinds.spawner = harness.core.spawner();

        try harness.run("go");
        try harness.script.waitForCount(3);
        harness.script.release();
        try harness.script.waitForCount(4);
        try harness.log.waitForRunEndsOf(harness.core.id, 2);
        harness.script.released.reset();

        try harness.run("second");
        try harness.script.waitForCount(7);
        try harness.log.waitForRunEndsOf(harness.core.id, 3);

        const quiet: Core.Sending.Payload = .{
            .event = .{ .source = "watcher", .text = "quiet-note", .run_if_idle = false },
        };
        const res = harness.core.sendPayloadFrom(arena, harness.core.id, &.{1}, quiet, false, true);
        try testing.expect(!res.is_error);
        try testing.expect(std.mem.find(u8, res.text, "job ") == null);
        try testing.expectEqual(7, harness.script.requests.items.len);

        harness.script.release();
        try harness.script.waitForCount(8);
        try harness.log.waitForRunEndsOf(harness.core.id, 4);
    }
}

test "send_event without run_if_idle during manual compaction does not start a run" {
    var seeds: helpers.Sim.Seeds = .selected;
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = sim.io(0);
        var harness: Harness = undefined;
        try harness.initOptions(io, &.{
            .{ .text = &.{"first"} },
            .{ .text = &.{"summary"}, .hold = true },
            .{ .text = &.{"after"} },
        }, compactingOptions());
        defer harness.deinit();

        try harness.run("hello");
        try testing.expectEqual(.ok, try harness.roundTrip(.{ .run_action = .{
            .agent = try testing.allocator.dupe(u8, harness.core.id),
            .name = try testing.allocator.dupe(u8, "compact"),
        } }));
        try harness.script.waitForCount(2);

        try testing.expectEqual(.ok, try harness.roundTrip(try sendEvent(&.{harness.core.id}, false, false)));
        harness.script.release();
        try harness.log.waitFor(.compaction, 1);
        try testing.expectEqual(.ok, try harness.roundTrip(.{ .status = .{} }));
        try testing.expectEqual(2, harness.script.requests.items.len);

        try harness.run("next");
        try testing.expectEqual(3, harness.script.requests.items.len);
        const msgs = harness.request(2).messages;
        const saw_event = for (msgs) |m| {
            if (m == .event and std.mem.eql(u8, m.event.text, "changed")) break true;
        } else false;
        try testing.expect(saw_event);
    }
}

test "send_event without run_if_idle keeps FIFO order behind a held event" {
    var seeds: helpers.Sim.Seeds = .selected;
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = sim.io(0);
        var harness: Harness = undefined;
        try harness.init(io, &.{
            .{ .text = &.{"partial"}, .wait_for_abort = true },
            .{ .text = &.{"after"} },
        });
        defer harness.deinit();

        try harness.submit("go");
        try harness.log.waitFor(.text_delta, 1);
        try testing.expectEqual(.ok, try harness.roundTrip(try harness.interruptRoot()));
        try harness.log.waitForRunEnds(1);

        try testing.expectEqual(.ok, try harness.roundTrip(.{ .send_event = .{
            .agents = try testing.allocator.dupe([]const u8, &.{try testing.allocator.dupe(u8, harness.core.id)}),
            .source = try testing.allocator.dupe(u8, "first"),
            .text = try testing.allocator.dupe(u8, "one"),
            .run_if_idle = true,
        } }));
        try testing.expectEqual(.ok, try harness.roundTrip(.{ .send_event = .{
            .agents = try testing.allocator.dupe([]const u8, &.{try testing.allocator.dupe(u8, harness.core.id)}),
            .source = try testing.allocator.dupe(u8, "second"),
            .text = try testing.allocator.dupe(u8, "two"),
            .run_if_idle = false,
        } }));
        try testing.expectEqual(1, harness.script.requests.items.len);

        try harness.run("resume");
        var first_idx: ?usize = null;
        var second_idx: ?usize = null;
        for (harness.request(1).messages, 0..) |m, idx| {
            if (m == .event and std.mem.eql(u8, m.event.source, "first")) first_idx = idx;
            if (m == .event and std.mem.eql(u8, m.event.source, "second")) second_idx = idx;
        }
        try testing.expect(first_idx != null);
        try testing.expect(second_idx != null);
        try testing.expect(first_idx.? < second_idx.?);
    }
}

test "an event sent to an agent whose event list is full is refused" {
    var seeds: helpers.Sim.Seeds = .selected;
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = sim.io(0);
        var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        var harness: Harness = undefined;
        try harness.init(io, &.{
            .{ .text = &.{"busy"}, .hold = true },
            .{ .text = &.{"done"} },
        });
        defer harness.deinit();

        try harness.submit("go");
        try harness.log.waitFor(.text_delta, 1);
        const event: Core.Sending.Payload = .{ .event = .{ .source = "watcher", .text = "changed" } };
        for (0..Core.max_events) |_| {
            try testing.expect(!harness.core.sendPayloadFrom(arena, null, &.{0}, event, false, true).is_error);
        }
        const refused = harness.core.sendPayloadFrom(arena, null, &.{0}, event, false, true);
        try testing.expect(refused.is_error);
        try testing.expectEqualStrings("not sent to agent 0: the event list is full", refused.text);

        harness.script.release();
        try harness.log.waitForRunEnds(1);
        try testing.expectEqual(Core.max_events, harness.log.count(.event));
    }
}

test "interruptFrom supports custom reason and sendPayloadFrom supports urgent event steering" {
    var seeds: helpers.Sim.Seeds = .selected;
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = sim.io(0);
        var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        {
            var harness: Harness = undefined;
            try harness.init(io, &.{
                .{ .text = &.{"partial"}, .wait_for_abort = true },
                .{ .text = &.{"next reply"} },
            });
            defer harness.deinit();

            try harness.submit("go");
            try harness.log.waitFor(.text_delta, 1);
            const res = harness.core.interruptFrom(arena, null, 0, "budget exceeded");
            try testing.expect(!res.is_error);
            try harness.log.waitForRunEnds(1);

            var saw_reason = false;
            for (harness.log.events.items) |ev| {
                if (ev != .notice or ev.notice.kind != .warning) continue;
                if (std.mem.eql(u8, ev.notice.text(), "budget exceeded")) saw_reason = true;
            }
            try testing.expect(saw_reason);

            try harness.run("resume");
            try expectMessages(&.{
                .{ .user = .{ .text = "go" } },
                .{ .assistant = .{ .text = "partial", .tool_calls = &.{} } },
                .{ .event = .{ .source = "user", .text = "budget exceeded" } },
                .{ .user = .{ .text = "resume" } },
            }, harness.request(1).messages);
        }

        {
            var harness: Harness = undefined;
            try harness.init(io, &.{
                .{ .text = &.{"partial"}, .wait_for_abort = true },
                .{ .text = &.{"handled"} },
            });
            defer harness.deinit();

            try harness.submit("go");
            try harness.log.waitFor(.text_delta, 1);
            const res = harness.core.sendPayloadFrom(arena, null, &.{0}, .{ .event = .{
                .source = "watcher",
                .text = "config changed",
            } }, true, true);
            try testing.expect(!res.is_error);
            try harness.log.waitForRunEnds(1);

            try testing.expectEqual(0, harness.log.count(.notice));
            try testing.expectEqual(1, harness.log.runEnds());
            try expectMessages(&.{
                .{ .user = .{ .text = "go" } },
                .{ .assistant = .{ .text = "partial", .tool_calls = &.{} } },
                .{ .event = .{ .source = "watcher", .text = "config changed" } },
            }, harness.request(1).messages);
        }

        {
            var harness: Harness = undefined;
            try harness.init(io, &.{
                .{ .text = &.{"started cleanly"} },
            });
            defer harness.deinit();

            const res = harness.core.sendPayloadFrom(arena, null, &.{0}, .{ .event = .{
                .source = "watcher",
                .text = "wake up",
            } }, true, true);
            try testing.expect(!res.is_error);
            try harness.log.waitForRunEnds(1);

            try testing.expectEqual(0, harness.log.count(.notice));
            try testing.expectEqual(1, harness.script.count());
            try expectMessages(&.{
                .{ .event = .{ .source = "watcher", .text = "wake up" } },
            }, harness.request(0).messages);
        }
    }
}

test "a full queue refuses a prompt" {
    var seeds: helpers.Sim.Seeds = .selected;
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = sim.io(0);
        var harness: Harness = undefined;
        try harness.init(io, &.{.{ .text = &.{"a"}, .hold = true }});
        defer harness.deinit();
        try harness.submit("running");
        try harness.log.waitFor(.text_delta, 1);

        for (0..Core.max_queued) |_| try harness.submit("queued");
        try harness.submit("refused");
        const events = harness.log.events.items;
        var queued: usize = 0;
        for (events) |message| {
            if (message != .response or message.response.outcome != .result) continue;
            queued += @intFromBool(message.response.outcome.result == .send_prompt);
        }
        try testing.expectEqual(Core.max_queued + 1, queued);
        try testing.expect(events[events.len - 1].response.outcome.err.code == .refused);
    }
}

test "an interrupt returns the queued prompts in order and runs none of them" {
    var seeds: helpers.Sim.Seeds = .selected;
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = sim.io(0);
        var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        var harness: Harness = undefined;
        try harness.init(io, &.{.{ .text = &.{"par"}, .wait_for_abort = true }});
        defer harness.deinit();

        try harness.submit("first");
        try harness.log.waitFor(.text_delta, 1);
        try harness.submit("second");
        try harness.submit("  ");
        try harness.submit("third");
        try harness.interrupt();
        try harness.log.waitForRunEnds(1);

        try testing.expectEqualSlices(
            Tag,
            &.{
                .response,
                .agent_update,
                .prompt_start,
                .reply_start,
                .text_delta,
                .response,
                .response,
                .response,
                .response,
                .notice,
                .prompts_returned,
                .agent_update,
            },
            try harness.log.tags(arena),
        );
        const returned = harness.log.events.items[10].prompts_returned;
        try testing.expectEqual(3, returned.count);
        try testing.expectEqualStrings("second\n\nthird", returned.text);
        try testing.expectEqual(1, harness.script.requests.items.len);
    }
}

test "stopping the agent during a run ends the run and drops queued prompts" {
    var seeds: helpers.Sim.Seeds = .selected;
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = sim.io(0);
        var harness: Harness = undefined;
        try harness.init(io, &.{.{ .text = &.{"par"}, .wait_for_abort = true }});
        defer harness.deinit();

        try harness.submit("first");
        try harness.log.waitFor(.text_delta, 1);
        try harness.submit("second");
        harness.core.stop();
        try harness.log.waitForRunEnds(1);
        try testing.expectEqual(@as(usize, 1), harness.script.requests.items.len);
        const has_warning = for (harness.log.events.items) |ev| {
            if (ev == .notice and ev.notice.kind == .warning) break true;
        } else false;
        try testing.expect(has_warning);
    }
}

test "an event with bytes that are not UTF-8 reaches the user, the provider and the session file as text" {
    var seeds: helpers.Sim.Seeds = .selected;
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = sim.io(0);
        var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        var tmp = try helpers.TempDir.init(io);
        defer tmp.cleanup();
        const journal = try testing.allocator.create(Journal);
        try journal.create(io, tmp.dir, session_id, "/work");
        var options = testOptions(&.{});
        options.journal = journal;
        var harness: Harness = undefined;
        try harness.initOptions(io, &.{.{ .text = &.{"seen"} }}, options);
        defer harness.deinit();

        harness.core.raise("", "ba\xffsh", "job \xff ended \xe2\x82");
        try harness.log.waitForRunEnds(1);
        harness.core.stop();

        const shown = harness.log.events.items[0].event;
        try testing.expectEqualStrings("ba\u{FFFD}sh", shown.source);
        try testing.expectEqualStrings("job \u{FFFD} ended \u{FFFD}", shown.text);
        const body = try http.bodyOf(chat_completions, arena, .{
            .system = "system",
            .messages = harness.request(0).messages,
            .tools = .empty,
            .model = &test_model,
        });
        const sent = body.get("messages").?.array.items;
        try testing.expectEqualStrings(
            "<event source=\"ba\u{FFFD}sh\">job \u{FFFD} ended \u{FFFD}</event>",
            sent[sent.len - 1].object.get("content").?.string,
        );
        const text = try tmp.dir.readFileAlloc(io, session_id ++ ".jsonl", arena, .limited(1 << 20));
        const file = try Journal.read(arena, text);
        try testing.expectEqualStrings("job \u{FFFD} ended \u{FFFD}", file.path[0].event.text);
    }
}

fn eventTag(message: Message) ?[]const u8 {
    return switch (message) {
        .event => |event| event.text,
        else => null,
    };
}

test "an event starts a run on an idle agent and goes into the history as an event, not as a prompt" {
    var seeds: helpers.Sim.Seeds = .selected;
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = sim.io(0);
        var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        var harness: Harness = undefined;
        try harness.init(io, &.{.{ .text = &.{"seen"} }});
        defer harness.deinit();

        harness.core.raise("", "bash", "job 1 ended");
        try harness.log.waitForRunEnds(1);
        try testing.expectEqualSlices(
            Tag,
            &.{ .event, .agent_update, .reply_start, .text_delta, .agent_update },
            try harness.log.tags(arena),
        );
        try testing.expectEqualStrings("bash", harness.log.events.items[0].event.source);
        try testing.expectEqualStrings("job 1 ended", harness.log.events.items[0].event.text);
        const sent = harness.request(0).messages;
        try testing.expectEqual(1, sent.len);
        try testing.expectEqualStrings("bash", sent[0].event.source);
        try testing.expectEqualStrings("job 1 ended", sent[0].event.text);
    }
}

const Raiser = struct {
    core: *Core = undefined,
    /// Raises an event when a run ends, once.
    at_end: bool = false,

    fn execute(tool: *const tools.Tool, _: tools.Context, arena: std.mem.Allocator, _: []const u8) tools.Result {
        const self: *Raiser = @ptrCast(@alignCast(tool.ctx.?));
        self.core.raise("", "test", "it happened");
        return tools.plainResult(arena, "raised", false);
    }

    fn hook(self: *Raiser) Hook {
        return .{ .name = "raiser", .ctx = self, .run_end = end };
    }

    fn end(ctx: ?*anyopaque, _: tools.Context.Metadata, _: *Diagnostics) anyerror!void {
        const self: *Raiser = @ptrCast(@alignCast(ctx.?));
        if (!self.at_end) return;
        self.at_end = false;
        self.core.raise("", "test", "after the end");
    }
};

test "an event during a run reaches the model in the same run, after the result of the call that raised it" {
    var seeds: helpers.Sim.Seeds = .selected;
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = sim.io(0);
        var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        var raiser: Raiser = .{};
        var builder: Registry.Builder = try .init(arena);
        try builder.register(
            .{
                .name = "raise",
                .description = "Raises.",
                .parameters_json = "{\"type\":\"object\"}",
                .ctx = &raiser,
                .execute = Raiser.execute,
            },
        );
        const registry = builder.registry();
        var options = testOptions(&.{});
        options.registry = &registry;
        var harness: Harness = undefined;
        try harness.initOptions(io, &.{
            .{ .calls = &.{toolCall("call-1", "raise", "{}")}, .finish = .tool_calls },
            .{ .text = &.{"done"} },
            .{ .text = &.{"answered"} },
        }, options);
        defer harness.deinit();
        raiser.core = harness.core;

        try harness.run("go");
        const requests = harness.script.requests.items.len;
        try testing.expect(requests == 2 or requests == 3);
        const sent = harness.request(requests - 1).messages;
        try testing.expectEqualStrings("raised", sent[2].tool_result.text);
        try testing.expectEqualStrings("it happened", eventTag(sent[sent.len - 1]).?);
        try testing.expectEqual(1, harness.log.runEnds());
    }
}

test "an event that comes as a run ends starts another request" {
    var seeds: helpers.Sim.Seeds = .selected;
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = sim.io(0);
        var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        var raiser: Raiser = .{ .at_end = true };
        var builder: Registry.Builder = try .init(arena);
        try builder.hook(raiser.hook());
        const registry = builder.registry();
        var options = testOptions(&.{});
        options.registry = &registry;
        var harness: Harness = undefined;
        try harness.initOptions(io, &.{ .{ .text = &.{"first"} }, .{ .text = &.{"woke"} } }, options);
        defer harness.deinit();
        raiser.core = harness.core;

        try harness.submit("go");
        try harness.log.waitFor(.text_delta, 2);
        try harness.log.waitForRunEnds(1);
        const sent = harness.request(1).messages;
        try testing.expectEqualStrings("after the end", eventTag(sent[sent.len - 1]).?);
    }
}

test "RetryPolicy computes exponential backoff, honors Retry-After and enforces caps" {
    var seeds: helpers.Sim.Seeds = .selected;
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = sim.io(0);
        const fixed: Core.RetryPolicy = .{
            .max_retries = 3,
            .base_delay_ms = 1_000,
            .max_delay_ms = 3_000,
            .max_retry_after_ms = 60_000,
            .jitter = false,
        };
        try testing.expectEqual(@as(?u64, null), fixed.delayMs(0, null, io));
        try testing.expectEqual(@as(?u64, 1_000), fixed.delayMs(1, null, io));
        try testing.expectEqual(@as(?u64, 2_000), fixed.delayMs(2, null, io));
        try testing.expectEqual(@as(?u64, 3_000), fixed.delayMs(3, null, io));
        try testing.expectEqual(@as(?u64, null), fixed.delayMs(4, null, io));
        try testing.expectEqual(@as(?u64, 5_000), fixed.delayMs(1, 5_000, io));
        try testing.expectEqual(@as(?u64, null), fixed.delayMs(1, 61_000, io));

        const defaults: Core.RetryPolicy = .{};
        try testing.expectEqual(@as(?u64, 60_000), defaults.delayMs(1, 60_000, io));
        try testing.expectEqual(@as(?u64, null), defaults.delayMs(1, 60_001, io));

        const jittered: Core.RetryPolicy = .{
            .max_retries = 3,
            .base_delay_ms = 1_000,
            .max_delay_ms = 30_000,
            .jitter = true,
        };
        for (0..32) |_| {
            const d = jittered.delayMs(2, null, io).?;
            try testing.expect(d >= 1_500 and d <= 2_500);
        }
    }
}

test "retryable mid-stream failure discards partial output, retries and succeeds without error notice" {
    var seeds: helpers.Sim.Seeds = .selected;
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = sim.io(0);
        var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        var harness: Harness = undefined;
        try harness.init(io, &.{
            .{
                .thinking = &.{"half thought"},
                .text = &.{"half"},
                .usage = .{ .input = 10, .output = 2 },
                .fail = error.Http,
                .retryable = true,
                .detail = "HttpChunkTruncated",
            },
            .{
                .text = &.{"complete"},
                .usage = .{ .input = 10, .output = 4 },
            },
            .{ .text = &.{"ok"} },
        });
        defer harness.deinit();

        try harness.run("go");
        try testing.expectEqualSlices(
            Tag,
            &.{
                .response,
                .agent_update,
                .prompt_start,
                .reply_start,
                .thinking_delta,
                .text_delta,
                .usage,
                .stream_discard,
                .reply_start,
                .text_delta,
                .usage,
                .agent_update,
            },
            try harness.log.tags(arena),
        );
        try testing.expectEqual(@as(usize, 0), harness.log.count(.notice));
        try testing.expectEqual(@as(usize, 2), harness.script.count());
        const discard = harness.log.events.items[7].stream_discard;
        try testing.expectEqual(@as(usize, "half".len), discard.text);
        try testing.expectEqual(@as(usize, "half thought".len), discard.thinking);

        try harness.run("next");
        try testing.expectEqualStrings("complete", harness.request(2).messages[1].assistant.text);
    }
}

test "retryable failure stops immediately when Retry-After exceeds cap or retries are exhausted" {
    var seeds: helpers.Sim.Seeds = .selected;
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = sim.io(0);
        var harness_cap: Harness = undefined;
        try harness_cap.init(io, &.{
            .{
                .fail = error.Provider,
                .retryable = true,
                .retry_after_ms = 120_000,
                .detail = "HTTP 429 (retry after 120s): slow down",
            },
            .{ .text = &.{"unreachable"} },
        });
        defer harness_cap.deinit();
        try harness_cap.run("go");
        try testing.expectEqual(@as(usize, 1), harness_cap.script.count());
        try testing.expectEqual(@as(usize, 1), harness_cap.log.count(.notice));

        var harness_within_cap: Harness = undefined;
        try harness_within_cap.init(io, &.{
            .{
                .fail = error.Provider,
                .retryable = true,
                .retry_after_ms = 45_000,
                .detail = "HTTP 429: Please retry in 45s.",
            },
            .{ .text = &.{"recovered"} },
        });
        defer harness_within_cap.deinit();
        harness_within_cap.log.skip = null;
        try harness_within_cap.submit("go");
        const scheduled = (try expectRetry(&harness_within_cap.log, 1)).?;
        try testing.expect(scheduled.next_attempt_ms != null);
        try testing.expectEqual(@as(usize, 0), harness_within_cap.log.count(.notice));
        try harness_within_cap.interrupt();
        try harness_within_cap.log.waitForRunEnds(1);

        var options = testOptions(&.{});
        options.retry = .{ .max_retries = 2, .base_delay_ms = 0, .jitter = false };
        var harness_max: Harness = undefined;
        try harness_max.initOptions(io, &.{
            .{ .fail = error.Provider, .retryable = true, .detail = "HTTP 524: timeout 1" },
            .{ .fail = error.Provider, .retryable = true, .detail = "HTTP 524: timeout 2" },
            .{ .fail = error.Provider, .retryable = true, .detail = "HTTP 524: timeout 3" },
        }, options);
        defer harness_max.deinit();
        try harness_max.run("go");
        try testing.expectEqual(@as(usize, 3), harness_max.script.count());
        try testing.expectEqual(@as(usize, 1), harness_max.log.count(.notice));
        var found_last = false;
        for (harness_max.log.events.items) |ev| {
            if (ev == .notice and ev.notice.kind == .err and std.mem.eql(u8, ev.notice.text(), "HTTP 524: timeout 3")) {
                found_last = true;
            }
        }
        try testing.expect(found_last);
    }
}

test "interrupt during retry wait cancels immediately" {
    var seeds: helpers.Sim.Seeds = .selected;
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = sim.io(0);
        var options = testOptions(&.{});
        options.retry = .{ .max_retries = 2, .base_delay_ms = 10_000, .jitter = false };
        var harness: Harness = undefined;
        try harness.initOptions(io, &.{
            .{ .fail = error.Http, .retryable = true, .detail = "HttpChunkTruncated" },
            .{ .text = &.{"unreachable"} },
        }, options);
        defer harness.deinit();
        harness.log.skip = null;

        try harness.submit("go");
        const retry = (try expectRetry(&harness.log, 1)).?;
        try testing.expectEqual(@as(u8, 2), retry.max_attempts);
        try testing.expect(retry.next_attempt_ms != null);
        try testing.expect(!retry.compaction);
        try testing.expectEqualStrings("HttpChunkTruncated", retry.reason);
        try expectActivity(&harness.log, "Working");
        try testing.expectEqual(@as(usize, 1), harness.script.count());
        try harness.interrupt();
        try harness.log.waitForRunEnds(1);
        _ = try expectRetry(&harness.log, null);
        try expectActivity(&harness.log, null);
        try testing.expectEqual(@as(usize, 1), harness.script.count());
        var saw_interrupted = false;
        for (harness.log.events.items) |ev| {
            if (ev == .notice and ev.notice.kind == .warning and std.mem.eql(u8, ev.notice.text(), "interrupted")) {
                saw_interrupted = true;
            }
        }
        try testing.expect(saw_interrupted);
    }
}

test "interrupt while retried request is connecting cancels immediately" {
    var seeds: helpers.Sim.Seeds = .selected;
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = sim.io(0);
        var options = testOptions(&.{});
        options.retry = .{ .max_retries = 2, .base_delay_ms = 0, .jitter = false };
        var harness: Harness = undefined;
        try harness.initOptions(io, &.{
            .{ .fail = error.Http, .retryable = true, .detail = "SocketUnconnected" },
            .{ .wait_for_abort = true },
        }, options);
        defer harness.deinit();
        harness.log.skip = null;

        try harness.submit("go");
        try harness.script.waitForCount(2);
        const retry = (try expectRetry(&harness.log, 1)).?;
        try testing.expectEqual(@as(?i64, null), retry.next_attempt_ms);
        const started = std.Io.Clock.awake.now(io);
        try harness.interrupt();
        try harness.log.waitForRunEnds(1);
        const elapsed_ms = @divTrunc(started.untilNow(io, .awake).nanoseconds, std.time.ns_per_ms);
        try testing.expect(elapsed_ms < 1000);
        _ = try expectRetry(&harness.log, null);
        var saw_interrupted = false;
        for (harness.log.events.items) |ev| {
            if (ev == .notice and ev.notice.kind == .warning and std.mem.eql(u8, ev.notice.text(), "interrupted")) {
                saw_interrupted = true;
            }
        }
        try testing.expect(saw_interrupted);
    }
}

test "retry status clears when reply arrives without replacing tool activity" {
    var seeds: helpers.Sim.Seeds = .selected;
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = sim.io(0);
        var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena_state.deinit();
        var stating: Stating = .{ .io = io };
        stating.go.set(io);
        var builder: Registry.Builder = try .init(arena_state.allocator());
        try builder.register(.{
            .name = "status",
            .description = "",
            .parameters_json = "{\"type\":\"object\"}",
            .ctx = &stating,
            .execute = Stating.execute,
        });
        const registry = builder.registry();
        var options = testOptions(&.{});
        options.registry = &registry;
        options.retry = .{ .max_retries = 2, .base_delay_ms = 0, .jitter = false };

        var allow_reply: std.Io.Event = .unset;
        var harness: Harness = undefined;
        try harness.initOptions(io, &.{
            .{ .calls = &.{toolCall("call-1", "status", "{}")}, .finish = .tool_calls },
            .{ .fail = error.Http, .retryable = true, .detail = "SocketUnconnected" },
            .{ .gate = &allow_reply, .text = &.{"recovered"}, .hold = true },
        }, options);
        defer {
            allow_reply.set(io);
            harness.script.release();
            harness.deinit();
        }
        harness.log.skip = null;

        try harness.submit("go");
        try harness.script.waitForCount(3);
        const retry = (try expectRetry(&harness.log, 1)).?;
        try testing.expectEqual(@as(u8, 2), retry.max_attempts);
        try testing.expectEqual(@as(?i64, null), retry.next_attempt_ms);
        try testing.expectEqualStrings("SocketUnconnected", retry.reason);
        try expectActivity(&harness.log, "Reading tests");

        for (harness.log.events.items) |ev| {
            if (ev != .agent_update) continue;
            const activity = ev.agent_update.state.activity orelse continue;
            try testing.expect(!std.mem.startsWith(u8, activity.text, "Retrying"));
        }

        allow_reply.set(io);
        _ = try expectRetry(&harness.log, null);
        try expectActivity(&harness.log, "Reading tests");

        harness.script.release();
        try expectActivity(&harness.log, null);
        try testing.expectEqual(@as(usize, 0), harness.log.count(.notice));
    }
}

test "compaction retries transient provider failures" {
    var seeds: helpers.Sim.Seeds = .selected;
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = sim.io(0);
        var options = testOptions(&.{});
        var small = test_model;
        small.context_window = 1000;
        options.models = (&small)[0..1];
        options.compaction = .{ .auto = false, .reserve = 100, .keep_recent = 1 };
        var harness: Harness = undefined;
        try harness.initOptions(io, &.{
            .{ .text = &.{"a long enough first reply to exceed keep_recent tokens easily"} },
            .{ .text = &.{"second reply"} },
            .{ .fail = error.Provider, .retryable = true, .detail = "HTTP 503: busy" },
            .{ .text = &.{"summary text"} },
        }, options);
        defer harness.deinit();
        harness.log.skip = null;

        try harness.run("first prompt with enough content to exceed keep_recent");
        try harness.run("second prompt");
        try testing.expectEqual(.ok, try harness.roundTrip(.{ .run_action = .{
            .agent = try testing.allocator.dupe(u8, harness.core.id),
            .name = try testing.allocator.dupe(u8, actions.compact.name),
            .args = .{ .text = try testing.allocator.dupe(u8, "") },
        } }));
        try harness.log.waitForRunEnds(3);
        try testing.expectEqual(@as(usize, 4), harness.script.count());
        try testing.expectEqual(@as(usize, 0), harness.log.count(.notice));
        var saw_retry = false;
        var last_retry: ?protocol.Retry = null;
        for (harness.log.events.items) |ev| {
            if (ev != .agent_update) continue;
            last_retry = ev.agent_update.state.retry;
            if (ev.agent_update.state.retry) |retry| {
                if (retry.compaction and retry.attempt == 1 and retry.max_attempts == 3 and
                    std.mem.eql(u8, retry.reason, "HTTP 503: busy"))
                {
                    saw_retry = true;
                }
            }
        }
        try testing.expect(saw_retry);
        try testing.expectEqual(@as(?protocol.Retry, null), last_retry);
        try testing.expectEqual(@as(usize, 1), harness.log.count(.compaction));
    }
}

test "after an interrupt, an event waits for the next prompt and comes before it" {
    var seeds: helpers.Sim.Seeds = .selected;
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = sim.io(0);
        var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        var harness: Harness = undefined;
        try harness.init(io, &.{ .{ .text = &.{"slow"}, .wait_for_abort = true }, .{ .text = &.{"next"} } });
        defer harness.deinit();

        try harness.submit("go");
        try harness.log.waitFor(.text_delta, 1);
        try harness.interrupt();
        try harness.log.waitForRunEnds(1);
        harness.core.raise("", "bash", "job 1 ended");
        try harness.log.waitFor(.event, 1);
        // ziglint-ignore: Z026
        _ = try harness.roundTrip(.{ .status = .{} });
        harness.log.collect();
        try testing.expectEqual(1, countRunning(&harness.log));

        try harness.run("next");
        const sent = harness.request(1).messages;
        try testing.expectEqualStrings("job 1 ended", eventTag(sent[sent.len - 2]).?);
        try testing.expectEqualStrings("next", sent[sent.len - 1].user.text);
        _ = arena;
    }
}

fn putLater(queue: *Doorbell.Queue(u32), io: std.Io, items: []const u32) void {
    for (items) |item| queue.put(io, item) catch return;
}

test "Doorbell.Queue preserves select order, wakes waiters, enforces capacity, and drains after close" {
    var seeds: helpers.Sim.Seeds = .selected;
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = sim.io(0);
        {
            var doorbell: Doorbell = .{};
            var req_buf: [2]u32 = undefined;
            var ev_buf: [2]u8 = undefined;
            var requests: Doorbell.Queue(u32) = .init(&doorbell, &req_buf);
            var events: Doorbell.Queue(u8) = .init(&doorbell, &ev_buf);
            const queues = .{ .requests = &requests, .events = &events };
            try events.put(io, 'a');
            try requests.put(io, 1);
            try requests.put(io, 2);
            try testing.expectEqual(
                Doorbell.Selected(@TypeOf(queues)){ .requests = 1 },
                try doorbell.select(io, queues),
            );
            try testing.expectEqual(
                Doorbell.Selected(@TypeOf(queues)){ .requests = 2 },
                try doorbell.select(io, queues),
            );
            try testing.expectEqual(
                Doorbell.Selected(@TypeOf(queues)){ .events = 'a' },
                try doorbell.select(io, queues),
            );
        }
        {
            var doorbell: Doorbell = .{};
            var buf: [1]u32 = undefined;
            var requests: Doorbell.Queue(u32) = .init(&doorbell, &buf);
            const queues = .{ .requests = &requests };
            const items = [_]u32{ 1, 2, 3, 4 };
            var producer = try io.concurrent(putLater, .{ &requests, io, &items });
            defer producer.cancel(io);
            for (items) |item| {
                try testing.expectEqual(
                    Doorbell.Selected(@TypeOf(queues)){ .requests = item },
                    try doorbell.select(io, queues),
                );
            }
            try requests.tryPut(io, 10);
            try testing.expectError(error.Full, requests.tryPut(io, 11));
            var blocked = try io.concurrent(putLater, .{ &requests, io, &.{12} });
            defer blocked.cancel(io);
            try testing.expectEqual(10, requests.take(io));
            try testing.expectEqual(
                Doorbell.Selected(@TypeOf(queues)){ .requests = 12 },
                try doorbell.select(io, queues),
            );
            try requests.put(io, 20);
            requests.close(io);
            try testing.expectError(error.Closed, requests.put(io, 21));
            try testing.expectError(error.Closed, requests.tryPut(io, 21));
            try testing.expectEqual(20, requests.take(io));
            try testing.expectEqual(null, requests.take(io));
        }
    }
}

test "attach accept lists filter tool bodies per connection on live messages and replays" {
    var seeds: helpers.Sim.Seeds = .selected;
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = sim.io(0);
        var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        var tmp = try helpers.TempDir.init(io);
        defer tmp.cleanup();
        try tmp.dir.writeFile(io, .{ .sub_path = "a.txt", .data = "hello\nworld\n" });
        try tmp.dir.writeFile(io, .{ .sub_path = "pic.png", .data = "\x89PNG\r\n\x1a\n" });
        const root_path = try tmp.dir.realPathFileAlloc(io, ".", arena);
        const txt_path = try std.Io.Dir.path.join(arena, &.{ root_path, "a.txt" });
        const png_path = try std.Io.Dir.path.join(arena, &.{ root_path, "pic.png" });

        const Shot = struct {
            fn run(_: *const tools.Tool, _: tools.Context, a: std.mem.Allocator, _: []const u8) tools.Result {
                const imgs = a.dupe(tools.Image, &.{.{ .media_type = "image/png", .data = "AAAA" }}) catch return .{
                    .text = "",
                };
                const body = tools.withImages(a, &.{}, imgs, "") catch &.{};
                return .{ .text = "", .images = imgs, .body = body };
            }
        };

        const journal = try testing.allocator.create(Journal);
        try journal.create(io, tmp.dir, session_id, root_path);
        var builder: Registry.Builder = try .init(arena);
        try builder.register(.{
            .name = "shot",
            .description = "image without model text",
            .parameters_json = "{}",
            .execute = Shot.run,
        });
        const registry = builder.registry();

        const read_txt_args = try std.json.Stringify.valueAlloc(arena, .{ .path = txt_path }, .{});
        const read_png_args = try std.json.Stringify.valueAlloc(arena, .{ .path = png_path }, .{});
        var options = testOptions(&.{});
        options.cwd = root_path;
        options.journal = journal;
        options.registry = &registry;

        var script: Scripted = .init(io, &.{
            .{
                .calls = &.{
                    toolCall("c-txt", "read", read_txt_args),
                    toolCall("c-shot", "shot", "{}"),
                    toolCall("c-png", "read", read_png_args),
                },
                .finish = .tool_calls,
            },
            .{ .text = &.{"done"} },
        });
        defer script.deinit();
        options.providers = &.{.{ .name = "fake", .provider = script.asProvider() }};

        const core = try Core.init(testing.allocator, io, options);
        defer core.deinit();
        try core.start();

        var log_a: EventLog = .{ .io = io, .skip = helpers.isState };
        defer log_a.deinit();
        var log_b: EventLog = .{ .io = io, .skip = helpers.isState };
        defer log_b.deinit();
        var log_c: EventLog = .{ .io = io, .skip = helpers.isState };
        defer log_c.deinit();

        const link_a = try core.connect(log_a.deliveries(), null);
        defer link_a.close();
        const link_b = try core.connect(log_b.deliveries(), null);
        defer link_b.close();
        const link_c = try core.connect(log_c.deliveries(), null);
        defer link_c.close();

        const accept_a = try testing.allocator.alloc([]const u8, 2);
        accept_a[0] = try testing.allocator.dupe(u8, tools.content.mime_diff);
        accept_a[1] = try testing.allocator.dupe(u8, "image/*");
        try testing.expect(link_a.requests().send(.{ .id = 0, .method = .{ .attach = .{ .accept = accept_a } } }));
        try testing.expect(
            link_a.requests().send(.{ .id = 1, .method = .{ .subscribe = .{
                .agent = try testing.allocator.dupe(u8, core.id),
            } } }),
        );
        try testing.expect(link_a.requests().send(.{
            .id = 2,
            .method = .{ .replay = .{ .agent = try testing.allocator.dupe(u8, core.id) } },
        }));
        try log_a.waitFor(.replay_end, 1);

        try testing.expect(link_b.requests().send(.{ .id = 0, .method = .{ .attach = .{} } }));
        try testing.expect(
            link_b.requests().send(.{ .id = 1, .method = .{ .subscribe = .{
                .agent = try testing.allocator.dupe(u8, core.id),
            } } }),
        );
        try testing.expect(link_b.requests().send(.{
            .id = 2,
            .method = .{ .replay = .{ .agent = try testing.allocator.dupe(u8, core.id) } },
        }));
        try log_b.waitFor(.replay_end, 1);

        try testing.expect(
            link_c.requests().send(.{ .id = 0, .method = .{ .subscribe = .{
                .agent = try testing.allocator.dupe(u8, core.id),
            } } }),
        );
        try testing.expect(link_c.requests().send(.{
            .id = 1,
            .method = .{ .replay = .{ .agent = try testing.allocator.dupe(u8, core.id) } },
        }));
        try log_c.waitFor(.replay_end, 1);

        try testing.expect(link_a.requests().send(.{
            .id = 3,
            .method = .{ .send_prompt = .{
                .agent = try testing.allocator.dupe(u8, core.id),
                .text = try testing.allocator.dupe(u8, "go"),
            } },
        }));
        try log_a.waitForRunEnds(1);
        try log_b.waitFor(.tool_result, 3);
        try log_c.waitFor(.tool_result, 3);
        log_a.collect();
        log_b.collect();
        log_c.collect();

        const checkEvents = struct {
            fn find(
                events: []const protocol.Message,
                call_id: []const u8,
            ) ?@FieldType(protocol.Message, "tool_result") {
                for (events) |ev| switch (ev) {
                    .tool_result => |res| if (std.mem.eql(u8, res.call_id, call_id)) return res,
                    else => {},
                };
                return null;
            }
        }.find;

        const a_txt = checkEvents(log_a.events.items, "c-txt").?;
        try testing.expectEqual(@as(?u32, 1), a_txt.body[0].file.?.start);
        try testing.expectStringStartsWith(a_txt.body[0].bundle.plain().?, "hello\n");
        const a_shot = checkEvents(log_a.events.items, "c-shot").?;
        try testing.expectEqual(@as(usize, 1), a_shot.body.len);
        try testing.expectEqual(1, a_shot.body[0].bundle.entries.len);
        try testing.expectEqualStrings("AAAA", a_shot.body[0].bundle.get("image/png").?.text);
        const a_png = checkEvents(log_a.events.items, "c-png").?;
        try testing.expect(a_png.body[0].bundle.plain() != null);
        try testing.expect(a_png.body[0].bundle.get("image/png") != null);

        for ([_][]const protocol.Message{ log_b.events.items, log_c.events.items }) |events| {
            const txt = checkEvents(events, "c-txt").?;
            try testing.expectEqual(@as(?u32, 1), txt.body[0].file.?.start);
            try testing.expectEqualStrings("hello\nworld\n", txt.body[0].bundle.plain().?);
            const shot = checkEvents(events, "c-shot").?;
            try testing.expectEqual(@as(usize, 1), shot.body.len);
            try testing.expectEqualStrings("[image: png]", shot.body[0].bundle.plain().?);
            try testing.expectEqual(null, shot.body[0].bundle.get("image/png"));
            const png = checkEvents(events, "c-png").?;
            try testing.expectEqual(null, png.body[0].bundle.get("image/png"));
            try testing.expect(png.body[0].bundle.plain() != null);
        }

        var replay_a: EventLog = .{ .io = io, .skip = helpers.isState };
        defer replay_a.deinit();
        const link_ra = try core.connect(replay_a.deliveries(), null);
        defer link_ra.close();
        const accept_ra = try testing.allocator.alloc([]const u8, 2);
        accept_ra[0] = try testing.allocator.dupe(u8, tools.content.mime_diff);
        accept_ra[1] = try testing.allocator.dupe(u8, "image/*");
        try testing.expect(link_ra.requests().send(.{ .id = 0, .method = .{ .attach = .{ .accept = accept_ra } } }));
        try testing.expect(
            link_ra.requests().send(.{ .id = 1, .method = .{ .subscribe = .{
                .agent = try testing.allocator.dupe(u8, core.id),
            } } }),
        );
        try testing.expect(link_ra.requests().send(.{
            .id = 2,
            .method = .{ .replay = .{ .agent = try testing.allocator.dupe(u8, core.id) } },
        }));
        try replay_a.waitFor(.replay_end, 1);
        replay_a.collect();
        try testing.expect(checkEvents(replay_a.events.items, "c-txt").?.body[0].file != null);
        try testing.expectEqualStrings(
            "AAAA",
            checkEvents(replay_a.events.items, "c-shot").?.body[0].bundle.get("image/png").?.text,
        );
        try testing.expect(checkEvents(replay_a.events.items, "c-png").?.body[0].bundle.get("image/png") != null);

        var replay_c: EventLog = .{ .io = io, .skip = helpers.isState };
        defer replay_c.deinit();
        const link_rc = try core.connect(replay_c.deliveries(), null);
        defer link_rc.close();
        try testing.expect(
            link_rc.requests().send(.{ .id = 0, .method = .{ .subscribe = .{
                .agent = try testing.allocator.dupe(u8, core.id),
            } } }),
        );
        try testing.expect(link_rc.requests().send(.{
            .id = 1,
            .method = .{ .replay = .{ .agent = try testing.allocator.dupe(u8, core.id) } },
        }));
        try replay_c.waitFor(.replay_end, 1);
        replay_c.collect();
        try testing.expect(checkEvents(replay_c.events.items, "c-txt").?.body[0].file != null);
        const replay_shot = checkEvents(replay_c.events.items, "c-shot").?;
        try testing.expectEqual(@as(usize, 1), replay_shot.body.len);
        try testing.expectEqualStrings("[image: png]", replay_shot.body[0].bundle.plain().?);
        try testing.expectEqual(null, replay_shot.body[0].bundle.get("image/png"));
    }
}

test "replay paginates with before and limit and sets prepend and cursor" {
    var seeds: helpers.Sim.Seeds = .selected;
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = sim.io(0);
        var tmp = try helpers.TempDir.init(io);
        defer tmp.cleanup();
        const journal = try testing.allocator.create(Journal);
        try journal.create(io, tmp.dir, session_id, "/work");
        var options = testOptions(&.{});
        options.journal = journal;

        var harness: Harness = undefined;
        try harness.initOptions(io, &.{
            .{ .text = &.{"r1"} },
            .{ .text = &.{"r2"} },
            .{ .text = &.{"r3"} },
        }, options);
        defer harness.deinit();

        try harness.run("u1");
        try harness.run("u2");
        try harness.run("u3");

        var viewer: EventLog = .{ .io = io, .skip = helpers.isState };
        defer viewer.deinit();
        try harness.sendFrom(viewer.deliveries(), .{ .attach = .{} });
        try harness.sendFrom(viewer.deliveries(), .{ .subscribe = .{
            .agent = try testing.allocator.dupe(u8, harness.core.id),
        } });
        try harness.sendFrom(viewer.deliveries(), .{
            .replay = .{ .agent = try testing.allocator.dupe(u8, harness.core.id), .limit = 2 },
        });
        try viewer.waitFor(.replay_end, 1);

        var first_start: ?protocol.ReplayStart = null;
        var first_end: ?protocol.ReplayEnd = null;
        var page1_users: usize = 0;
        for (viewer.events.items) |ev| switch (ev) {
            .replay_start => |s| first_start = s,
            .replay_end => |e| first_end = e,
            .user_message => |u| {
                try testing.expectEqualStrings("u3", u.text);
                page1_users += 1;
            },
            else => {},
        };
        try testing.expectEqual(@as(usize, 1), page1_users);
        try testing.expect(!first_start.?.prepend);
        const cursor1 = first_end.?.cursor orelse return error.ExpectedCursor;

        const before_page2 = viewer.events.items.len;
        try harness.sendFrom(viewer.deliveries(), .{
            .replay = .{ .agent = try testing.allocator.dupe(u8, harness.core.id), .before = cursor1, .limit = 4 },
        });
        try viewer.waitFor(.replay_end, 2);

        var page2_start: ?protocol.ReplayStart = null;
        var page2_end: ?protocol.ReplayEnd = null;
        var saw_u1 = false;
        var saw_u2 = false;
        for (viewer.events.items[before_page2..]) |ev| switch (ev) {
            .replay_start => |s| page2_start = s,
            .replay_end => |e| page2_end = e,
            .user_message => |u| {
                if (std.mem.eql(u8, u.text, "u1")) saw_u1 = true;
                if (std.mem.eql(u8, u.text, "u2")) saw_u2 = true;
            },
            else => {},
        };
        try testing.expect(page2_start.?.prepend);
        try testing.expectEqual(@as(?u64, null), page2_end.?.cursor);
        try testing.expect(saw_u1 and saw_u2);
    }
}

test "display tool saves artifacts, runs converters, negotiates per UI, and replays" {
    var seeds: helpers.Sim.Seeds = .selected;
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = sim.io(0);
        const Renderer = struct {
            fn convert(
                _: ?*anyopaque,
                arena: std.mem.Allocator,
                _: tools.Context.Metadata,
                input: Converter.Input,
                _: ?*const Latch,
                _: *Diagnostics,
            ) anyerror!?Converter.Output {
                if (std.mem.eql(u8, input.mime, tools.content.mime_html)) {
                    return .{
                        .mime = input.to,
                        .data = try arena.dupe(u8, "\x89PNG\r\n\x1a\nfake"),
                    };
                }
                return null;
            }
        };

        var tmp = try helpers.TempDir.init(io);
        defer tmp.cleanup();
        const journal = try testing.allocator.create(Journal);
        try journal.create(io, tmp.dir, session_id, "/work");

        var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena_state.deinit();
        var builder: Registry.Builder = try .init(arena_state.allocator());
        try builder.converter(.{
            .name = "html-to-png",
            .from = &.{tools.content.mime_html},
            .to = "image/png",
            .execute = Renderer.convert,
        });
        const reg = builder.registry();

        const call: ToolCall = .{
            .id = "c-disp",
            .name = "display",
            .args_json = "{\"title\":\"Chart\",\"mime\":\"text/html\"," ++
                "\"content\":\"<h1>Chart</h1>\",\"caption\":\"Summary\"}",
        };

        var options = testOptions(&.{});
        options.journal = journal;
        options.session_dir = tmp.dir;
        options.registry = &reg;

        var harness: Harness = undefined;
        try harness.initOptions(io, &.{
            .{ .calls = &.{call} },
            .{ .text = &.{"shown"} },
        }, options);
        defer harness.deinit();
        const core = harness.core;

        var web_log: EventLog = .{ .io = io, .skip = helpers.isState };
        defer web_log.deinit();
        const web_link = try core.connect(web_log.deliveries(), null);
        defer web_link.close();
        const web_accept = try testing.allocator.alloc([]const u8, 1);
        web_accept[0] = try testing.allocator.dupe(u8, tools.content.mime_html);
        try testing.expect(web_link.requests().send(.{ .id = 0, .method = .{ .attach = .{ .accept = web_accept } } }));
        try testing.expect(web_link.requests().send(.{
            .id = 1,
            .method = .{ .subscribe = .{ .agent = try testing.allocator.dupe(u8, core.id) } },
        }));

        var tui_log: EventLog = .{ .io = io, .skip = helpers.isState };
        defer tui_log.deinit();
        const tui_link = try core.connect(tui_log.deliveries(), null);
        defer tui_link.close();
        const tui_accept = try testing.allocator.alloc([]const u8, 2);
        tui_accept[0] = try testing.allocator.dupe(u8, "text/*");
        tui_accept[1] = try testing.allocator.dupe(u8, "image/png");
        try testing.expect(tui_link.requests().send(.{ .id = 0, .method = .{ .attach = .{ .accept = tui_accept } } }));
        try testing.expect(tui_link.requests().send(.{
            .id = 1,
            .method = .{ .subscribe = .{ .agent = try testing.allocator.dupe(u8, core.id) } },
        }));
        try web_log.waitFor(.response, 2);
        try tui_log.waitFor(.response, 2);

        try harness.run("plot");
        try web_log.waitFor(.display, 1);
        try tui_log.waitFor(.display, 1);
        web_log.collect();
        tui_log.collect();

        const web_disp = for (web_log.events.items) |ev| {
            if (ev == .display) break ev.display;
        } else return error.TestExpectedEqual;
        try testing.expectEqualStrings("Chart", web_disp.parts[0].title.?);
        try testing.expectEqualStrings("<h1>Chart</h1>", web_disp.parts[0].bundle.get(tools.content.mime_html).?.text);
        try testing.expectEqualStrings("Summary", web_disp.parts[0].bundle.plain().?);
        try testing.expectEqual(null, web_disp.parts[0].bundle.get("image/png"));

        const tui_disp = for (tui_log.events.items) |ev| {
            if (ev == .display) break ev.display;
        } else return error.TestExpectedEqual;
        try testing.expect(tui_disp.parts[0].bundle.get("image/png") != null);
        try testing.expectEqualStrings("Summary", tui_disp.parts[0].bundle.plain().?);
        try testing.expectEqual(null, tui_disp.parts[0].bundle.get(tools.content.mime_html));

        var art_buf: [128]u8 = undefined;
        _ = try tmp.dir.statFile(io, try std.mem.print(&art_buf, "{s}/artifacts/a1.html", .{core.id}), .{});
        _ = try tmp.dir.statFile(io, try std.mem.print(&art_buf, "{s}/artifacts/a1.png", .{core.id}), .{});

        var replay_tui: EventLog = .{ .io = io, .skip = helpers.isState };
        defer replay_tui.deinit();
        const rlink = try core.connect(replay_tui.deliveries(), null);
        defer rlink.close();
        const raccept = try testing.allocator.alloc([]const u8, 2);
        raccept[0] = try testing.allocator.dupe(u8, "text/*");
        raccept[1] = try testing.allocator.dupe(u8, "image/png");
        try testing.expect(rlink.requests().send(.{ .id = 0, .method = .{ .attach = .{ .accept = raccept } } }));
        try testing.expect(rlink.requests().send(.{
            .id = 1,
            .method = .{ .subscribe = .{ .agent = try testing.allocator.dupe(u8, core.id) } },
        }));
        try testing.expect(rlink.requests().send(.{
            .id = 2,
            .method = .{ .replay = .{ .agent = try testing.allocator.dupe(u8, core.id) } },
        }));
        try replay_tui.waitFor(.replay_end, 1);
        replay_tui.collect();
        const replayed = for (replay_tui.events.items) |ev| {
            if (ev == .display) break ev.display;
        } else return error.TestExpectedEqual;
        try testing.expect(replayed.parts[0].bundle.get("image/png") != null);
        try testing.expectEqualStrings("Summary", replayed.parts[0].bundle.plain().?);
    }
}

test "display with surface broadcasts surface_update, snapshots on attach, and restores from journal" {
    const io = testing.io;
    var tmp = try helpers.TempDir.init(io);
    defer tmp.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buf[0..try tmp.dir.realPath(io, &root_buf)];

    try tmp.dir.writeFile(io, .{
        .sub_path = "demo.zig",
        .data = "const a = 1;\nconst b = 2;\nconst c = 3;\n",
    });

    {
        const journal = try testing.allocator.create(Journal);
        try journal.create(io, tmp.dir, session_id, root);

        var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena_state.deinit();
        var builder: Registry.Builder = try .init(arena_state.allocator());
        const reg = builder.registry();

        const call1: ToolCall = .{
            .id = "c-surf-1",
            .name = "display",
            .args_json = "{\"surface\":\"walkthrough\",\"path\":\"demo.zig\"," ++
                "\"start_line\":1,\"end_line\":2," ++
                "\"annotations\":[{\"start_line\":2,\"note\":\"Step 1\"}]}",
        };
        const call2: ToolCall = .{
            .id = "c-surf-2",
            .name = "display",
            .args_json = "{\"surface\":\"walkthrough\",\"title\":\"Notes\"," ++
                "\"mime\":\"text/markdown\",\"content\":\"# Updated\"}",
        };

        var options = testOptions(&.{});
        options.cwd = root;
        options.journal = journal;
        options.session_dir = tmp.dir;
        options.registry = &reg;

        var harness: Harness = undefined;
        try harness.initOptions(io, &.{
            .{ .calls = &.{call1} },
            .{ .calls = &.{call2} },
            .{ .text = &.{"done"} },
        }, options);
        defer harness.deinit();

        var ui_log: EventLog = .{ .io = io, .skip = helpers.isState };
        defer ui_log.deinit();
        const ui_link = try harness.core.connect(ui_log.deliveries(), null);
        defer ui_link.close();
        const ui_accept = try testing.allocator.alloc([]const u8, 2);
        ui_accept[0] = try testing.allocator.dupe(u8, tools.content.mime_diff);
        ui_accept[1] = try testing.allocator.dupe(u8, tools.content.mime_markdown);
        try testing.expect(ui_link.requests().send(.{ .id = 0, .method = .{ .attach = .{ .accept = ui_accept } } }));
        try ui_log.waitFor(.response, 1);

        try harness.run("walk me through");
        try ui_log.waitFor(.surface_update, 2);
        ui_log.collect();

        var updates: usize = 0;
        for (ui_log.events.items) |ev| {
            try testing.expect(ev != .display);
            if (ev == .surface_update) {
                updates += 1;
                try testing.expectEqualStrings("walkthrough", ev.surface_update.id);
                try testing.expectEqual(@as(u64, updates), ev.surface_update.version);
                if (updates == 1) {
                    const file = ev.surface_update.parts[0].file.?;
                    try testing.expectStringEndsWith(file.path, "/demo.zig");
                    try testing.expectEqual(@as(?u32, 1), file.start);
                    try testing.expectEqual(@as(usize, 1), file.highlights.len);
                    try testing.expectEqualStrings("Step 1", file.highlights[0].note.?);
                    try testing.expect(ev.surface_update.parts[0].bundle.plain() != null);
                } else if (updates == 2) {
                    try testing.expectEqualStrings("Notes", ev.surface_update.title);
                    try testing.expectEqualStrings(
                        "# Updated",
                        ev.surface_update.parts[0].bundle.get(tools.content.mime_markdown).?.text,
                    );
                }
            }
        }
        try testing.expectEqual(@as(usize, 2), updates);

        var next: EventLog = .{ .io = io, .skip = helpers.isState };
        defer next.deinit();
        const next_link = try harness.core.connect(next.deliveries(), null);
        defer next_link.close();
        const next_accept = try testing.allocator.alloc([]const u8, 1);
        next_accept[0] = try testing.allocator.dupe(u8, tools.content.mime_markdown);
        try testing.expect(next_link.requests().send(.{
            .id = 0,
            .method = .{ .attach = .{ .accept = next_accept } },
        }));
        try next.waitFor(.response, 1);
        next.collect();
        const attached = next.events.items[0].response.outcome.result.attach;
        try testing.expectEqual(@as(usize, 1), attached.snapshot.surfaces.len);
        const snap = attached.snapshot.surfaces[0];
        try testing.expectEqualStrings("walkthrough", snap.id);
        try testing.expectEqual(@as(u64, 2), snap.version);
        try testing.expectEqualStrings("Notes", snap.title);
        try testing.expectEqualStrings("# Updated", snap.parts[0].bundle.get(tools.content.mime_markdown).?.text);
    }

    var reopened: Journal = undefined;
    const loaded = try reopened.open(testing.allocator, io, tmp.dir, session_id, null);
    defer loaded.deinit(testing.allocator);
    defer reopened.close();
    try testing.expectEqual(@as(usize, 1), loaded.surfaces.len);
    try testing.expectEqualStrings("walkthrough", loaded.surfaces[0].id);
    try testing.expectEqual(@as(u64, 2), loaded.surfaces[0].version);

    var options2 = testOptions(&.{});
    options2.cwd = root;
    options2.session_dir = tmp.dir;
    options2.initial_surfaces = loaded.surfaces;

    var harness2: Harness = undefined;
    try harness2.initOptions(io, &.{}, options2);
    defer harness2.deinit();

    var restored: EventLog = .{ .io = io, .skip = helpers.isState };
    defer restored.deinit();
    const rlink = try harness2.core.connect(restored.deliveries(), null);
    defer rlink.close();
    const raccept = try testing.allocator.alloc([]const u8, 1);
    raccept[0] = try testing.allocator.dupe(u8, tools.content.mime_markdown);
    try testing.expect(rlink.requests().send(.{ .id = 0, .method = .{ .attach = .{ .accept = raccept } } }));
    try restored.waitFor(.response, 1);
    restored.collect();
    const attach2 = restored.events.items[0].response.outcome.result.attach;
    try testing.expectEqual(@as(usize, 1), attach2.snapshot.surfaces.len);
    const surf = attach2.snapshot.surfaces[0];
    try testing.expectEqualStrings("walkthrough", surf.id);
    try testing.expectEqual(@as(u64, 2), surf.version);
    try testing.expectEqualStrings("Notes", surf.title);
    try testing.expectEqualStrings("# Updated", surf.parts[0].bundle.get(tools.content.mime_markdown).?.text);
}

test "concurrent jig.parallel display calls record cleanly without races" {
    var seeds: helpers.Sim.Seeds = .selected;
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = sim.io(0);
        var tmp = try helpers.TempDir.init(io);
        defer tmp.cleanup();
        const journal = try testing.allocator.create(Journal);
        try journal.create(io, tmp.dir, session_id, "/work");

        const script =
            \\local results = jig.parallel(
            \\  function() return jig.tools.display({ title = "P1", mime = "text/plain", content = "one" }) end,
            \\  function() return jig.tools.display({ title = "P2", mime = "text/plain", content = "two" }) end,
            \\  function() return jig.tools.display({ title = "P3", mime = "text/plain", content = "three" }) end,
            \\  function() return jig.tools.display({ title = "P4", mime = "text/plain", content = "four" }) end
            \\)
            \\return tostring(#results)
        ;
        var args_out: std.Io.Writer.Allocating = .init(testing.allocator);
        defer args_out.deinit();
        var js: std.json.Stringify = .{ .writer = &args_out.writer };
        try js.write(.{ .script = script });

        const call: ToolCall = .{
            .id = "c-par",
            .name = "lua",
            .args_json = args_out.written(),
        };

        var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena_state.deinit();
        var builder: Registry.Builder = try .init(arena_state.allocator());
        const reg = builder.registry();

        var options = testOptions(&.{});
        options.session_id = session_id;
        options.journal = journal;
        options.session_dir = tmp.dir;
        options.registry = &reg;

        {
            var harness: Harness = undefined;
            try harness.initOptions(io, &.{
                .{ .calls = &.{call} },
                .{ .text = &.{"done"} },
            }, options);
            defer harness.deinit();
            const core = harness.core;

            var viewer: EventLog = .{ .io = io, .skip = helpers.isState };
            defer viewer.deinit();
            const link = try core.connect(viewer.deliveries(), null);
            defer link.close();
            try testing.expect(link.requests().send(.{ .id = 0, .method = .{ .attach = .{} } }));
            try testing.expect(link.requests().send(.{
                .id = 1,
                .method = .{ .subscribe = .{ .agent = try testing.allocator.dupe(u8, core.id) } },
            }));
            try viewer.waitFor(.response, 2);

            try harness.run("parallel");
            try viewer.waitFor(.display, 4);
            viewer.collect();
            var display_count: usize = 0;
            for (viewer.events.items) |ev| {
                if (ev == .display) display_count += 1;
            }
            try testing.expectEqual(@as(usize, 4), display_count);
        }

        var reopened: Journal = undefined;
        const loaded = try reopened.open(testing.allocator, io, tmp.dir, session_id, null);
        defer loaded.deinit(testing.allocator);
        reopened.close();
        try testing.expect(loaded.history.len >= 3);
    }
}

test "Session.create, Session.sendStart, and Core job callbacks clean up on tripwire errors" {
    var seeds: helpers.Sim.Seeds = .selected;
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = sim.io(0);
        const DummyTool = struct {
            const tool_actions = [_]tools.Action{
                .{ .name = "stop", .label = "Stop" },
                .{ .name = "retry", .label = "Retry" },
            };
            fn exec(_: *const tools.Tool, _: tools.Context, _: std.mem.Allocator, _: []const u8) tools.Result {
                return .{ .text = "ok" };
            }
            const tool: tools.Tool = .{
                .name = "demo",
                .description = "demo",
                .parameters_json = "{}",
                .actions = &tool_actions,
                .execute = exec,
            };
        };

        var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena_state.deinit();
        var builder: Registry.Builder = try .init(arena_state.allocator());
        try builder.register(DummyTool.tool);

        const registry = builder.registry();

        var harness: Harness = undefined;
        var options = testOptions(&.{});
        options.registry = &registry;
        try harness.initOptions(io, &.{}, options);
        defer harness.deinit();

        {
            defer Session.create_tw.reset();
            Session.create_tw.errorAlways(.append_session, error.OutOfMemory);
            try testing.expectError(error.OutOfMemory, Session.create(harness.core, .{
                .caller = "s",
                .call_id = "c1",
                .depth = 1,
                .quiet = false,
                .title = "Helper",
                .agent = .{ .name = "helper", .description = "Helper", .prompt = "Help" },
                .selection = harness.core.root.selection,
                .place = harness.core.root.place,
            }));
            try Session.create_tw.end(.reset);
        }

        {
            var stream: Session.Stream = .{
                .session = &harness.core.root,
                .arena = .init(testing.allocator),
                .model = "fake/fake",
            };
            defer stream.deinit();
            const call: ToolCall = .{ .id = "c1", .name = "demo", .args_json = "{}" };
            defer Session.send_start_tw.reset();
            for ([_]usize{ 0, 1 }) |after| {
                Session.send_start_tw.errorAfter(.action_name, error.OutOfMemory, after);
                try testing.expectError(error.OutOfMemory, harness.core.root.sendStart(&stream, call));
                try Session.send_start_tw.end(.reset);
            }
            Session.send_start_tw.errorAlways(.wire_id, error.OutOfMemory);
            try testing.expectError(error.OutOfMemory, harness.core.root.sendStart(&stream, call));
            try Session.send_start_tw.end(.reset);
        }

        {
            defer Core.job_output_tw.reset();
            for (std.meta.tags(Core.job_output_tw.FailPoint)) |point| {
                Core.job_output_tw.errorAlways(point, error.OutOfMemory);
                Core.jobOutput(harness.core, harness.core.id, 1, "c1", "chunk");
                try Core.job_output_tw.end(.reset);
            }
        }
        {
            defer Core.job_finished_tw.reset();
            Core.job_finished_tw.errorAlways(.dupe_body, error.OutOfMemory);
            Core.jobFinished(harness.core, 1, .completed, &.{}, 0);
            try Core.job_finished_tw.end(.reset);
        }
    }
}

test "core emits tool_progress for foreground, background, and custom render_progress" {
    var seeds: helpers.Sim.Seeds = .selected;
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = sim.io(0);
        var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena_state.deinit();

        const ProgTool = struct {
            gate: std.Io.Event = .unset,

            const Self = @This();

            fn exec(tool: *const tools.Tool, ctx: tools.Context, a: std.mem.Allocator, _: []const u8) tools.Result {
                const self: *Self = @ptrCast(@alignCast(tool.ctx.?));
                ctx.setProgress(tool.name, "building 1/2");
                self.gate.waitUncancelable(ctx.io);
                return tools.plainResult(a, "done", false);
            }

            fn renderProgress(
                _: *const tools.Tool,
                _: tools.RenderContext,
                arena: std.mem.Allocator,
                info: tools.ProgressInfo,
            ) std.mem.Allocator.Error!?tools.content.Content {
                const spans = try arena.alloc(tools.content.Span, 1);
                spans[0] = .{
                    .text = try arena.print("[{s}]", .{info.progress}),
                    .style = .{ .role = .accent },
                };
                return spans;
            }
        };

        var prog_tool: ProgTool = .{};
        var builder: Registry.Builder = try .init(arena_state.allocator());
        try builder.register(.{
            .name = "prog",
            .description = "reports progress with custom render_progress",
            .parameters_json = "{\"type\":\"object\",\"properties\":{}}",
            .background = .allowed,
            .ctx = &prog_tool,
            .execute = ProgTool.exec,
            .render_progress = ProgTool.renderProgress,
        });
        const registry = builder.registry();
        var options = testOptions(&.{});
        options.registry = &registry;

        var harness: Harness = undefined;
        try harness.initOptions(io, &.{
            .{
                .calls = &.{
                    toolCall("call-fg", "prog", "{}"),
                    toolCall("call-bg", "prog", "{\"background\":true}"),
                },
                .finish = .tool_calls,
            },
            .{ .text = &.{"all done"}, .finish = .stop },
        }, options);
        defer {
            prog_tool.gate.set(io);
            harness.deinit();
        }
        harness.log.skip = null;

        try harness.submit("go");

        try harness.log.waitFor(.tool_progress, 1);
        prog_tool.gate.set(io);

        try harness.log.waitFor(.tool_progress, 2);
        var saw_fg = false;
        var saw_bg = false;
        for (harness.log.events.items) |ev| {
            if (ev != .tool_progress) continue;
            if (std.mem.eql(u8, ev.tool_progress.call_id, "call-fg")) {
                try testing.expectEqualStrings("building 1/2", ev.tool_progress.text);
                try testing.expectEqualStrings("[building 1/2]", ev.tool_progress.display.text);
                saw_fg = true;
            } else if (std.mem.eql(u8, ev.tool_progress.call_id, "call-bg")) {
                try testing.expectEqualStrings("building 1/2", ev.tool_progress.text);
                try testing.expectEqualStrings("[building 1/2]", ev.tool_progress.display.text);
                saw_bg = true;
            }
        }
        try testing.expect(saw_fg);
        try testing.expect(saw_bg);
        try harness.log.waitForRunEnds(1);
    }
}

test "tool.stop and tool.background work generically for running tools and respect background = .never" {
    var seeds: helpers.Sim.Seeds = .selected;
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = sim.io(0);
        var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena_state.deinit();

        const SlowBg = struct {
            started: std.Io.Event = .unset,
            release: std.Io.Event = .unset,

            const Self = @This();

            fn exec(tool: *const tools.Tool, ctx: tools.Context, a: std.mem.Allocator, _: []const u8) tools.Result {
                const st: *Self = @ptrCast(@alignCast(tool.ctx.?));
                st.started.set(ctx.io);
                st.release.waitUncancelable(ctx.io);
                return tools.plainResult(a, "bg done", false);
            }
        };
        const SlowNever = struct {
            started: std.Io.Event = .unset,

            const Self = @This();

            fn exec(tool: *const tools.Tool, ctx: tools.Context, a: std.mem.Allocator, _: []const u8) tools.Result {
                const st: *Self = @ptrCast(@alignCast(tool.ctx.?));
                st.started.set(ctx.io);
                _ = ctx.abort.wait(ctx.io, .none);
                return tools.plainResult(a, "never stopped", true);
            }
        };

        var slow_bg: SlowBg = .{};
        var slow_never: SlowNever = .{};
        var builder: Registry.Builder = try .init(arena_state.allocator());
        try builder.register(.{
            .name = "slow_bg",
            .description = "backgroundable slow tool",
            .parameters_json = "{\"type\":\"object\",\"properties\":{}}",
            .background = .allowed,
            .ctx = &slow_bg,
            .execute = SlowBg.exec,
        });
        try builder.register(.{
            .name = "slow_never",
            .description = "non-backgroundable slow tool",
            .parameters_json = "{\"type\":\"object\",\"properties\":{}}",
            .background = .never,
            .ctx = &slow_never,
            .execute = SlowNever.exec,
        });
        const registry = builder.registry();
        var options = testOptions(&.{});
        options.registry = &registry;

        var harness: Harness = undefined;
        try harness.initOptions(io, &.{
            .{ .calls = &.{toolCall("c-bg", "slow_bg", "{}")}, .finish = .tool_calls },
            .{ .calls = &.{toolCall("c-never", "slow_never", "{}")}, .finish = .tool_calls },
            .{ .text = &.{"finished"}, .finish = .stop },
        }, options);
        defer {
            slow_bg.release.set(io);
            harness.deinit();
        }
        harness.log.skip = null;

        try harness.submit("go");
        try harness.log.waitFor(.tool_start, 1);
        slow_bg.started.waitUncancelable(io);

        var saw_bg_start = false;
        for (harness.log.events.items) |ev| {
            if (ev != .tool_start) continue;
            if (std.mem.eql(u8, ev.tool_start.call_id, "c-bg")) {
                try testing.expectEqual(@as(usize, 2), ev.tool_start.actions.len);
                try testing.expectEqualStrings("tool.stop", ev.tool_start.actions[0].name);
                try testing.expectEqualStrings("tool.background", ev.tool_start.actions[1].name);
                saw_bg_start = true;
            }
        }
        try testing.expect(saw_bg_start);

        try testing.expectEqual(.ok, try harness.roundTrip(.{ .run_action = .{
            .agent = try testing.allocator.dupe(u8, harness.core.id),
            .name = try testing.allocator.dupe(u8, "tool.background"),
            .call_id = try testing.allocator.dupe(u8, "c-bg"),
        } }));
        try harness.log.waitFor(.job_start, 1);

        try harness.log.waitFor(.tool_start, 2);
        slow_never.started.waitUncancelable(io);

        var saw_never_start = false;
        for (harness.log.events.items) |ev| {
            if (ev != .tool_start) continue;
            if (std.mem.eql(u8, ev.tool_start.call_id, "c-never")) {
                try testing.expectEqual(@as(usize, 1), ev.tool_start.actions.len);
                try testing.expectEqualStrings("tool.stop", ev.tool_start.actions[0].name);
                saw_never_start = true;
            }
        }
        try testing.expect(saw_never_start);

        try testing.expectEqual(.unknown_action, try harness.roundTrip(.{ .run_action = .{
            .agent = try testing.allocator.dupe(u8, harness.core.id),
            .name = try testing.allocator.dupe(u8, "tool.background"),
            .call_id = try testing.allocator.dupe(u8, "c-never"),
        } }));
        try testing.expectEqual(.ok, try harness.roundTrip(.{ .run_action = .{
            .agent = try testing.allocator.dupe(u8, harness.core.id),
            .name = try testing.allocator.dupe(u8, "tool.stop"),
            .call_id = try testing.allocator.dupe(u8, "c-never"),
        } }));

        try harness.log.waitForRunEnds(1);
        slow_bg.release.set(io);
        try harness.log.waitFor(.job_end, 1);
    }
}

test "unsubscribe with the /0 root form stops root events" {
    var seeds: helpers.Sim.Seeds = .selected;
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = sim.io(0);
        var harness: Harness = undefined;
        try harness.init(io, &.{
            .{ .text = &.{"first"} },
            .{ .text = &.{"second"} },
        });
        defer harness.deinit();

        try harness.run("one");
        try testing.expectEqual(1, harness.log.runEnds());
        const root_zero = try testing.allocator.print("{s}/0", .{harness.core.id});
        try testing.expectEqual(.ok, try harness.roundTrip(.{ .unsubscribe = root_zero }));
        try harness.submit("two");
        try harness.script.waitForCount(2);
        try harness.waitIdle(harness.core.id);
        try testing.expectEqual(1, harness.log.runEnds());
    }
}

test "unseen child notices stay out of root peers and flush to a late child subscriber" {
    var seeds: helpers.Sim.Seeds = .selected;
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = sim.io(0);
        var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();

        var kinds: tools.agent.Agents = .{};
        const registry = try agentRegistry(arena, &kinds);
        var options = testOptions(&.{});
        options.registry = &registry;
        var root_peer: EventLog = .{ .io = io };
        defer root_peer.deinit();
        var child_peer: EventLog = .{ .io = io };
        defer child_peer.deinit();
        var harness: Harness = undefined;
        try harness.initOptions(io, &.{
            .{
                .calls = &.{toolCall("a", "agent__spawn", "{\"title\":\"one\",\"prompt\":\"work\"}")},
                .finish = .tool_calls,
                .prompt = "go",
            },
            .{ .text = &.{"waiting"}, .prompt = "go" },
            .{ .text = &.{"done"}, .hold = true, .prompt = "work" },
            .{ .text = &.{"thanks"}, .prompt = "go" },
        }, options);
        defer harness.deinit();
        kinds.spawner = harness.core.spawner();

        try harness.submit("go");
        try harness.log.waitFor(.agent_start, 1);
        harness.core.postNotice("s/1", .warning, "child heads-up");
        _ = try harness.roundTrip(try runAction("none", ""));

        try harness.subscribeFrom(root_peer.deliveries());
        try root_peer.waitFor(.actions, 1);
        try testing.expectEqual(0, root_peer.count(.notice));

        try harness.sendFrom(child_peer.deliveries(), .{ .subscribe = .{
            .agent = try testing.allocator.dupe(u8, "s/1"),
        } });
        try child_peer.waitFor(.notice, 1);
        try testing.expectEqualStrings("child heads-up", firstNotice(&child_peer).?);

        try harness.log.waitForRunEnds(1);
        harness.script.release();
        try harness.log.waitForRunEnds(2);
    }
}

test "message with duplicate recipient numbers sends once" {
    var seeds: helpers.Sim.Seeds = .selected;
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = sim.io(0);
        var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();

        var kinds: tools.agent.Agents = .{};
        const registry = try agentRegistry(arena, &kinds);
        var options = testOptions(&.{});
        options.registry = &registry;
        var child_seen: std.Io.Event = .unset;
        var harness: Harness = undefined;
        try harness.initOptions(io, &.{
            .{
                .calls = &.{toolCall("a", "agent__spawn", "{\"title\":\"one\",\"prompt\":\"work\"}")},
                .finish = .tool_calls,
                .prompt = "go",
            },
            .{
                .calls = &.{toolCall("m", "agent__message", "{\"to\":[1,1],\"text\":\"ping\"}")},
                .finish = .tool_calls,
                .gate = &child_seen,
                .prompt = "go",
            },
            .{ .text = &.{"waiting"}, .prompt = "go" },
            .{ .text = &.{"first"}, .hold = true, .prompt = "work" },
            .{ .text = &.{"got ping"}, .prompt = "work" },
            .{ .text = &.{"thanks"}, .prompt = "go" },
        }, options);
        defer harness.deinit();
        defer child_seen.set(io);
        kinds.spawner = harness.core.spawner();

        try harness.submit("go");
        try harness.log.waitFor(.agent_start, 1);
        child_seen.set(io);
        try harness.log.waitForRunEnds(1);
        harness.script.release();
        try harness.log.waitForRunEnds(2);

        var pings: usize = 0;
        for (harness.script.requests.items) |req| {
            for (req.messages) |msg| switch (msg) {
                .user => |prompt| if (std.mem.eql(u8, prompt.text, "ping")) {
                    pings += 1;
                },
                else => {},
            };
        }
        try testing.expectEqual(1, pings);
    }
}

test "a run's first agent update reports it running with its activity before its prompt" {
    var seeds: helpers.Sim.Seeds = .selected;
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = sim.io(0);
        var harness: Harness = undefined;
        try harness.init(io, &.{
            .{ .calls = &.{toolCall("call-1", "missing", "{}")}, .finish = .tool_calls },
            .{ .text = &.{"done"} },
        });
        defer harness.deinit();
        harness.log.skip = null;

        try harness.run("go");
        harness.log.collect();

        var start: ?usize = null;
        var prompt: ?usize = null;
        var last: ?protocol.AgentState = null;
        for (harness.log.events.items, 0..) |event, index| switch (event) {
            .agent_update => |snapshot| {
                try testing.expectEqualStrings(harness.core.id, snapshot.agent.id);
                if (start == null and snapshot.state.started_ms != null) start = index;
                last = snapshot.state;
            },
            .prompt_start => prompt = index,
            else => {},
        };

        const first = harness.log.events.items[start.?].agent_update.state;
        try testing.expectEqualStrings("Working", first.activity.?.text);
        try testing.expect(start.? < prompt.?);
        try testing.expectEqual(null, last.?.started_ms);
        try testing.expectEqual(null, last.?.activity);
        const ended = last.?.ended.?;
        try testing.expectEqual(.completed, ended.reason);
        try testing.expectEqual(null, ended.@"error");
        try testing.expect(ended.time >= first.started_ms.?);
    }
}

test "a run end reports interrupted, failed, and paused reasons" {
    var seeds: helpers.Sim.Seeds = .selected;
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = sim.io(0);
        {
            var harness: Harness = undefined;
            try harness.init(io, &.{.{ .text = &.{"working"}, .wait_for_abort = true }});
            defer harness.deinit();
            harness.log.skip = null;

            try harness.submit("go");
            try harness.log.waitFor(.text_delta, 1);
            try testing.expectEqual(.ok, try harness.roundTrip(try harness.interruptRoot()));
            try harness.log.waitForRunEnds(1);

            try testing.expectEqual(protocol.AgentState.Ended.Reason.interrupted, lastEnded(&harness.log).?.reason);
        }

        {
            var harness: Harness = undefined;
            try harness.init(io, &.{.{ .fail = error.Provider }});
            defer harness.deinit();
            harness.log.skip = null;

            try harness.submit("go");
            try harness.log.waitForRunEnds(1);

            try testing.expectEqual(protocol.AgentState.Ended.Reason.failed, lastEnded(&harness.log).?.reason);
        }

        {
            var restart: FailingRestart = .{ .io = io };
            var options = testOptions(&.{});
            options.restart = restart.hook();
            var harness: Harness = undefined;
            try harness.initOptions(io, &.{
                .{ .calls = &.{toolCall("call-1", "missing", "{}")}, .finish = .tool_calls, .hold = true },
                .{ .text = &.{"after"} },
            }, options);
            defer harness.deinit();
            harness.log.skip = null;

            try harness.submit("go");
            try harness.log.waitFor(.tool_call, 1);
            try testing.expectEqual(.ok, try harness.roundTrip(.{ .restart = .{ .mode = .auto } }));
            harness.script.release();
            try harness.log.waitForRunEnds(1);

            try testing.expectEqual(protocol.AgentState.Ended.Reason.paused, lastEnded(&harness.log).?.reason);
        }
    }
}

test "journalInfo returns a path that frees cleanly under the caller allocator" {
    var seeds: helpers.Sim.Seeds = .selected;
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = sim.io(0);
        var tmp = try helpers.TempDir.init(io);
        defer tmp.cleanup();
        try tmp.dir.writeFile(io, .{ .sub_path = "s.jsonl", .data = "{}\n" });

        var options = testOptions(&.{});
        options.session_dir = tmp.dir;
        var harness: Harness = undefined;
        try harness.initOptions(io, &.{}, options);
        defer harness.deinit();

        const info = harness.core.journalInfo(harness.core.id, testing.allocator);
        defer testing.allocator.free(info.path);
        try testing.expect(info.path.len > 0);
        try testing.expect(std.mem.endsWith(u8, info.path, Journal.extension));
        try testing.expectEqual(@as(?u64, 3), info.bytes);
    }
}

const RandomRequests = struct {
    smith: *testing.Smith,
    agent: []const u8,

    fn method(self: RandomRequests) !Request.Method {
        return self.value(Request.Method);
    }

    fn value(self: RandomRequests, comptime T: type) !T {
        if (T == []const u8) return self.string();
        return switch (@typeInfo(T)) {
            .void => {},
            .bool, .int, .float, .@"enum" => self.smith.value(T),
            .optional => |optional| if (self.smith.value(bool)) try self.value(optional.child) else null,
            .pointer => |pointer| {
                const items = try testing.allocator.alloc(pointer.child, self.smith.index(3));
                for (items) |*item| item.* = try self.value(pointer.child);
                return items;
            },
            .@"struct" => |container| {
                var out: T = undefined;
                inline for (container.field_names, container.field_types) |name, Field| {
                    @field(out, name) = try self.value(Field);
                }

                return out;
            },
            .@"union" => |container| {
                const choice = self.smith.index(container.field_names.len);
                inline for (container.field_names, container.field_types, 0..) |name, Field, index| {
                    if (index == choice) return @unionInit(T, name, try self.value(Field));
                }

                unreachable;
            },
            else => @compileError("no random value for " ++ @typeName(T)),
        };
    }

    fn string(self: RandomRequests) ![]const u8 {
        const known = [_][]const u8{ "", "x", "/", "..", "{}", "provider/model", "high" };
        const choice = self.smith.index(known.len + 4);
        if (choice < known.len) return testing.allocator.dupe(u8, known[choice]);
        if (choice == known.len) return testing.allocator.dupe(u8, self.agent);
        if (choice == known.len + 1) return testing.allocator.print("{s}/1", .{self.agent});
        var buffer: [16]u8 = undefined;
        return testing.allocator.dupe(u8, buffer[0..self.smith.slice(&buffer)]);
    }
};

/// Model replies that a fuzz input chooses: text, thinking, calls of the
/// built-in tools with plausible or broken arguments, usage, failures and
/// finish reasons.
const RandomSteps = struct {
    smith: *testing.Smith,
    arena: std.mem.Allocator,

    const max_steps = 6;
    const names = [_][]const u8{ "read", "write", "edit", "bash", "cd", "job_status", "job_wait", "missing" };
    const args = [_][]const u8{
        "{\"path\":\"a.txt\"}",
        "{\"path\":\"a.txt\",\"content\":\"one\\ntwo\\n\"}",
        "{\"path\":\"a.txt\",\"edits\":[{\"old\":\"one\",\"new\":\"1\"}]}",
        "{\"command\":\"ls\"}",
        "{\"path\":\"..\"}",
        "{\"id\":1}",
        "{}",
        "{",
        "null",
    };
    const texts = [_][]const u8{ "", "ok", "a\nb", "# title", "\u{1F600}" };
    const failures = [_]provider.StreamError{ error.Http, error.Provider, error.ContextOverflow, error.Aborted };

    fn steps(self: RandomSteps) ![]const Scripted.Step {
        const list = try self.arena.alloc(Scripted.Step, self.smith.index(max_steps + 1));
        for (list) |*step| step.* = .{
            .thinking = try self.pieces(),
            .text = try self.pieces(),
            .calls = try self.calls(),
            .usage = if (self.smith.value(bool)) .{
                .input = self.smith.value(u16),
                .output = self.smith.value(u16),
            } else null,
            .fail = if (self.smith.boolWeighted(3, 1)) failures[self.smith.index(failures.len)] else null,
            .retryable = self.smith.value(bool),
            .finish = self.smith.value(provider.Finish),
        };
        return list;
    }

    fn pieces(self: RandomSteps) ![]const []const u8 {
        const list = try self.arena.alloc([]const u8, self.smith.index(3));
        for (list) |*piece| piece.* = texts[self.smith.index(texts.len)];
        return list;
    }

    fn calls(self: RandomSteps) ![]const ToolCall {
        const list = try self.arena.alloc(ToolCall, self.smith.index(3));
        for (list, 0..) |*call, index| call.* = toolCall(
            try self.arena.print("call-{d}", .{index}),
            names[self.smith.index(names.len)],
            args[self.smith.index(args.len)],
        );
        return list;
    }
};

fn answerRandomRequests(seed: u64, smith: *testing.Smith) anyerror!void {
    errdefer std.debug.print("failed with -Dsim-seed={d}\n", .{seed});
    var sim: helpers.Sim = undefined;
    try sim.init(.{ .seed = seed });
    defer sim.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var builder: Registry.Builder = try .init(arena);
    for (tools.builtin) |tool| {
        if (!std.mem.eql(u8, tool.name, "lua")) try builder.register(tool.*);
    }
    const registry = builder.registry();
    var options = testOptions(&.{});
    options.registry = &registry;
    const script: RandomSteps = .{ .smith = smith, .arena = arena };
    var harness: Harness = undefined;
    try harness.initOptions(sim.io(0), try script.steps(), options);
    defer harness.deinit();

    const random: RandomRequests = .{ .smith = smith, .agent = harness.core.id };
    const first = harness.next_id;
    var sent: usize = 0;
    var closed = false;
    while (sent < 6 and !smith.eos()) : (sent += 1) {
        const method = if (smith.value(bool))
            try harness.rootPrompt(RandomSteps.texts[smith.index(RandomSteps.texts.len)])
        else
            try random.method();
        harness.send(method) catch |err| switch (err) {
            error.Closed => {
                closed = true;
                break;
            },
            else => return err,
        };
    }

    if (!closed) {
        if (harness.send(.{ .status = .{} })) |_| {
            sent += 1;
        } else |err| switch (err) {
            error.Closed => {},
            else => return err,
        }
    }

    try harness.log.waitFor(.response, sent);
    harness.log.collect();
    var answers: [7]usize = @splat(0);
    for (harness.log.events.items) |event| switch (event) {
        .response => |response| if (response.id >= first) {
            try testing.expect(response.id < first + sent);
            answers[response.id - first] += 1;
        },
        else => {},
    };
    for (answers[0..sent]) |count| try testing.expectEqual(1, count);
    if (!closed) try harness.waitQuiescent(harness.core.id);
}

test "random requests and model replies get one response each and leave no run running" {
    try testing.fuzz(helpers.Sim.Seeds.selected.next_seed, answerRandomRequests, .{ .corpus = &.{
        "\x00\x01",
        "\x05\x00\x00\x00\x01\x02",
        "\xff\xff\xff\xff\xff\xff\xff\xff",
    } });
}
