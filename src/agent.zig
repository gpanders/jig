const std = @import("std");

const provider = @import("provider.zig");
const trace = @import("trace.zig");
const models = @import("models.zig");
const tools = @import("tools.zig");
const Registry = @import("registry.zig").Registry;
const system_prompt = @import("prompt.zig");
const Abort = @import("abort.zig").Abort;
const Sandbox = @import("sandbox.zig").Sandbox;
const Jobs = tools.Jobs;
const protocol = @import("protocol.zig");
const widgets = @import("ui/widgets.zig");
const actions = @import("ui/actions.zig");
const overlays = @import("ui/overlay.zig");
const ui_options = @import("ui/options.zig");
const keys = @import("ui/keys.zig");
const sessions = @import("session.zig");
const compaction = @import("compaction.zig");
const wire = @import("wire.zig");
const subagents = @import("subagents.zig");
const Block = protocol.core.Block;
const Notice = protocol.core.Notice;
const Request = protocol.ui.Request;
const UiSink = protocol.Sink(protocol.core.Message);

const Message = provider.Message;
const ToolCall = provider.ToolCall;

/// How many prompts can wait while the agent is busy.
pub const max_queued = 8;

/// How long a request waits for the tools of servers that still connect.
const tools_wait: std.Io.Duration = .fromSeconds(30);

pub const Agent = struct {
    // Three tasks run the agent, and none of them holds a lock. The owner holds
    // the attached UI and the queued prompts, and only it sends to the UI. The
    // runner runs one prompt at a time, sends through the owner and waits for
    // it to hand over the queued prompts. The forwarder moves requests from the
    // inbox to the owner, so the runner's messages cannot take the room that
    // requests need. Neither the owner nor the UI waits on the agent's other
    // tasks, so the waits cannot form a cycle.
    gpa: std.mem.Allocator,
    io: std.Io,
    environ: std.process.Environ,
    sandbox: ?*const Sandbox,
    jobs: ?*Jobs,
    providers: []const NamedProvider,
    base_prompt: []const u8,
    prompt: ?*const system_prompt.Source,
    registry: *const Registry,
    notices: []const Notice,
    /// The owner changes it, `full_names` and `selection` together while it
    /// holds `status_lock`. Other tasks read the three while they hold it.
    models: []const models.Entry,
    /// `provider/name` of each model, which a UI and the session file get.
    full_names: []const []const u8,
    /// The names of the models that the agent started with, which it frees.
    own_names: []const []const u8,
    /// The level the user asked for. Only the owner uses it after the start.
    wanted_level: models.Level,
    /// The model and the level of the next request. The owner writes it and
    /// the runner reads it.
    selection: std.atomic.Value(u32),
    cwd: []const u8,
    /// The home directory of the user, for a UI. Null when it is unknown.
    home: ?[]const u8,
    session_id: []const u8,
    pid: u32,
    /// The session file, for the owner to read. Never changes.
    session_file: ?*const sessions.Journal,
    /// Where the files of subagents go. Null when the session is not recorded.
    session_dir: ?std.Io.Dir,
    spill: ?tools.Context.Spill,
    restart: ?Restart,
    /// The conversation with the user. Only the runner uses it after the start.
    conversation: Run,
    compaction: compaction.Settings,
    /// What each model used in the session. `usage_lock` guards it and `last`.
    used: models.Used = .{},
    /// The last request that reported usage. Null until one did.
    last: ?Last = null,
    usage_lock: std.Io.Mutex = .init,
    /// Ends the running prompt. The owner clears it only before it gives the
    /// runner a prompt, when nothing waits on it.
    abort: Abort = .{},
    /// Where the runner sends its messages for the UI.
    out: UiSink,
    inbox: std.Io.Queue(Request),
    inbox_buffer: [protocol.inbox_capacity]Request = undefined,
    /// Everything the owner handles. Never closed.
    events: std.Io.Queue(Event),
    events_buffer: [64]Event = undefined,
    /// Gives the runner its next run.
    prompts: std.Io.Queue(Input),
    prompt_buffer: [1]Input = undefined,
    /// Events that came while a run goes on, for the runner to take in
    /// before its next request.
    wakes: std.Io.Queue(provider.Event),
    wakes_buffer: [8]provider.Event = undefined,
    /// The actions that the owner passes to the running call.
    actions: tools.Actions,
    actions_buffer: [4]u8 = undefined,
    /// Makes the content of the widgets.
    widgets: widgets.Source,
    activity_display: widgets.ActivityDisplay = .{},
    /// Guards the models and the fields that name it.
    status_lock: std.Io.Mutex = .init,
    /// The actions of the core that can run now. The owner writes it.
    /// Guarded by `status_lock`.
    available: []actions.Available = &.{},
    /// The activity that the widgets show. Guarded by `status_lock`.
    activity: ?widgets.Activity = null,
    /// The key bindings. Must outlive the agent.
    bindings: *actions.Bindings,
    /// The bindings that the agent made itself, when none were given.
    own_bindings: ?*actions.Bindings = null,
    /// Runs the functions that keys are bound to.
    caller: ?actions.Caller,
    /// What the helper does: make the footer, run the function of a key, or
    /// tell an overlay what the user did. The helper is a task of its own,
    /// because these can wait long.
    work: WorkQueue = .{},
    /// A paint waits in `work`. The helper reads the status after it took
    /// the paint, so one is enough.
    paint_queued: std.atomic.Value(bool) = .init(false),
    /// The paint that a widget that expires asks for. Only the helper
    /// touches it.
    refresh: ?std.Io.Future(void) = null,
    helper_task: ?std.Io.Future(void) = null,
    next_overlay: std.atomic.Value(u32) = .init(1),
    /// The dialogs of `confirm` by id, and their answer once the user gave it.
    confirms: std.AutoHashMapUnmanaged(u32, ?bool) = .empty,
    confirms_lock: std.Io.Mutex = .init,
    runner_task: ?std.Io.Future(void) = null,
    owner_task: ?std.Io.Future(void) = null,
    forwarder_task: ?std.Io.Future(void) = null,

    const Event = union(enum) {
        request: Request,
        message: protocol.core.Message,
        /// The runner finished its prompt.
        done,
        stop,
        /// Something happened that the model should hear. The owner owns it.
        wake: provider.Event,
        /// The runner asks for the prompts that wait, and waits for the answer.
        take: *Take,
        /// `choose` changed the selection.
        chosen,
        /// The key bindings changed.
        rebound,
        /// The activity that shows may change now.
        tick,
        /// A tool set the text of the activity of the run. The owner owns it.
        activity: []const u8,
        /// The runner started or ended a compaction.
        compacting: bool,
        /// A new list of models.
        models: struct { entries: []const models.Entry, full_names: []const []const u8, fallback: []const u8 },
        catalog: CatalogState,
        /// `trigger` asks for an action by name. The owner owns the name.
        trigger: []const u8,
        /// The owner owns the overlay.
        overlay_open: struct { overlay: overlays.Overlay, handler: OverlayHandler },
        overlay_update: overlays.Overlay,
        overlay_close: u32,
        /// The ui_attach hooks ran. The owner owns it.
        attached: Attached,
        /// The runner and the helper are done, so the owner ends.
        end,
    };

    /// The options of a UI after the ui_attach hooks, its actions, and the
    /// notices for it.
    const Attached = struct {
        seq: u32,
        /// Null when memory ran out. Then the rest is empty.
        arena: ?*std.heap.ArenaAllocator,
        name: []const u8 = "",
        options: []const u8 = "",
        actions: []const actions.UiAction = &.{},
        notes: []const Notes.Note = &.{},

        fn deinit(self: Attached, gpa: std.mem.Allocator) void {
            const arena = self.arena orelse return;
            arena.deinit();
            gpa.destroy(arena);
        }
    };

    pub const OverlayHandler = overlays.Handler;

    /// Prompts of the user, in order.
    const Prompts = struct {
        buffer: [max_queued][]const u8 = undefined,
        len: usize = 0,

        fn items(self: *const Prompts) []const []const u8 {
            return self.buffer[0..self.len];
        }
    };

    /// The owner gives the taker the prompts and then sets `done`.
    const Take = struct {
        prompts: Prompts = .{},
        done: std.Io.Event = .unset,
    };

    /// Whether a catalog of models downloads that no copy stands in for.
    pub const CatalogState = union(enum) {
        idle,
        /// In percent, when it is known.
        loading: ?u8,
    };

    const Work = union(enum) {
        paint,
        /// The helper owns `args_json`.
        call: struct { function: i32, args_json: []const u8 },
        /// The helper owns the event.
        deliver: struct { handler: OverlayHandler, event: overlays.Event },
        /// Runs the ui_attach hooks for the attach `seq`. The helper owns
        /// `name`, `options` and `actions`.
        attach: struct {
            seq: u32,
            name: []const u8,
            options: []const u8,
            actions: []const actions.UiAction,
        },

        fn deinit(self: Work, gpa: std.mem.Allocator) void {
            switch (self) {
                .call => |call| gpa.free(call.args_json),
                .deliver => |deliver| deliver.event.deinit(gpa),
                .attach => |attach| {
                    gpa.free(attach.name);
                    gpa.free(attach.options);
                    actions.freeUiActions(gpa, attach.actions);
                },
                .paint => {},
            }
        }
    };

    /// The work of the helper, in order. It grows, so that the owner never
    /// waits for the helper.
    const WorkQueue = struct {
        mutex: std.Io.Mutex = .init,
        ready: std.Io.Condition = .init,
        items: std.Deque(Work) = .empty,
        closed: bool = false,

        /// False when the queue closed or memory ran out. Then `work` is not
        /// taken.
        fn put(self: *WorkQueue, gpa: std.mem.Allocator, io: std.Io, work: Work) bool {
            self.mutex.lockUncancelable(io);
            defer self.mutex.unlock(io);
            if (self.closed) return false;
            self.items.pushBack(gpa, work) catch return false;
            self.ready.signal(io);
            return true;
        }

        /// Waits for the next work. Null once the queue closed and is empty.
        fn take(self: *WorkQueue, io: std.Io) ?Work {
            self.mutex.lockUncancelable(io);
            defer self.mutex.unlock(io);
            while (true) {
                if (self.items.popFront()) |work| return work;
                if (self.closed) return null;
                self.ready.waitUncancelable(io, &self.mutex);
            }
        }

        fn close(self: *WorkQueue, io: std.Io) void {
            self.mutex.lockUncancelable(io);
            defer self.mutex.unlock(io);
            self.closed = true;
            self.ready.signal(io);
        }

        fn deinit(self: *WorkQueue, gpa: std.mem.Allocator) void {
            while (self.items.popFront()) |work| work.deinit(gpa);
            self.items.deinit(gpa);
        }
    };

    pub const Options = struct {
        /// The environment of child processes.
        environ: std.process.Environ,
        /// What the tools may touch. It must outlive the agent. Null sets no limit.
        sandbox: ?*const Sandbox = null,
        /// Where commands go on in the background. It must outlive the agent,
        /// and the agent hears when a job ends. Null when they cannot.
        jobs: ?*Jobs = null,
        /// A model can be selected only when its provider is here. The names
        /// must outlive the agent.
        providers: []const NamedProvider,
        /// The lines of the section `jig` of the system prompt.
        base_prompt: []const u8,
        /// The other parts of the section `jig`, apart from the tools. Null
        /// leaves them out. Must outlive the agent.
        prompt: ?*const system_prompt.Source = null,
        /// The tools and the hooks. Must outlive the agent.
        registry: *const Registry = &Registry.builtin,
        /// The models a UI can select. Must outlive the agent.
        models: []const models.Entry,
        /// The index in `models` of the model to start with. Its provider
        /// must be set. Null when no model can be used: the agent refuses
        /// prompts until a new list of models brings one.
        model: ?usize,
        /// The reasoning level to start with. The agent uses the nearest
        /// level that the model supports.
        level: models.Level = models.default_level,
        cwd: []const u8,
        /// The home directory of the user. Must outlive the agent.
        home: ?[]const u8 = null,
        /// The id of the session, for a UI. Must outlive the agent.
        session_id: []const u8 = "",
        /// The process ID of the core, for a UI. Zero when it is unknown.
        pid: u32 = 0,
        /// Gets a record of each message, of the usage of each request and
        /// of each selection that a request used. Must outlive the agent.
        journal: ?*sessions.Journal = null,
        /// The directory of the session files. The files of subagents go
        /// below it. Must outlive the agent.
        session_dir: ?std.Io.Dir = null,
        /// Where the calls of the session and of its subagents keep long
        /// output. Must outlive the agent.
        spill: ?tools.Context.Spill = null,
        /// An earlier conversation to go on with. `init` takes ownership of
        /// the slice and its messages; the agent's allocator must own them.
        history: []Message = &.{},
        /// What each model used in the earlier conversation. The agent
        /// keeps a copy.
        used: models.Used = .{},
        /// The last request of the earlier conversation. The agent keeps a
        /// copy.
        last_request: ?sessions.Request = null,
        /// Makes `restart` possible.
        restart: ?Restart = null,
        /// What each UI that attaches must be told. Must outlive the agent.
        notices: []const Notice = &.{},
        /// Makes the content of the widgets. What it points to must outlive the agent.
        widgets: widgets.Source = .builtin,
        activity_display: widgets.ActivityDisplay = .{},
        /// The key bindings, which must outlive the agent. Null gives the
        /// bindings of jig.
        bindings: ?*actions.Bindings = null,
        /// Runs the functions that keys are bound to.
        caller: ?actions.Caller = null,
        compaction: compaction.Settings = .{},
    };

    /// How the program of the core takes the place of the core. `run` gets
    /// the model and the level that the user selected, which the new core
    /// must start with. The model is null when none can be used. It runs
    /// after the `restart` request got its result, and returns only when it
    /// failed, with the reason.
    pub const Restart = struct {
        ctx: *anyopaque,
        run: *const fn (ctx: *anyopaque, model: ?[]const u8, level: models.Level) anyerror,
    };

    pub const NamedProvider = struct { name: []const u8, provider: provider.Provider };

    fn providerOf(self: *const Agent, model: *const models.Entry) ?provider.Provider {
        for (self.providers) |candidate| {
            if (std.mem.eql(u8, candidate.name, model.provider)) {
                return candidate.provider;
            }
        }
        return null;
    }

    /// Whether `model` can be selected.
    fn usable(self: *const Agent, model: *const models.Entry) bool {
        return !model.pending and self.providerOf(model) != null;
    }

    const Selection = struct {
        /// An index in `models`, or `none`.
        model: u16,
        /// A level that the model supports.
        level: models.Level,
        /// The level the user asked for.
        wanted: models.Level,

        fn pack(self: Selection) u32 {
            return @as(u32, self.model) << 16 | @as(u32, @backingInt(self.wanted)) << 8 | @backingInt(self.level);
        }

        fn unpack(bits: u32) Selection {
            return .{
                .model = @intCast(bits >> 16),
                .level = toLevel(@truncate(bits)),
                .wanted = toLevel(@truncate(bits >> 8)),
            };
        }

        fn toLevel(bits: u8) models.Level {
            return @fromBackingInt(@intCast(bits));
        }

        /// Stands for no model, which only a start without a usable one has.
        const none = std.math.maxInt(u16);

        fn isNone(self: Selection) bool {
            return self.model == none;
        }
    };

    /// Allocates the agent with `gpa`. `deinit` frees it. The strings in
    /// `options` must outlive the agent.
    pub fn init(gpa: std.mem.Allocator, io: std.Io, options: Options) !*Agent {
        errdefer {
            for (options.history) |message| message.deinit(gpa);
            gpa.free(options.history);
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
        const self = try gpa.create(Agent);
        errdefer gpa.destroy(self);
        const own_bindings: ?*actions.Bindings = if (options.bindings == null) own: {
            const created = try gpa.create(actions.Bindings);
            errdefer gpa.destroy(created);
            created.* = try .init(gpa, io);
            break :own created;
        } else null;
        var used = try models.cloneUsed(gpa, options.used);
        errdefer models.freeUsed(gpa, &used);
        self.* = .{
            .gpa = gpa,
            .io = io,
            .environ = options.environ,
            .sandbox = options.sandbox,
            .jobs = options.jobs,
            .providers = providers,
            .notices = options.notices,
            .base_prompt = options.base_prompt,
            .prompt = options.prompt,
            .registry = options.registry,
            .models = options.models,
            .full_names = full_names,
            .own_names = full_names,
            .wanted_level = options.level,
            .selection = .init(Selection.pack(if (options.model) |index| .{
                .model = @intCast(index),
                .level = models.clamp(&options.models[index], options.level),
                .wanted = options.level,
            } else .{ .model = Selection.none, .level = options.level, .wanted = options.level })),
            .cwd = options.cwd,
            .home = options.home,
            .session_id = options.session_id,
            .pid = options.pid,
            .session_file = options.journal,
            .session_dir = options.session_dir,
            .spill = options.spill,
            .restart = options.restart,
            .conversation = .{
                .agent = self,
                .history = .fromOwnedSlice(options.history),
                .journal = options.journal,
                .base_prompt = options.base_prompt,
                .known = .init(gpa, options.cwd),
            },
            .compaction = options.compaction,
            .used = used,
            .out = .{ .ctx = self, .sendFn = post },
            .inbox = .init(&self.inbox_buffer),
            .events = .init(&self.events_buffer),
            .prompts = .init(&self.prompt_buffer),
            .wakes = .init(&self.wakes_buffer),
            .actions = .init(&self.actions_buffer),
            .widgets = options.widgets,
            .activity_display = options.activity_display,
            .bindings = options.bindings orelse own_bindings.?,
            .own_bindings = own_bindings,
            .caller = options.caller,
        };
        self.bindings.changed = .{ .ctx = self, .notify = rebound };
        if (options.last_request) |last| {
            const total = last.usage.total();
            const index = models.indexOf(options.models, last.model);
            self.conversation.context_tokens = total;
            self.keepLast(last.model, last.usage, total, if (index) |at| options.models[at].context_window else 0);
        }
        return self;
    }

    /// Starts reading the requests that arrive through `sink()` and running
    /// the prompts they submit. No UI is attached yet.
    pub fn start(self: *Agent) !void {
        errdefer self.stop();
        self.conversation.steered = true;
        self.helper_task = try self.io.concurrent(helperMain, .{self});
        self.runner_task = try self.io.concurrent(runnerMain, .{self});
        self.owner_task = try self.io.concurrent(Owner.main, .{self});
        self.forwarder_task = try self.io.concurrent(forwarderMain, .{self});
        if (self.jobs) |jobs| jobs.listen(.{ .ctx = self, .send = jobEnded });
    }

    fn readEarlier(self: *Agent, arena: std.mem.Allocator) anyerror!?sessions.File {
        const journal = self.session_file orelse return null;
        return try sessions.read(arena, try journal.snapshot(arena));
    }

    /// What the runner runs: a prompt of the user, events, or both; or a
    /// compaction.
    const Input = struct {
        /// The runner owns them.
        prompts: Prompts = .{},
        /// Before the prompts. The runner owns them and the slice.
        events: []const provider.Event = &.{},
        /// What the user asks of a compaction, which runs instead of a
        /// prompt. The runner owns it.
        compact: ?[]const u8 = null,
        /// The full name of the pending model that was selected when this run
        /// started, so a replacement before the runner wakes still counts as
        /// that model disappearing. The runner owns it.
        pending: ?[]const u8 = null,
    };

    pub const Current = struct {
        /// `provider/name`, empty when no model can be used. Lives as long
        /// as the agent.
        model: []const u8,
        level: models.Level,
        /// Whether the model reasons, so that `level` applies.
        reasons: bool,
    };

    /// The model and the level of the next request. From any task.
    pub fn current(self: *Agent) Current {
        const now = self.chosen() orelse {
            const selected: Selection = .unpack(self.selection.load(.acquire));
            return .{ .model = "", .level = selected.level, .reasons = false };
        };
        return .{ .model = now.name, .level = now.selection.level, .reasons = models.reasons(now.entry) };
    }

    const Chosen = struct { entry: *const models.Entry, name: []const u8, selection: Selection };

    /// The selection and its model, from any task. Null when no model can
    /// be used, which a run never sees.
    fn chosen(self: *Agent) ?Chosen {
        self.status_lock.lockUncancelable(self.io);
        defer self.status_lock.unlock(self.io);
        const selected: Selection = .unpack(self.selection.load(.acquire));
        if (selected.isNone()) return null;
        return .{ .entry = &self.models[selected.model], .name = self.full_names[selected.model], .selection = selected };
    }

    pub const ChooseError = error{ UnknownModel, AmbiguousModel, ProviderUnavailable, NoModel };

    /// Selects `model`, the level the user wants, or both, as a UI does,
    /// from any task. `current` gives the choice at once, and the UI hears
    /// it. The level is the nearest one that the model supports.
    pub fn choose(self: *Agent, model: ?[]const u8, level: ?models.Level) ChooseError!void {
        {
            self.status_lock.lockUncancelable(self.io);
            defer self.status_lock.unlock(self.io);
            var selected: Selection = .unpack(self.selection.load(.acquire));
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
            self.selection.store(selected.pack(), .release);
        }
        self.events.putOneUncancelable(self.io, .chosen) catch {};
    }

    /// Makes `entries` the models that can be selected, from any task. The
    /// selection keeps its model when `entries` has it, else it becomes
    /// `fallback`, else the first model that can be used. `full_names` are
    /// those of `entries`, as `models.fullNames` makes them. All three must
    /// outlive the agent.
    pub fn replaceModels(self: *Agent, entries: []const models.Entry, full_names: []const []const u8, fallback: []const u8) void {
        self.events.putOneUncancelable(self.io, .{ .models = .{ .entries = entries, .full_names = full_names, .fallback = fallback } }) catch {};
    }

    /// Tells the agent whether a catalog downloads that the user waits for, from any task.
    pub fn catalogProgress(self: *Agent, state: CatalogState) void {
        self.events.putOneUncancelable(self.io, .{ .catalog = state }) catch {};
    }

    /// Tells the agent that something happened, from any task. The model
    /// hears it as an event: at once when the agent is idle, before its next
    /// request when a run goes on, and with the next prompt after the user
    /// interrupted or while no model can be used. Copies `source` and `text`, with U+FFFD in place of
    /// bytes that are not UTF-8.
    pub fn raise(self: *Agent, source: []const u8, text: []const u8) void {
        const event = self.textEvent(source, text) catch return;
        self.events.putOneUncancelable(self.io, .{ .wake = event }) catch event.deinit(self.gpa);
    }

    fn textEvent(self: *Agent, source: []const u8, text: []const u8) !provider.Event {
        const clean_source = try std.fmt.allocPrint(self.gpa, "{f}", .{std.unicode.fmtUtf8(source)});
        errdefer self.gpa.free(clean_source);
        return .{ .source = clean_source, .text = try std.fmt.allocPrint(self.gpa, "{f}", .{std.unicode.fmtUtf8(text)}) };
    }

    fn jobEnded(ctx: *anyopaque, _: u32, text: []const u8) void {
        const self: *Agent = @ptrCast(@alignCast(ctx));
        self.raise("bash", text);
    }

    /// Where a UI sends its requests. Valid after `start`. Never blocks, so a
    /// UI can send from its event loop. Refuses a request when the inbox is
    /// full or the agent stopped.
    pub fn sink(self: *Agent) protocol.Sink(Request) {
        return .{ .ctx = self, .sendFn = sendRequest };
    }

    fn sendRequest(ctx: *anyopaque, request: Request) bool {
        const self: *Agent = @ptrCast(@alignCast(ctx));
        return (self.inbox.putUncancelable(self.io, &.{request}, 0) catch 0) == 1;
    }

    /// Ends the running prompt, stops the tasks and frees the prompts that
    /// wait. An attached UI must not block forever meanwhile.
    pub fn stop(self: *Agent) void {
        // While the owner runs, so that a report on its way can still reach it.
        if (self.forwarder_task != null) {
            if (self.jobs) |jobs| jobs.listen(null);
        }
        self.inbox.close(self.io);
        if (self.forwarder_task) |*task| {
            task.await(self.io);
            self.forwarder_task = null;
        }
        // The owner takes what the runner and the helper send until both are done.
        if (self.owner_task != null) {
            self.events.putOneUncancelable(self.io, .stop) catch unreachable;
        } else self.prompts.close(self.io);
        if (self.runner_task) |*task| {
            task.await(self.io);
            self.runner_task = null;
        }
        self.work.close(self.io);
        if (self.helper_task) |*task| {
            task.await(self.io);
            self.helper_task = null;
        }
        if (self.owner_task) |*task| {
            self.events.putOneUncancelable(self.io, .end) catch unreachable;
            task.await(self.io);
            self.owner_task = null;
        }
    }

    pub fn deinit(self: *Agent) void {
        self.stop();
        var unread: [1]Event = undefined;
        while ((self.events.getUncancelable(self.io, &unread, 0) catch 0) == 1) switch (unread[0]) {
            .message => |message| message.deinit(self.gpa),
            .request => |request| request.deinit(self.gpa),
            .wake => |event| event.deinit(self.gpa),
            .trigger, .activity => |text| self.gpa.free(text),
            .overlay_open => |open| open.overlay.deinit(self.gpa),
            .overlay_update => |overlay| overlay.deinit(self.gpa),
            .attached => |attached| attached.deinit(self.gpa),
            .done, .stop, .end, .chosen, .rebound, .tick, .overlay_close, .catalog, .models, .compacting, .take => {},
        };
        self.work.deinit(self.gpa);
        self.bindings.changed = null;
        if (self.own_bindings) |own| {
            own.deinit();
            self.gpa.destroy(own);
        }
        for (self.available) |action| {
            self.gpa.free(action.name);
            self.gpa.free(action.label);
        }
        self.gpa.free(self.available);
        var buffer: [8]provider.Event = undefined;
        while (true) {
            const got = self.wakes.getUncancelable(self.io, &buffer, 0) catch 0;
            if (got == 0) break;
            for (buffer[0..got]) |event| event.deinit(self.gpa);
        }
        self.conversation.deinit();
        models.freeUsed(self.gpa, &self.used);
        if (self.last) |last| self.gpa.free(last.model);
        self.gpa.free(self.providers);
        freeNames(self.gpa, self.own_names);
        self.confirms.deinit(self.gpa);
        self.gpa.destroy(self);
    }

    const Last = struct {
        /// `provider/name`, which the agent owns.
        model: []const u8,
        request: provider.Usage,
        /// The size of the conversation with the user, and of its model.
        context_tokens: u64,
        context_window: u32,
    };

    /// Keeps the last request. The caller holds `usage_lock`.
    fn keepLast(self: *Agent, model: []const u8, request: provider.Usage, context_tokens: u64, context_window: u32) void {
        const name = self.gpa.dupe(u8, model) catch return;
        if (self.last) |old| self.gpa.free(old.model);
        self.last = .{ .model = name, .request = request, .context_tokens = context_tokens, .context_window = context_window };
    }

    /// Puts what the session used into `status`, priced at the prices that
    /// the models have now. From any task.
    pub fn fillUsage(self: *Agent, arena: std.mem.Allocator, status: *widgets.Status) std.mem.Allocator.Error!void {
        const entries = entries: {
            self.status_lock.lockUncancelable(self.io);
            defer self.status_lock.unlock(self.io);
            break :entries self.models;
        };
        self.usage_lock.lockUncancelable(self.io);
        defer self.usage_lock.unlock(self.io);
        status.usage = models.totalOf(self.used);
        status.cost = .of(entries, self.used);
        const list = try arena.alloc(widgets.ModelUse, self.used.map.count());
        for (list, self.used.map.keys(), self.used.map.values()) |*item, name, usage| {
            const prices = if (models.indexOf(entries, name)) |index| entries[index].cost else null;
            item.* = .{ .name = try arena.dupe(u8, name), .usage = usage, .cost = if (prices) |known| models.cost(known, usage) else null };
        }
        status.models = list;
        const last = self.last orelse return;
        if (last.context_window > 0) status.context = .{ .tokens = last.context_tokens, .window = last.context_window };
    }

    /// A report of the last request and of the session so far, from any
    /// task. Null before the first request, or when memory runs out.
    fn usageReport(self: *Agent) ?protocol.core.UsageReport {
        self.usage_lock.lockUncancelable(self.io);
        defer self.usage_lock.unlock(self.io);
        const last = self.last orelse return null;
        var session = models.cloneUsed(self.gpa, self.used) catch return null;
        const model = self.gpa.dupe(u8, last.model) catch {
            models.freeUsed(self.gpa, &session);
            return null;
        };
        return .{ .model = model, .request = last.request, .session = session, .context_tokens = last.context_tokens, .context_window = last.context_window };
    }

    /// Has the footer made again, soon. Never waits.
    fn repaint(self: *Agent) void {
        if (self.paint_queued.swap(true, .acq_rel)) return;
        if (!self.work.put(self.gpa, self.io, .paint)) self.paint_queued.store(false, .release);
    }

    fn rebound(ctx: *anyopaque) void {
        const self: *Agent = @ptrCast(@alignCast(ctx));
        self.events.putOneUncancelable(self.io, .rebound) catch {};
    }

    /// The actions of the core that can run now, each with the key bound to
    /// it, in `arena`. From any task.
    pub fn actionList(self: *Agent, arena: std.mem.Allocator) std.mem.Allocator.Error![]const widgets.Hint {
        const hints = hints: {
            self.status_lock.lockUncancelable(self.io);
            defer self.status_lock.unlock(self.io);
            const hints = try arena.alloc(widgets.Hint, self.available.len);
            for (self.available, hints) |action, *hint| {
                hint.* = .{ .name = try arena.dupe(u8, action.name), .label = try arena.dupe(u8, action.label) };
            }
            break :hints hints;
        };
        for (hints) |*hint| hint.key = try self.bindings.keyOf(arena, hint.name);
        return hints;
    }

    /// Runs the action `name` of the core soon, from any task. Returns false
    /// when it cannot run now.
    pub fn trigger(self: *Agent, name: []const u8) bool {
        {
            self.status_lock.lockUncancelable(self.io);
            defer self.status_lock.unlock(self.io);
            for (self.available) |action| {
                if (std.mem.eql(u8, action.name, name)) break;
            } else return false;
        }
        const copy = self.gpa.dupe(u8, name) catch return false;
        self.events.putOneUncancelable(self.io, .{ .trigger = copy }) catch {
            self.gpa.free(copy);
            return false;
        };
        return true;
    }

    /// Opens an overlay above the others and returns its id, from any task.
    /// Copies `overlay`, whose id does not count. `handler` hears what the
    /// user does in it, in order; without an attached UI or once the agent
    /// stops, at once that it was cancelled.
    pub fn openOverlay(self: *Agent, overlay: overlays.Overlay, handler: OverlayHandler) std.mem.Allocator.Error!u32 {
        const id = self.next_overlay.fetchAdd(1, .monotonic);
        try self.openOverlayAs(id, overlay, handler);
        return id;
    }

    fn openOverlayAs(self: *Agent, id: u32, overlay: overlays.Overlay, handler: OverlayHandler) std.mem.Allocator.Error!void {
        var copy = try overlay.dupe(self.gpa);
        copy.id = id;
        self.events.putOneUncancelable(self.io, .{ .overlay_open = .{ .overlay = copy, .handler = handler } }) catch {
            copy.deinit(self.gpa);
            return error.OutOfMemory;
        };
    }

    /// Whether the owner handles the events of an overlay itself, at once.
    fn native(handler: OverlayHandler) bool {
        return handler.deliver == confirmEvent or handler.deliver == pickerEvent;
    }

    /// Asks the user `question` in a dialog and waits for the answer, from
    /// any task but those of the agent. False when the user says no, when no
    /// UI shows the dialog, when the run is interrupted, and when `abandoned`
    /// is set before the answer.
    pub fn confirm(self: *Agent, question: []const u8, abandoned: ?*const std.atomic.Value(bool)) bool {
        var arena_state: std.heap.ArenaAllocator = .init(self.gpa);
        defer arena_state.deinit();
        const nodes = overlays.confirmNodes(arena_state.allocator(), &.{.{ .text = question }}) catch return false;
        const id = self.next_overlay.fetchAdd(1, .monotonic);
        {
            self.confirms_lock.lockUncancelable(self.io);
            defer self.confirms_lock.unlock(self.io);
            self.confirms.put(self.gpa, id, null) catch return false;
        }
        // The answer of a dialog that no one waits for any more is dropped.
        defer {
            self.confirms_lock.lockUncancelable(self.io);
            defer self.confirms_lock.unlock(self.io);
            _ = self.confirms.remove(id);
        }
        self.openOverlayAs(id, .{ .id = id, .nodes = nodes }, .{ .ctx = self, .deliver = confirmEvent }) catch return false;
        while (true) {
            const answer = answer: {
                self.confirms_lock.lockUncancelable(self.io);
                defer self.confirms_lock.unlock(self.io);
                break :answer self.confirms.get(id).?;
            };
            // An interrupt or an abandoned question wins over an answer that came with it.
            if (self.abort.isSet() or if (abandoned) |flag| flag.load(.acquire) else false) {
                self.closeOverlay(id);
                return false;
            }
            if (answer) |yes| return yes;
            std.Io.sleep(self.io, .fromMilliseconds(10), .awake) catch {
                self.closeOverlay(id);
                return false;
            };
        }
    }

    /// Runs on the owner, which closes the dialog on a submit.
    fn confirmEvent(ctx: *anyopaque, event: overlays.Event) void {
        const self: *Agent = @ptrCast(@alignCast(ctx));
        const yes = event.kind == .submit and event.index == 0;
        self.confirms_lock.lockUncancelable(self.io);
        defer self.confirms_lock.unlock(self.io);
        if (self.confirms.getPtr(event.id)) |answer| answer.* = yes;
    }

    /// Gives the open overlay `id` the widgets of `overlay`, from any task.
    pub fn updateOverlay(self: *Agent, id: u32, overlay: overlays.Overlay) std.mem.Allocator.Error!void {
        var copy = try overlay.dupe(self.gpa);
        copy.id = id;
        self.events.putOneUncancelable(self.io, .{ .overlay_update = copy }) catch copy.deinit(self.gpa);
    }

    /// Closes the overlay `id`, from any task. Its handler hears nothing more.
    pub fn closeOverlay(self: *Agent, id: u32) void {
        self.events.putOneUncancelable(self.io, .{ .overlay_close = id }) catch {};
    }

    /// The models that can be selected, in order, for the picker.
    fn selectableModels(self: *Agent, arena: std.mem.Allocator) std.mem.Allocator.Error![]const usize {
        var list: std.ArrayList(usize) = .empty;
        for (self.models, 0..) |*entry, index| {
            if (self.usable(entry)) try list.append(arena, index);
        }
        return list.items;
    }

    fn pickerHandler(self: *Agent) OverlayHandler {
        return .{ .ctx = self, .deliver = pickerEvent };
    }

    /// Marks the picker, whose events the owner handles itself.
    fn pickerEvent(_: *anyopaque, _: overlays.Event) void {}

    /// Does the work that can wait long, so that the owner does not.
    fn helperMain(self: *Agent) void {
        var arena_state: std.heap.ArenaAllocator = .init(self.gpa);
        defer arena_state.deinit();
        defer if (self.refresh) |*task| task.cancel(self.io);
        while (self.work.take(self.io)) |work| {
            _ = arena_state.reset(.retain_capacity);
            switch (work) {
                .paint => {
                    self.paint_queued.store(false, .release);
                    self.paint(arena_state.allocator()) catch {};
                },
                .call => |call| {
                    defer self.gpa.free(call.args_json);
                    if (self.caller) |caller| caller.call(caller.ctx, call.function, call.args_json);
                },
                .deliver => |deliver| {
                    defer deliver.event.deinit(self.gpa);
                    deliver.handler.deliver(deliver.handler.ctx, deliver.event);
                },
                .attach => |attach| {
                    defer work.deinit(self.gpa);
                    const attached = self.hookAttach(
                        attach.seq,
                        attach.name,
                        attach.options,
                        attach.actions,
                    );
                    self.events.putOneUncancelable(self.io, .{ .attached = attached }) catch unreachable;
                },
            }
        }
    }

    fn hookAttach(
        self: *Agent,
        seq: u32,
        name: []const u8,
        options: []const u8,
        declared: []const actions.UiAction,
    ) Attached {
        const arena = self.gpa.create(std.heap.ArenaAllocator) catch return .{ .seq = seq, .arena = null };
        arena.* = .init(self.gpa);
        var notes: Notes = .{ .arena = arena.allocator() };
        const changed = self.registry.uiAttach(notes.arena, .{ .name = name, .options_json = options }, notes.notify());
        const unknown = ui_options.unknown(notes.arena, options, changed.options_json) catch &.{};
        for (unknown) |path| notes.add(.err, std.fmt.allocPrint(notes.arena, "the UI {s} has no option {s}", .{ name, path }) catch continue);
        self.noteActions(&notes, name, declared);
        return .{
            .seq = seq,
            .arena = arena,
            .name = notes.arena.dupe(u8, name) catch "",
            .options = notes.arena.dupe(u8, changed.options_json) catch "",
            .actions = actions.dupeUiActions(notes.arena, declared) catch &.{},
            .notes = notes.list.items,
        };
    }

    /// Notes each key of the actions of the UI `ui` that jig cannot read, and
    /// each binding to an action of the UI that it does not have.
    fn noteActions(
        self: *Agent,
        notes: *Notes,
        ui: []const u8,
        declared: []const actions.UiAction,
    ) void {
        for (declared) |action| {
            for (action.keys) |key| {
                _ = keys.parse(key) catch notes.add(.err, std.fmt.allocPrint(
                    notes.arena,
                    "the UI {s} binds {s} to a key that jig cannot read: {s}",
                    .{ ui, action.name, key },
                ) catch continue);
            }
        }
        if (ui.len == 0) return;
        const bound = self.bindings.snapshot(notes.arena) catch return;
        for (bound) |binding| {
            if (binding.of_ui or binding.action != .name) continue;
            const name = binding.action.name;
            if (name.len <= ui.len or name[ui.len] != ':' or !std.mem.startsWith(u8, name, ui)) {
                continue;
            }
            const wanted = name[ui.len + 1 ..];
            for (declared) |action| {
                if (std.mem.eql(u8, action.name, wanted)) break;
            } else notes.add(.err, std.fmt.allocPrint(
                notes.arena,
                "the UI {s} has no action {s}",
                .{ ui, wanted },
            ) catch continue);
        }
    }

    fn paint(self: *Agent, arena: std.mem.Allocator) std.mem.Allocator.Error!void {
        const span = trace.begin("agent.paint");
        defer span.end();
        const now = self.chosen();
        const level: ?models.Level = if (now) |known| if (models.reasons(known.entry)) known.selection.level else null else null;
        var status: widgets.Status = .{ .model = if (now) |known| known.name else "", .level = level, .cwd = self.cwd };
        try self.fillUsage(arena, &status);
        status.actions = try self.actionList(arena);
        status.home = self.home;
        status.now_ms = @intCast(@divTrunc(std.Io.Clock.real.now(self.io).nanoseconds, std.time.ns_per_ms));
        {
            self.status_lock.lockUncancelable(self.io);
            defer self.status_lock.unlock(self.io);
            status.activity = self.activity;
        }
        var expires: ?i64 = null;
        if (self.widgets.footer(arena, status)) |made| {
            try self.postWidget(widgets.footer, made.content);
            expires = made.expires_ms;
        }
        if (self.widgets.editor(arena, status)) |made| {
            try self.postWidget(widgets.editor, &made.content);
            if (made.expires_ms) |at| expires = @min(at, expires orelse at);
        }
        if (self.refresh) |*task| task.cancel(self.io);
        self.refresh = null;
        const at = expires orelse return;
        self.refresh = self.io.concurrent(repaintAfter, .{ self, @max(at - status.now_ms, min_refresh_ms) }) catch null;
    }

    fn repaintAfter(self: *Agent, delay_ms: i64) void {
        self.io.sleep(.fromMilliseconds(delay_ms), .awake) catch return;
        self.repaint();
    }

    fn postWidget(self: *Agent, name: []const u8, rows: []const widgets.Row) std.mem.Allocator.Error!void {
        const widget = try protocol.core.Widget.init(self.gpa, name, rows);
        self.events.putOneUncancelable(self.io, .{ .message = .{ .widget = widget } }) catch widget.deinit(self.gpa);
    }

    fn forwarderMain(self: *Agent) void {
        while (self.inbox.getOneUncancelable(self.io)) |request| {
            self.events.putOneUncancelable(self.io, .{ .request = request }) catch unreachable;
        } else |_| {}
    }

    fn runnerMain(self: *Agent) void {
        while (self.prompts.getOneUncancelable(self.io)) |input| {
            self.runInner(input) catch |err| switch (err) {
                error.OutOfMemory => self.sendNotice(.err, "out of memory"),
            };
            self.registry.runEnd(self.notifier());
            self.events.putOneUncancelable(self.io, .done) catch unreachable;
        } else |_| {}
    }

    fn post(ctx: *anyopaque, message: protocol.core.Message) bool {
        const self: *Agent = @ptrCast(@alignCast(ctx));
        self.events.putOneUncancelable(self.io, .{ .message = message }) catch unreachable;
        return true;
    }

    fn send(self: *Agent, message: protocol.core.Message) void {
        if (!self.out.send(message)) {
            message.deinit(self.gpa);
        }
    }

    fn sendNotice(self: *Agent, kind: Notice.Kind, text: []const u8) void {
        // A provider detail can hold server text that is not UTF-8, or end inside a code point.
        const copy = std.fmt.allocPrint(self.gpa, "{f}", .{std.unicode.fmtUtf8(text)}) catch return;
        self.send(.{ .notice = .{ .kind = kind, .text = copy } });
    }

    /// Shows the output of a running call, on any task. The tool never waits
    /// for the owner: output that finds the queue full is dropped.
    fn outputSender(self: *Agent) tools.Output {
        return .{ .ctx = self, .send = sendOutput };
    }

    fn sendOutput(ctx: *anyopaque, call_id: []const u8, text: []const u8) void {
        const self: *Agent = @ptrCast(@alignCast(ctx));
        const id = self.gpa.dupe(u8, call_id) catch return;
        const copy = if (std.unicode.utf8ValidateSlice(text))
            self.gpa.dupe(u8, text) catch return self.gpa.free(id)
        else
            std.fmt.allocPrint(self.gpa, "{f}", .{std.unicode.fmtUtf8(text)}) catch return self.gpa.free(id);
        const event: Event = .{ .message = .{ .tool_output = .{ .call_id = id, .text = copy } } };
        const put = self.events.putUncancelable(self.io, &.{event}, 0) catch 0;
        if (put == 0) event.message.deinit(self.gpa);
    }

    /// Sets the text of the activity of the run, on any task.
    fn activitySetter(self: *Agent) tools.Activity {
        return .{ .ctx = self, .set = setActivity };
    }

    fn setActivity(ctx: *anyopaque, text: []const u8) void {
        const self: *Agent = @ptrCast(@alignCast(ctx));
        const copy = self.gpa.dupe(u8, text) catch return;
        self.events.putOne(self.io, .{ .activity = copy }) catch self.gpa.free(copy);
    }

    /// Takes a line for the user from a hook, a tool or an extension, on any task.
    pub fn notifier(self: *Agent) tools.Notify {
        return .{ .ctx = self, .send = noteError };
    }

    fn noteError(ctx: *anyopaque, level: tools.Notify.Level, text: []const u8) void {
        const self: *Agent = @ptrCast(@alignCast(ctx));
        self.sendNotice(switch (level) {
            .info => .info,
            .err => .err,
        }, text);
    }

    /// Takes ownership of the prompt and events.
    fn runInner(self: *Agent, input: Input) !void {
        const span = trace.begin("agent.run");
        defer span.end();
        const run = &self.conversation;
        defer self.gpa.free(input.events);
        defer if (input.pending) |name| self.gpa.free(name);
        if (input.compact) |extra| {
            defer self.gpa.free(extra);
            _ = try run.compact(run.chosen(), extra, .manual);
            if (self.abort.isSet()) self.sendNotice(.interrupted, "interrupted");
            return;
        }
        for (input.events, 0..) |event, index| {
            run.hear(event) catch |err| {
                for (input.events[index + 1 ..]) |rest| rest.deinit(self.gpa);
                for (input.prompts.items()) |prompt| self.gpa.free(prompt);
                return err;
            };
        }
        try run.addPrompts(input.prompts.items());
        try run.loop(input.pending);
    }

    /// Adds the usage of one request to the session, and tells the UI with
    /// the context of the conversation. From any task.
    fn reportUsage(self: *Agent, journal: ?*sessions.Journal, name: []const u8, usage: provider.Usage, context_tokens: u64, context_window: u32) void {
        if (journal) |file| self.conversation.keep(file.usage(name, usage));
        {
            self.usage_lock.lockUncancelable(self.io);
            defer self.usage_lock.unlock(self.io);
            models.addUsed(self.gpa, &self.used, name, usage) catch {};
            self.keepLast(name, usage, context_tokens, context_window);
        }
        if (self.usageReport()) |report| self.send(.{ .usage = report });
    }

    /// Starts the subagents that the `agent` tool asks for.
    pub fn spawner(self: *Agent) subagents.Spawner {
        return .{ .ctx = self, .run = spawn };
    }

    fn spawn(ctx: *anyopaque, arena: std.mem.Allocator, call_id: []const u8, hidden: bool, definition: *const subagents.Definition, task: []const u8) tools.Result {
        const self: *Agent = @ptrCast(@alignCast(ctx));
        const model = self.modelOf(definition) orelse {
            const text = std.fmt.allocPrint(arena, "not run: the model {s} of the agent {s} is not available", .{ definition.model.?, definition.name }) catch "not run: the model of the agent is not available";
            return tools.plainResult(arena, text, true);
        };
        var journal: sessions.Journal = undefined;
        const recorded = if (self.session_dir) |dir| recorded: {
            journal.createAgent(self.io, dir, self.session_id, call_id, self.cwd) catch {
                self.sendNotice(.err, "cannot write the session file of a subagent; its run is not recorded");
                break :recorded false;
            };
            break :recorded true;
        } else false;
        defer if (recorded) journal.close();
        var run: Run = .{
            .agent = self,
            .journal = if (recorded) &journal else null,
            .base_prompt = definition.base,
            .model = model,
            .parent = call_id,
            .quiet = hidden,
            .allowed = definition.tools,
            .known = .init(self.gpa, self.cwd),
        };
        defer run.deinit();
        const out_of_memory = "the subagent ran out of memory";
        const prompt = self.gpa.dupe(u8, task) catch return tools.plainResult(arena, out_of_memory, true);
        run.addPrompt(prompt) catch return tools.plainResult(arena, out_of_memory, true);
        run.loop(null) catch return tools.plainResult(arena, out_of_memory, true);
        return subagentResult(arena, &run, self.abort.isSet());
    }

    /// The model and level of a subagent: those of its definition, or else
    /// those of the session.
    fn modelOf(self: *Agent, definition: *const subagents.Definition) ?Chosen {
        var now = self.chosen().?;
        if (definition.model) |name| {
            self.status_lock.lockUncancelable(self.io);
            defer self.status_lock.unlock(self.io);
            const index = models.indexOf(self.models, name) orelse return null;
            if (!self.usable(&self.models[index])) return null;
            now = .{ .entry = &self.models[index], .name = self.full_names[index], .selection = .{ .model = @intCast(index), .level = models.clamp(&self.models[index], now.selection.wanted), .wanted = now.selection.wanted } };
        }
        if (definition.thinking) |level| {
            now.selection.wanted = level;
            now.selection.level = models.clamp(now.entry, level);
        }
        return now;
    }

    const Writer = struct { entry: *const models.Entry, name: []const u8, level: models.Level };

    /// The model that writes a summary, and its level. Null when the model
    /// of `jig.compaction` cannot be used.
    /// What a call or a request knows of its run, with the model `name`.
    fn metadata(self: *const Agent, entry: *const models.Entry, name: []const u8, level: models.Level) tools.Context.Metadata {
        return .{
            .session = if (self.session_id.len > 0) self.session_id else null,
            .model = name,
            .thinking = if (models.reasons(entry)) @tagName(level) else null,
        };
    }

    fn summaryWriter(self: *Agent, now: Chosen) ?Writer {
        const name = self.compaction.model orelse return .{
            .entry = now.entry,
            .name = now.name,
            .level = if (self.compaction.thinking) |level| models.clamp(now.entry, level) else now.selection.level,
        };
        self.status_lock.lockUncancelable(self.io);
        defer self.status_lock.unlock(self.io);
        const index = models.indexOf(self.models, name) orelse return null;
        const entry = &self.models[index];
        if (!self.usable(entry)) return null;
        return .{
            .entry = entry,
            .name = self.full_names[index],
            .level = models.clamp(entry, self.compaction.thinking orelse now.selection.wanted),
        };
    }
};

/// A conversation with a model and the loop that runs it: the conversation
/// with the user, or the task of a subagent. A subagent's run shows its
/// calls under the call that started it, and keeps its problems for its
/// result instead of telling the user.
const Run = struct {
    agent: *Agent,
    history: std.ArrayList(Message) = .empty,
    /// Null when the run is not recorded, or after a write to it failed.
    journal: ?*sessions.Journal = null,
    /// The selection that the journal has last.
    journaled: ?struct { model: []const u8, wanted: models.Level } = null,
    /// The context of the last request, or a guess after a compaction.
    context_tokens: u64 = 0,
    /// The lines of the section `jig` of each request.
    base_prompt: []const u8,
    /// The tools that the request whose calls run now offered.
    offered: []const tools.Definition = &.{},
    /// The model of a subagent. Null follows the selection of the agent.
    model: ?Agent.Chosen = null,
    /// The call that started this run. Null for the conversation with the user.
    parent: ?[]const u8 = null,
    /// The tools the run can use. Null for all of them.
    allowed: ?[]const []const u8 = null,
    /// The last problem of a subagent's run, for its result.
    problem: std.ArrayList(u8) = .empty,
    /// The ids of the calls of the reply that runs now that the UI shows
    /// nothing of.
    hidden: []const []const u8 = &.{},
    /// Whether the UI shows nothing of the run.
    quiet: bool = false,
    /// The files whose contents the model of the run knows. Only the calls of
    /// the run change it, one at a time.
    known: tools.Known,
    /// Whether the prompts that the user submits during the run join it.
    steered: bool = false,

    fn deinit(self: *Run) void {
        const gpa = self.agent.gpa;
        for (self.history.items) |message| message.deinit(gpa);
        self.history.deinit(gpa);
        self.problem.deinit(gpa);
        self.known.deinit();
    }

    fn chosen(self: *Run) Agent.Chosen {
        return self.model orelse self.agent.chosen().?;
    }

    /// Tells the user, or keeps the problem of a subagent for its result.
    fn say(self: *Run, kind: Notice.Kind, text: []const u8) void {
        if (self.parent == null) return self.agent.sendNotice(kind, text);
        if (kind != .err) return;
        self.problem.clearRetainingCapacity();
        self.problem.appendSlice(self.agent.gpa, text) catch {};
    }

    /// Takes the result of a write to the journal. After a write failed, the
    /// file would have a hole, so the run stops writing to it.
    fn keep(self: *Run, written: sessions.Journal.Error!void) void {
        written catch {
            self.journal = null;
            self.agent.sendNotice(.err, "cannot write the session file; the session is not recorded from here on");
        };
    }

    /// Adds an event to the history. Frees it when it cannot.
    fn hear(self: *Run, event: provider.Event) !void {
        self.history.append(self.agent.gpa, .{ .event = event }) catch |err| {
            event.deinit(self.agent.gpa);
            return err;
        };
        if (self.journal) |journal| self.keep(journal.event(event.source, event.text));
    }

    /// Adds a prompt of the user and takes ownership of it.
    fn addPrompt(self: *Run, prompt: []const u8) !void {
        self.history.append(self.agent.gpa, .{ .user = prompt }) catch |err| {
            self.agent.gpa.free(prompt);
            return err;
        };
        if (self.journal) |journal| self.keep(journal.user(prompt));
    }

    /// Adds prompts of the user in order and takes ownership of them.
    fn addPrompts(self: *Run, prompts: []const []const u8) !void {
        for (prompts, 0..) |prompt, index| {
            self.addPrompt(prompt) catch |err| {
                for (prompts[index + 1 ..]) |rest| self.agent.gpa.free(rest);
                return err;
            };
        }
    }

    /// Takes in the prompts that the user submitted during the run.
    fn takePrompts(self: *Run) !void {
        if (!self.steered) return;
        const agent = self.agent;
        var take: Agent.Take = .{};
        agent.events.putOneUncancelable(agent.io, .{ .take = &take }) catch unreachable;
        take.done.waitUncancelable(agent.io);
        try self.addPrompts(take.prompts.items());
    }

    /// Takes in the events that came during the run. Returns how many. Only
    /// the conversation with the user hears them.
    fn takeWakes(self: *Run) !usize {
        if (self.parent != null) return 0;
        const agent = self.agent;
        var count: usize = 0;
        var buffer: [8]provider.Event = undefined;
        while (true) {
            const got = agent.wakes.getUncancelable(agent.io, &buffer, 0) catch 0;
            if (got == 0) return count;
            for (buffer[0..got], 0..) |event, index| {
                self.hear(event) catch |err| {
                    for (buffer[index + 1 .. got]) |rest| rest.deinit(agent.gpa);
                    return err;
                };
            }
            count += got;
        }
    }

    fn offers(self: *const Run, name: []const u8) bool {
        for (self.offered) |definition| {
            if (std.mem.eql(u8, definition.name, name)) return true;
        }
        return false;
    }

    fn mayUse(self: *const Run, name: []const u8) bool {
        return self.parent == null or subagents.mayUse(self.allowed, name);
    }

    /// The definitions of the tools that the run can use now, in `arena`.
    fn definitions(self: *const Run, arena: std.mem.Allocator) ![]const tools.Definition {
        const all = try self.agent.registry.definitionsNow(arena);
        if (self.parent == null) return all;
        var kept: std.ArrayList(tools.Definition) = try .initCapacity(arena, all.len);
        for (all) |definition| {
            if (self.mayUse(definition.name)) kept.appendAssumeCapacity(definition);
        }
        return kept.items;
    }

    /// The system prompt and the tools of a request of `run`, after the
    /// hooks changed them.
    fn request(self: *const Run, arena: std.mem.Allocator, run: tools.Context.Metadata) !struct { system: []const u8, tools: []const tools.Definition } {
        const agent = self.agent;
        const sections = if (agent.prompt) |source|
            try source.sections(arena, self.base_prompt, self.parent == null)
        else
            try arena.dupe(system_prompt.Section, &.{.{ .name = "jig", .lines = try arena.dupe([]const u8, &.{self.base_prompt}) }});
        const shown = agent.registry.beforeRequest(arena, .{ .sections = sections, .tools = try self.definitions(arena), .run = run }, agent.notifier());
        const guides = try arena.alloc(system_prompt.Guide, shown.tools.len);
        for (guides, shown.tools) |*guide, definition| guide.* = .{ .name = definition.name, .prompt = definition.prompt };
        return .{ .system = try system_prompt.render(arena, try system_prompt.withTools(arena, shown.sections, guides)), .tools = shown.tools };
    }

    /// Asks the model until it answers without a call, the user interrupts,
    /// or something fails.
    fn loop(self: *Run, pending_model: ?[]const u8) !void {
        const agent = self.agent;
        const gpa = agent.gpa;
        // A compaction that failed is not tried again by itself in this run.
        var compacted_failed = false;
        var overflowed = false;
        var pending = pending_model;
        while (true) {
            _ = try self.takeWakes();
            // A change of the selection applies from the next request.
            var now = self.chosen();
            const waited = pending orelse if (now.entry.pending) now.name else null;
            pending = null;
            if (waited) |wanted| {
                while (now.entry.pending) {
                    if (agent.abort.isSet()) {
                        self.say(.interrupted, "interrupted");
                        return;
                    }
                    std.Io.sleep(agent.io, .fromMilliseconds(20), .awake) catch return;
                    now = self.chosen();
                }
                if (!std.mem.eql(u8, now.name, wanted)) {
                    var buffer: [256]u8 = undefined;
                    self.say(.err, std.fmt.bufPrint(&buffer, "the prompt did not run: the model {s} is not available", .{wanted}) catch "the prompt did not run: its model is not available");
                    return;
                }
            }
            const selection = now.selection;
            const model = now.entry;
            if (self.journal) |journal| if (self.journaled == null or !std.mem.eql(u8, now.name, self.journaled.?.model) or selection.wanted != self.journaled.?.wanted) {
                self.journaled = .{ .model = now.name, .wanted = selection.wanted };
                self.keep(journal.selection(now.name, selection.wanted));
            };
            if (agent.compaction.auto and !compacted_failed and compaction.overLimit(agent.compaction, model, self.context_tokens)) {
                compacted_failed = !try self.compact(now, "", .auto);
                if (agent.abort.isSet()) {
                    self.say(.interrupted, "interrupted");
                    return;
                }
            }
            // The first prompt waits for the tools of servers that still connect.
            agent.registry.settle(&agent.abort, tools_wait);
            try self.takePrompts();
            var stream: Stream = .{ .run = self, .model = now.name, .arena = .init(gpa) };
            defer stream.deinit();
            var diagnostics: provider.Diagnostics = .{};
            // What a hook puts in the prompt lives until the request ends.
            var prompt_arena = std.heap.ArenaAllocator.init(gpa);
            defer prompt_arena.deinit();
            const hooks = trace.begin("agent.before_request");
            const shown = try self.request(prompt_arena.allocator(), agent.metadata(model, now.name, selection.level));
            hooks.end();
            self.offered = shown.tools;
            defer self.offered = &.{};
            const reply_span = trace.begin("agent.reply");
            const reply = agent.providerOf(model).?.stream(
                .{
                    .system = shown.system,
                    .messages = self.history.items,
                    .tools = shown.tools,
                    .model = model,
                    .level = selection.level,
                },
                stream.sink(),
                &agent.abort,
                &diagnostics,
            );
            reply_span.end();
            // A request that failed or was interrupted was billed too.
            if (stream.usage) |usage| {
                self.recordUsage(model, now.name, usage);
            }
            const finish = reply catch |err| {
                self.dropShown(&stream);
                if (agent.abort.isSet()) {
                    self.say(.interrupted, "interrupted");
                    return;
                }
                if (err == error.OutOfMemory) {
                    return error.OutOfMemory;
                }
                const detail = diagnostics.message();
                self.say(.err, if (detail.len == 0) "provider error" else detail);
                if (err == error.ContextOverflow and !overflowed) {
                    overflowed = true;
                    if (try self.compact(now, "", .overflow)) continue;
                    if (agent.abort.isSet()) self.say(.interrupted, "interrupted");
                }
                return;
            };

            // A partial answer is not part of the history: it may hold incomplete tool calls.
            if (agent.abort.isSet()) {
                self.dropShown(&stream);
                self.say(.interrupted, "interrupted");
                return;
            }
            if (stream.out_of_memory) {
                return error.OutOfMemory;
            }

            const calls = calls: {
                try self.history.ensureUnusedCapacity(gpa, 1);
                const text = try stream.text.toOwnedSlice(gpa);
                errdefer gpa.free(text);
                const thinking = try stream.thinking.toOwnedSlice(gpa);
                errdefer gpa.free(thinking);
                const calls = try stream.calls.toOwnedSlice(gpa);
                const answer: provider.Assistant = .{ .text = text, .thinking = thinking, .tool_calls = calls, .state = stream.state };
                stream.state = null;
                self.history.appendAssumeCapacity(.{ .assistant = answer });
                if (self.journal) |journal| self.keep(journal.assistant(now.name, answer, stream.shown.items));
                break :calls calls;
            };
            self.hidden = try hiddenCalls(stream.arena.allocator(), calls, stream.shown.items);
            defer self.hidden = &.{};

            if (finish == .filtered or finish == .other) {
                for (calls) |call| try self.recordPlain(call.id, "not run: the reply ended early");
                if (finish == .filtered) {
                    self.say(.err, "the provider's content filter stopped the reply");
                } else if (diagnostics.message().len == 0) {
                    self.say(.err, "the reply ended early");
                } else {
                    const prefix = "the reply ended early: ";
                    var buffer: [prefix.len + diagnostics.buffer.len]u8 = undefined;
                    self.say(.err, std.fmt.bufPrint(&buffer, prefix ++ "{s}", .{diagnostics.message()}) catch unreachable);
                }
                return;
            }

            if (calls.len == 0) {
                if (finish == .length) {
                    self.say(.err, "the reply reached the token limit");
                }
                // An event that came during the last reply gets an answer of its own.
                if (try self.takeWakes() > 0) continue;
                return;
            }

            if (finish == .length) {
                for (calls) |call| try self.recordPlain(call.id, "the output was truncated; re-issue the call");
                continue;
            }

            var index: usize = 0;
            while (index < calls.len) {
                // The flag can be set between two calls, so it is checked before each one.
                if (agent.abort.isSet()) {
                    try self.skipRemaining(calls[index..]);
                    self.say(.interrupted, "interrupted");
                    return;
                }
                const count = together(calls[index..]);
                if (count > 1) {
                    try self.callAll(calls[index..][0..count]);
                } else {
                    try self.callOne(calls[index]);
                }
                index += count;
                // A tool reports an interrupt in its own result, and work it finished still happened.
                if (agent.abort.isSet()) {
                    try self.skipRemaining(calls[index..]);
                    self.say(.interrupted, "interrupted");
                    return;
                }
            }
        }
    }

    fn hiddenCalls(arena: std.mem.Allocator, calls: []const ToolCall, shown: []const ?sessions.Assistant.Shown) ![]const []const u8 {
        var hidden: std.ArrayList([]const u8) = .empty;
        for (calls, 0..) |call, index| if (showsNothing(shown, index)) try hidden.append(arena, call.id);
        return hidden.items;
    }

    fn showsNothing(shown: []const ?sessions.Assistant.Shown, index: usize) bool {
        if (index >= shown.len) return false;
        const known = shown[index] orelse return false;
        return known == .nothing;
    }

    fn hides(self: *const Run, call_id: []const u8) bool {
        if (self.quiet) return true;
        for (self.hidden) |id| if (std.mem.eql(u8, id, call_id)) return true;
        return false;
    }

    /// How many calls at the start of `calls` run at the same time: the
    /// subagents that follow each other, or else one call.
    fn together(calls: []const ToolCall) usize {
        var count: usize = 0;
        while (count < calls.len and std.mem.eql(u8, calls[count].name, subagents.tool_name)) count += 1;
        return @max(count, 1);
    }

    fn context(self: *Run, raw_call_id: []const u8, scoped_call_id: []const u8, queue: ?*tools.Actions) tools.Context {
        const agent = self.agent;
        const now = self.chosen();
        const metadata = agent.metadata(now.entry, now.name, now.selection.level);
        const hidden = self.hides(raw_call_id);
        return .{ .io = agent.io, .environ = agent.environ, .abort = &agent.abort, .notify = agent.notifier(), .activity = if (self.parent == null) agent.activitySetter() else null, .sandbox = agent.sandbox, .actions = queue, .jobs = agent.jobs, .call_id = scoped_call_id, .hidden = hidden, .tools = .{ .registry = agent.registry, .ctx = self, .allows = allows }, .known = &self.known, .output = if (hidden) null else agent.outputSender(), .spill = agent.spill, .metadata = metadata };
    }

    fn allows(ctx: ?*const anyopaque, name: []const u8) bool {
        const self: *const Run = @ptrCast(@alignCast(ctx.?));
        return self.mayUse(name);
    }

    fn callOne(self: *Run, call: ToolCall) !void {
        const span = trace.begin("agent.tool");
        defer span.end();
        const agent = self.agent;
        // Only the conversation with the user gets the actions of a running call.
        const queue: ?*tools.Actions = if (self.parent == null) &agent.actions else null;
        if (queue) |found| {
            // An action that came after its call ended is not for this one.
            var stale: [4]u8 = undefined;
            _ = found.getUncancelable(agent.io, &stale, 0) catch 0;
        }
        self.sendStart(call) catch {};
        var arena_state = std.heap.ArenaAllocator.init(agent.gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const scoped_id = if (self.parent) |parent|
            try std.fmt.allocPrint(arena, "{s}/{s}", .{ parent, call.id })
        else
            call.id;
        const result = if (!self.mayUse(call.name))
            tools.plainResult(arena, "not run: this agent cannot use the tool", true)
        else if (!self.offers(call.name))
            tools.plainResult(arena, "not run: the request did not offer the tool", true)
        else
            try self.noteChanges(arena, agent.registry.call(self.context(call.id, scoped_id, queue), arena, call.name, call.args_json));
        try self.recordResult(call.id, result);
    }

    /// Runs the calls at the same time, and records their results in order.
    fn callAll(self: *Run, calls: []const ToolCall) !void {
        const agent = self.agent;
        const gpa = agent.gpa;
        const Slot = struct {
            run: *Run,
            call: ToolCall,
            arena: std.heap.ArenaAllocator,
            result: tools.Result = undefined,

            fn work(slot: *@This()) void {
                const run = slot.run;
                const arena = slot.arena.allocator();
                const scoped_id = if (run.parent) |parent|
                    std.fmt.allocPrint(arena, "{s}/{s}", .{ parent, slot.call.id }) catch slot.call.id
                else
                    slot.call.id;
                var ctx = run.context(slot.call.id, scoped_id, null);
                // Calls that run at the same time must not change what the run's model knows.
                ctx.known = null;
                slot.result = run.agent.registry.call(ctx, arena, slot.call.name, slot.call.args_json);
            }
        };
        const slots = try gpa.alloc(Slot, calls.len);
        defer gpa.free(slots);
        for (slots, calls) |*slot, call| slot.* = .{ .run = self, .call = call, .arena = .init(gpa) };
        defer for (slots) |*slot| slot.arena.deinit();
        var group: std.Io.Group = .init;
        for (slots) |*slot| {
            self.sendStart(slot.call) catch {};
            group.concurrent(agent.io, Slot.work, .{slot}) catch slot.work();
        }
        group.await(agent.io) catch {};
        for (slots) |*slot| try self.recordResult(slot.call.id, try self.noteChanges(slot.arena.allocator(), slot.result));
    }

    /// `result` with a note at the end of its text, for the model, when files
    /// that the model read changed since it read them.
    fn noteChanges(self: *Run, arena: std.mem.Allocator, result: tools.Result) !tools.Result {
        const note = try self.known.check(self.agent.io, arena) orelse return result;
        var noted = result;
        const gap = if (result.text.len == 0) "" else if (std.mem.endsWith(u8, result.text, "\n")) "\n" else "\n\n";
        noted.text = try std.mem.concat(arena, u8, &.{ result.text, gap, note });
        return noted;
    }

    /// The id that a UI knows a call by. The calls of a subagent are under
    /// its own call, so that two runs cannot give one id.
    fn uiId(self: *const Run, call_id: []const u8) ![]u8 {
        const gpa = self.agent.gpa;
        const parent = self.parent orelse return gpa.dupe(u8, call_id);
        return std.fmt.allocPrint(gpa, "{s}/{s}", .{ parent, call_id });
    }

    /// Tells the UI that a call starts to run, and what it can be asked to do.
    fn sendStart(self: *Run, call: ToolCall) !void {
        if (self.hides(call.id)) return;
        const agent = self.agent;
        const gpa = agent.gpa;
        const declared: []const tools.Action = if (self.parent != null)
            &.{}
        else if (agent.registry.find(call.name)) |tool| tool.actions else &.{};
        const offered = try gpa.alloc(tools.Action, declared.len);
        var done: usize = 0;
        errdefer freeActions(gpa, offered[0..done]);
        for (declared, offered) |source, *action| {
            const name = try std.fmt.allocPrint(gpa, "{s}.{s}", .{ call.name, source.name });
            errdefer gpa.free(name);
            action.* = .{ .name = name, .label = try gpa.dupe(u8, source.label) };
            done += 1;
        }
        const id = try self.uiId(call.id);
        const now = std.Io.Clock.real.now(agent.io);
        agent.send(.{ .tool_start = .{ .call_id = id, .started_ms = @intCast(@divTrunc(now.nanoseconds, std.time.ns_per_ms)), .actions = offered } });
    }

    /// Adds the usage of one request to the session and tells the UI.
    fn recordUsage(self: *Run, model: *const models.Entry, name: []const u8, usage: provider.Usage) void {
        self.context_tokens = usage.total();
        self.reportUsage(model, name, usage, self.context_tokens);
    }

    /// Adds the usage of one request to the session. The UI shows the
    /// context of the conversation with the user, so a subagent leaves it as
    /// it is.
    fn reportUsage(self: *Run, model: *const models.Entry, name: []const u8, usage: provider.Usage, context_tokens: u64) void {
        const agent = self.agent;
        if (self.parent == null) return agent.reportUsage(self.journal, name, usage, context_tokens, model.context_window);
        const main = &agent.conversation;
        agent.reportUsage(null, name, usage, main.context_tokens, main.chosen().entry.context_window);
        if (self.journal) |journal| self.keep(journal.usage(name, usage));
    }

    const Reason = enum { manual, auto, overflow };

    /// Puts a summary in the place of the older part of the history.
    /// Returns whether it did. `extra` is what the user asks of the summary.
    fn compact(self: *Run, now: Agent.Chosen, extra: []const u8, reason: Reason) !bool {
        const agent = self.agent;
        const gpa = agent.gpa;
        const limits = compaction.limits(agent.compaction, now.entry);
        const at = compaction.cut(self.history.items, limits.keep_recent) orelse {
            self.say(if (reason == .manual) .info else .err, "nothing to compact: the conversation is not longer than what compaction keeps");
            return false;
        };
        const writer = agent.summaryWriter(now) orelse {
            var buffer: [256]u8 = undefined;
            self.say(.err, std.fmt.bufPrint(&buffer, "cannot compact: the model {s} is not available", .{agent.compaction.model.?}) catch "cannot compact: its model is not available");
            return false;
        };

        var arena_state = std.heap.ArenaAllocator.init(gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const messages = try arena.alloc(Message, at + 1);
        @memcpy(messages[0..at], self.history.items[0..at]);
        messages[at] = .{ .user = try compaction.request(arena, agent.compaction, extra) };
        const shown = try self.request(arena, agent.metadata(writer.entry, writer.name, writer.level));

        const shows = self.parent == null;
        if (shows) agent.events.putOneUncancelable(agent.io, .{ .compacting = true }) catch unreachable;
        defer if (shows) agent.events.putOneUncancelable(agent.io, .{ .compacting = false }) catch unreachable;
        var summary: Summary = .{ .gpa = gpa };
        defer summary.deinit();
        var diagnostics: provider.Diagnostics = .{};
        const reply = agent.providerOf(writer.entry).?.stream(
            .{ .system = shown.system, .messages = messages, .tools = shown.tools, .model = writer.entry, .level = writer.level },
            summary.sink(),
            &agent.abort,
            &diagnostics,
        );

        const before = if (self.context_tokens > 0) self.context_tokens else compaction.estimateAll(self.history.items);
        const text = std.mem.trim(u8, summary.text.items, &std.ascii.whitespace);
        const ok = if (reply) |_| !summary.out_of_memory and text.len > 0 and !agent.abort.isSet() else |_| false;
        const after = if (ok)
            before -| compaction.estimateAll(self.history.items[0..at]) + compaction.estimate(.{ .summary = text }) + compaction.summary_intro.len / 4
        else
            before;
        if (summary.usage) |usage| {
            if (ok) self.context_tokens = after;
            self.reportUsage(writer.entry, writer.name, usage, self.context_tokens);
        }
        if (!ok) {
            if (agent.abort.isSet()) return false;
            if (reply) |_| {} else |err| if (err == error.OutOfMemory) return error.OutOfMemory;
            if (summary.out_of_memory) return error.OutOfMemory;
            const detail = diagnostics.message();
            const why = if (reply) |_|
                (if (summary.calls > 0) "the model called a tool instead of writing a summary" else "the model wrote no summary")
            else |_| if (detail.len == 0) "provider error" else detail;
            var buffer: [64 + diagnostics.buffer.len]u8 = undefined;
            self.say(.err, std.fmt.bufPrint(&buffer, "compaction failed: {s}", .{why}) catch "compaction failed");
            return false;
        }

        try self.history.ensureUnusedCapacity(gpa, 1);
        const owned = try gpa.dupe(u8, text);
        for (self.history.items[0..at]) |message| message.deinit(gpa);
        self.history.replaceRangeAssumeCapacity(0, at, &.{.{ .summary = owned }});
        if (self.journal) |journal| {
            self.keep(journal.compaction(owned, self.history.items.len - 1, before, after, writer.name));
        }
        self.context_tokens = after;
        var buffer: [64]u8 = undefined;
        self.say(.info, compaction.describe(&buffer, before, after));
        return true;
    }

    fn skipRemaining(self: *Run, calls: []const ToolCall) !void {
        const skip = "not run: aborted by user";
        for (calls) |call| try self.recordPlain(call.id, skip);
    }

    /// Records a failed result that the agent wrote itself.
    fn recordPlain(self: *Run, call_id: []const u8, text: []const u8) !void {
        var arena_state = std.heap.ArenaAllocator.init(self.agent.gpa);
        defer arena_state.deinit();
        try self.recordResult(call_id, tools.plainResult(arena_state.allocator(), text, true));
    }

    fn recordResult(self: *Run, call_id: []const u8, result: tools.Result) !void {
        const gpa = self.agent.gpa;
        try self.history.ensureUnusedCapacity(gpa, 1);
        const id = try gpa.dupe(u8, call_id);
        errdefer gpa.free(id);
        // Tool output can hold any bytes, and the request JSON needs UTF-8.
        const text = if (std.unicode.utf8ValidateSlice(result.text))
            try gpa.dupe(u8, result.text)
        else
            try std.fmt.allocPrint(gpa, "{f}", .{std.unicode.fmtUtf8(result.text)});
        errdefer gpa.free(text);
        const images = try provider.dupeImages(gpa, result.images);
        self.history.appendAssumeCapacity(.{
            .tool_result = .{
                .call_id = id,
                .text = text,
                .images = images,
            },
        });
        // A call without a result breaks every later request, so a failure here
        // only hides the result from the UI.
        self.showResult(call_id, text, result) catch {
            if (self.journal) |journal| {
                self.keep(
                    journal.toolResult(
                        call_id,
                        result.is_error,
                        text,
                        images,
                        .{},
                        .{ .text = text },
                    ),
                );
            }
        };
    }

    /// Tells the UI that the calls that a dropped reply showed do not run.
    /// Neither the history nor the journal has them.
    fn dropShown(self: *Run, stream: *const Stream) void {
        if (self.quiet) return;
        const gpa = self.agent.gpa;
        for (stream.calls.items, 0..) |call, index| {
            if (showsNothing(stream.shown.items, index)) continue;
            const id = self.uiId(call.id) catch continue;
            const text = gpa.dupe(u8, "not run") catch {
                gpa.free(id);
                continue;
            };
            self.agent.send(.{ .tool_result = .{ .call_id = id, .is_error = true, .summary = .{ .text = text }, .expanded = .{} } });
        }
    }

    /// Records the result and sends it to the UI. `text` is what the model sees.
    fn showResult(self: *Run, call_id: []const u8, text: []const u8, result: tools.Result) !void {
        const gpa = self.agent.gpa;
        const id = try self.uiId(call_id);
        errdefer gpa.free(id);
        const summary: Block = try .init(gpa, result.summary);
        errdefer summary.deinit(gpa);
        const expanded: Block = try .init(gpa, result.expanded);
        if (self.journal) |journal| self.keep(journal.toolResult(call_id, result.is_error, text, result.images, summary, expanded));
        const message: protocol.core.Message = .{
            .tool_result = .{
                .call_id = id,
                .is_error = result.is_error,
                .summary = summary,
                .expanded = expanded,
            },
        };
        if (self.hides(call_id)) return message.deinit(gpa);
        self.agent.send(message);
    }
};

/// The result of a subagent's call: its last reply, and a line when it did
/// not end by itself.
fn subagentResult(arena: std.mem.Allocator, run: *const Run, interrupted: bool) tools.Result {
    var reply: []const u8 = "";
    var index = run.history.items.len;
    while (index > 0) {
        index -= 1;
        switch (run.history.items[index]) {
            .assistant => |said| if (std.mem.trim(u8, said.text, &std.ascii.whitespace).len > 0) {
                reply = std.mem.trim(u8, said.text, &std.ascii.whitespace);
                break;
            },
            else => {},
        }
    }
    // The run frees its history and its problem when it ends.
    reply = arena.dupe(u8, reply) catch "";
    const ending: []const u8 = if (interrupted)
        "the user interrupted the subagent"
    else if (run.problem.items.len > 0)
        arena.dupe(u8, run.problem.items) catch "the subagent failed"
    else
        "";
    if (ending.len == 0) return tools.plainResult(arena, if (reply.len > 0) reply else "(the subagent gave no reply)", false);
    const text = if (reply.len > 0)
        std.fmt.allocPrint(arena, "{s}\n\n[{s}]", .{ reply, ending }) catch reply
    else
        std.fmt.allocPrint(arena, "[{s}]", .{ending}) catch ending;
    return tools.plainResult(arena, text, reply.len == 0);
}

fn sameActions(a: []const actions.Available, b: []const actions.Available) bool {
    if (a.len != b.len) return false;
    for (a, b) |x, y| {
        if (!std.mem.eql(u8, x.name, y.name) or !std.mem.eql(u8, x.label, y.label)) return false;
    }
    return true;
}

fn copyActions(gpa: std.mem.Allocator, list: []const actions.Available) std.mem.Allocator.Error![]actions.Available {
    const copy = try gpa.alloc(actions.Available, list.len);
    var made: usize = 0;
    errdefer freeActions(gpa, copy[0..made]);
    for (list, copy) |action, *out| {
        const name = try gpa.dupe(u8, action.name);
        errdefer gpa.free(name);
        out.* = .{ .name = name, .label = try gpa.dupe(u8, action.label) };
        made += 1;
    }
    return copy;
}

fn freeNames(gpa: std.mem.Allocator, names: []const []const u8) void {
    for (names) |name| gpa.free(name);
    gpa.free(names);
}

fn freeActions(gpa: std.mem.Allocator, list: []const actions.Available) void {
    for (list) |action| {
        gpa.free(action.name);
        gpa.free(action.label);
    }
    gpa.free(list);
}

/// The least time between two paints that widgets ask for.
const min_refresh_ms = 100;

/// The widgets that the owner keeps for a UI that attaches.
const kept_names = [_][]const u8{ widgets.footer, widgets.editor };

/// The state of the owner task. No other task can reach it.
const Owner = struct {
    agent: *Agent,
    ui: ?UiSink = null,
    /// The prompts that wait for the runner.
    queued: std.ArrayList([]const u8),
    /// The runner has a prompt.
    running: bool = false,
    /// The runner writes a summary.
    compacting: bool = false,
    stopping: bool = false,
    /// The call that runs, as the UI was told, and the names of its actions.
    call: ?RunningCall = null,
    /// The widgets that were made last, for a UI that attaches.
    kept: [kept_names.len]?protocol.core.Widget = @splat(null),
    /// The overlays that are open, oldest first.
    open_overlays: std.ArrayList(OpenOverlay) = .empty,
    /// The user interrupted the last run, so events wait for their next prompt.
    waiting_for_user: bool = false,
    /// The events that wait for the next prompt of the user.
    held: std.ArrayList(provider.Event) = .empty,
    /// The notices that came while no UI was attached, for the next one.
    unseen: std.ArrayList(Notice) = .empty,
    /// Prompts that an interrupt returned while no UI was attached, for the next one.
    returned: ?[]const u8 = null,
    display: widgets.ActivityDisplay = .{},
    /// The text of the activity of the run, as a tool set it. Null for "Working".
    activity_text: ?[]const u8 = null,
    catalog: Agent.CatalogState = .idle,
    /// Sends `tick` when the activity that shows may change.
    timer: ?std.Io.Future(void) = null,
    /// The UI whose ui_attach hooks run.
    pending: ?PendingAttach = null,
    /// Tells an attach from the attaches before it.
    attach_seq: u32 = 0,

    /// An attach waiting for its ui_attach hooks. The UI gets the session
    /// as it was when the request came, then what came after.
    const PendingAttach = struct {
        seq: u32,
        id: protocol.RequestId,
        sink: UiSink,
        session: protocol.core.Session,
        /// The messages for the UI after the response, in order.
        queued: std.ArrayList(protocol.core.Message) = .empty,
    };

    const Reply = struct { id: protocol.RequestId, to: UiSink };

    const OpenOverlay = struct { id: u32, handler: Agent.OverlayHandler };

    const max_unseen = 16;

    const RunningCall = struct {
        id: []const u8,
        /// Named `tool.action`.
        actions: []const actions.Available,

        fn deinit(self: RunningCall, gpa: std.mem.Allocator) void {
            gpa.free(self.id);
            freeActions(gpa, self.actions);
        }
    };

    fn main(agent: *Agent) void {
        var buffer: [max_queued][]const u8 = undefined;
        var self: Owner = .{
            .agent = agent,
            .queued = .initBuffer(&buffer),
            .display = agent.activity_display,
        };
        defer for (self.kept) |kept| if (kept) |widget| widget.deinit(agent.gpa);
        defer self.open_overlays.deinit(agent.gpa);
        self.publish();
        // The first footer, which a UI that attaches gets.
        agent.repaint();
        while (true) {
            switch (agent.events.getOneUncancelable(agent.io) catch unreachable) {
                .request => |request| self.handle(request),
                .message => |message| {
                    self.observe(message);
                    self.send(message);
                },
                .attached => |attached| {
                    defer attached.deinit(agent.gpa);
                    self.finishAttach(
                        attached.seq,
                        attached.name,
                        attached.options,
                        attached.actions,
                        attached.notes,
                    );
                },
                .done => {
                    self.forgetCall();
                    self.finish();
                },
                .stop => self.stop(),
                .end => break,
                .wake => |event| self.wake(event),
                .take => |take| {
                    // After an interrupt, the prompts go back to the user.
                    if (!agent.abort.isSet()) take.prompts = self.takeQueued();
                    take.done.set(agent.io);
                },
                .chosen => {
                    const selected = self.selection();
                    self.agent.wanted_level = selected.wanted;
                    self.announce(selected);
                },
                .rebound => {
                    self.sendBindings();
                    agent.repaint();
                },
                .tick => self.showActivity(),
                .activity => |text| {
                    self.setActivityText(if (self.running) text else null);
                    if (!self.running) agent.gpa.free(text);
                },
                .compacting => |now| {
                    self.compacting = now;
                    self.showActivity();
                },
                .models => |list| self.replaceModels(list.entries, list.full_names, list.fallback),
                .catalog => |state| {
                    self.catalog = state;
                    self.showActivity();
                },
                .trigger => |name| {
                    defer agent.gpa.free(name);
                    _ = self.runAction(name, "");
                },
                .overlay_open => |open| self.openOverlay(open.overlay, open.handler),
                .overlay_update => |overlay| {
                    if (self.overlayIndex(overlay.id) == null) {
                        overlay.deinit(agent.gpa);
                    } else {
                        self.send(.{ .overlay_update = overlay });
                    }
                },
                .overlay_close => |id| if (self.overlayIndex(id)) |index| {
                    _ = self.open_overlays.orderedRemove(index);
                    self.send(.{ .overlay_close = id });
                },
            }
        }
        self.forgetCall();
        if (self.pending != null) self.dropAttach();
        if (self.timer) |*timer| timer.cancel(agent.io);
        for (self.held.items) |event| event.deinit(agent.gpa);
        self.held.deinit(agent.gpa);
        for (self.unseen.items) |notice| agent.gpa.free(notice.text);
        self.unseen.deinit(agent.gpa);
        if (self.returned) |text| agent.gpa.free(text);
        if (self.activity_text) |text| agent.gpa.free(text);
    }

    /// Takes ownership of `text`, and shows it in place of "Working".
    fn setActivityText(self: *Owner, text: ?[]const u8) void {
        if (self.activity_text) |old| self.agent.gpa.free(old);
        self.activity_text = text;
        self.showActivity();
    }

    /// Shows what the core does now, after the delays of `ActivityDisplay`.
    fn showActivity(self: *Owner) void {
        const agent = self.agent;
        const wanted: ?widgets.Activity = switch (self.catalog) {
            .loading => |progress| .{ .text = "Downloading model catalog", .progress = progress },
            .idle => if (self.compacting) .{ .text = "Compacting" } else if (self.running) .{ .text = self.activity_text orelse "Working" } else null,
        };
        const now = std.Io.Clock.awake.now(agent.io).toMilliseconds();
        const before = self.display.shown;
        const next = self.display.update(now, wanted);
        if (self.display.changed(before)) {
            {
                agent.status_lock.lockUncancelable(agent.io);
                defer agent.status_lock.unlock(agent.io);
                agent.activity = self.display.shown;
            }
            self.sendActivity();
            agent.repaint();
        }
        if (self.timer) |*timer| timer.cancel(agent.io);
        self.timer = null;
        const at = next orelse return;
        self.timer = agent.io.concurrent(tickAfter, .{ agent, at - now }) catch {
            // Without a timer, nothing would show or hide it later.
            self.display.shown = wanted;
            self.display.since = now;
            {
                agent.status_lock.lockUncancelable(agent.io);
                defer agent.status_lock.unlock(agent.io);
                agent.activity = wanted;
            }
            self.sendActivity();
            agent.repaint();
            return;
        };
    }

    /// Tells the UI the activity that shows.
    fn sendActivity(self: *Owner) void {
        const shown = self.display.shown orelse return self.send(.{ .activity = null });
        const text = self.agent.gpa.dupe(u8, shown.text) catch return;
        self.send(.{ .activity = .{ .text = text, .progress = shown.progress } });
    }

    fn tickAfter(agent: *Agent, delay_ms: i64) void {
        agent.io.sleep(.fromMilliseconds(delay_ms), .awake) catch return;
        agent.events.putOne(agent.io, .tick) catch {};
    }

    /// Follows which call runs from what the runner tells the UI, so that an
    /// action can go to it without a lock.
    fn observe(self: *Owner, message: protocol.core.Message) void {
        switch (message) {
            .tool_start => |start| {
                self.forgetCall();
                const gpa = self.agent.gpa;
                const id = gpa.dupe(u8, start.call_id) catch return;
                const copy = copyActions(gpa, start.actions) catch return gpa.free(id);
                self.call = .{ .id = id, .actions = copy };
                self.publish();
            },
            .tool_result => |result| if (self.call) |call| {
                if (std.mem.eql(u8, call.id, result.call_id)) {
                    self.forgetCall();
                    self.publish();
                }
            },
            .usage => self.agent.repaint(),
            .widget => |widget| for (&self.kept, kept_names) |*kept, name| {
                if (!std.mem.eql(u8, widget.name, name)) continue;
                const copy = widget.dupe(self.agent.gpa) catch return;
                if (kept.*) |old| old.deinit(self.agent.gpa);
                kept.* = copy;
            },
            else => {},
        }
    }

    fn overlayIndex(self: *Owner, id: u32) ?usize {
        for (self.open_overlays.items, 0..) |open, index| {
            if (open.id == id) return index;
        }
        return null;
    }

    /// Shows the overlay, which the owner owns, or tells its handler that it
    /// was cancelled when no UI can show it.
    fn openOverlay(self: *Owner, overlay: overlays.Overlay, handler: Agent.OverlayHandler) void {
        const gpa = self.agent.gpa;
        show: {
            if (self.ui == null and self.pending == null) break :show;
            if (self.stopping or !overlays.valid(overlay.nodes)) break :show;
            self.open_overlays.append(gpa, .{ .id = overlay.id, .handler = handler }) catch break :show;
            if (self.ui) |ui| {
                if (ui.send(.{ .overlay_open = overlay })) return;
            } else if (self.pending.?.queued.append(gpa, .{ .overlay_open = overlay })) return else |_| {}
            _ = self.open_overlays.pop();
        }
        overlay.deinit(gpa);
        self.deliver(handler, .{ .id = overlay.id, .kind = .cancel });
    }

    /// Gives `event`, which the owner owns, to `handler`: the event of a
    /// dialog of the agent at once, because the helper can wait for a command
    /// that waits for a confirmation, and any other through the helper.
    fn deliver(self: *Owner, handler: Agent.OverlayHandler, event: overlays.Event) void {
        const agent = self.agent;
        if (Agent.native(handler)) {
            defer event.deinit(agent.gpa);
            handler.deliver(handler.ctx, event);
            if (event.kind == .submit and handler.deliver == Agent.confirmEvent) if (self.overlayIndex(event.id)) |index| {
                _ = self.open_overlays.orderedRemove(index);
                self.send(.{ .overlay_close = event.id });
            };
            return;
        }
        if (!agent.work.put(agent.gpa, agent.io, .{ .deliver = .{ .handler = handler, .event = event } })) event.deinit(agent.gpa);
    }

    /// Cancels every open overlay, because no UI shows them.
    fn cancelOverlays(self: *Owner) void {
        for (self.open_overlays.items) |open| self.deliver(open.handler, .{ .id = open.id, .kind = .cancel });
        self.open_overlays.clearRetainingCapacity();
    }

    fn forgetCall(self: *Owner) void {
        if (self.call) |call| call.deinit(self.agent.gpa);
        self.call = null;
    }

    /// The actions of the core that can run now: those of the running call,
    /// then `interrupt` while a run goes on.
    fn availableNow(self: *Owner, buffer: []actions.Available) []const actions.Available {
        var count: usize = 0;
        if (self.call) |call| for (call.actions) |action| {
            if (count == buffer.len - 2) break;
            buffer[count] = action;
            count += 1;
        };
        if (self.selection().isNone()) return buffer[0..count];
        if (self.queued.items.len > 0) {
            buffer[count] = actions.recall;
            count += 1;
        }
        buffer[count] = if (self.running) actions.interrupt else actions.compact;
        count += 1;
        return buffer[0..count];
    }

    /// Tells the agent, the UI and the footer which actions can run now, when
    /// that changed.
    fn publish(self: *Owner) void {
        const agent = self.agent;
        var buffer: [16]actions.Available = undefined;
        const now = self.availableNow(&buffer);
        if (sameActions(now, agent.available)) return;
        const copy = copyActions(agent.gpa, now) catch return;
        {
            agent.status_lock.lockUncancelable(agent.io);
            defer agent.status_lock.unlock(agent.io);
            freeActions(agent.gpa, agent.available);
            agent.available = copy;
        }
        self.sendActions();
        agent.repaint();
    }

    fn sendActions(self: *Owner) void {
        const copy = copyActions(self.agent.gpa, self.agent.available) catch return;
        self.send(.{ .actions = copy });
    }

    fn sendBindings(self: *Owner) void {
        const gpa = self.agent.gpa;
        var arena_state: std.heap.ArenaAllocator = .init(gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const all = self.agent.bindings.snapshot(arena) catch return;
        const list = gpa.alloc(protocol.core.Binding, all.len) catch return;
        var made: usize = 0;
        for (all, list) |binding, *out| {
            const key = actions.spell(gpa, binding.key) catch break;
            const name = gpa.dupe(u8, switch (binding.action) {
                .name => |name| name,
                .function => "",
            }) catch {
                gpa.free(key);
                break;
            };
            out.* = .{ .id = binding.id, .key = key, .action = name };
            made += 1;
        }
        if (made < list.len) {
            (protocol.core.Message{ .bindings = list[0..made] }).deinit(gpa);
            return;
        }
        self.send(.{ .bindings = list });
    }

    /// Runs the action `name` of the core with the arguments `args_json`,
    /// which may be empty. Returns false when it cannot run now.
    fn runAction(self: *Owner, name: []const u8, args_json: []const u8) bool {
        const agent = self.agent;
        if (std.mem.eql(u8, name, actions.interrupt.name)) {
            if (!self.running) return false;
            agent.abort.set(agent.io);
            return true;
        }
        if (std.mem.eql(u8, name, actions.recall.name)) {
            if (self.queued.items.len == 0) return false;
            self.returnQueued();
            self.publish();
            return true;
        }
        if (std.mem.eql(u8, name, actions.compact.name)) {
            if (self.running or self.stopping or self.selection().isNone()) return false;
            return self.startCompact(args_json);
        }
        const call = self.call orelse return false;
        for (call.actions, 0..) |action, index| {
            if (!std.mem.eql(u8, action.name, name)) continue;
            const put = agent.actions.putUncancelable(agent.io, &.{@intCast(index)}, 0) catch 0;
            return put == 1;
        }
        return false;
    }

    /// Runs what the binding `binding_id` does.
    fn press(self: *Owner, reply: Reply, binding_id: u32) void {
        const agent = self.agent;
        var arena_state: std.heap.ArenaAllocator = .init(agent.gpa);
        defer arena_state.deinit();
        const binding = (agent.bindings.get(arena_state.allocator(), binding_id) catch null) orelse
            return self.fail(reply, .unknown_action);
        switch (binding.action) {
            .function => |function| {
                if (agent.caller == null) return self.fail(reply, .unknown_action);
                const args = agent.gpa.dupe(u8, binding.args_json) catch return self.fail(reply, .busy);
                if (!agent.work.put(agent.gpa, agent.io, .{ .call = .{ .function = function, .args_json = args } })) {
                    agent.gpa.free(args);
                    return self.fail(reply, .busy);
                }
                self.answer(reply, .press);
            },
            .name => |name| if (self.runAction(name, binding.args_json)) self.answer(reply, .press) else self.fail(reply, .unknown_action),
        }
    }

    fn handle(self: *Owner, request: Request) void {
        const reply: Reply = .{ .id = request.id, .to = request.from };
        switch (request.method) {
            .press, .overlay_event, .pick_model => if (!self.isAttached(request.from)) {
                request.deinit(self.agent.gpa);
                return self.fail(reply, .not_attached);
            },
            .restart, .stop => if (!self.isPrimary(request.from)) {
                return self.fail(reply, if (self.isPending(request.from)) .busy else .not_primary);
            },
            else => {},
        }
        switch (request.method) {
            .attach => |ui| self.attach(reply, ui),
            .restart => {
                // A new core cannot go on with a prompt that runs, nor with a job.
                const jobs_run = if (self.agent.jobs) |jobs| jobs.running() > 0 else false;
                if (self.running or self.queued.items.len > 0 or jobs_run) {
                    return self.fail(reply, .busy);
                }
                const restart = self.agent.restart orelse return self.fail(reply, .restart_failed);
                // The UI attaches again, to the new core or to this one when
                // the restart fails.
                const sent = self.answerSent(reply, .restart);
                self.ui = null;
                self.cancelOverlays();
                if (!sent) return;
                const current = self.selection();
                const err = restart.run(restart.ctx, if (current.isNone()) null else self.agent.full_names[current.model], current.wanted);
                var buffer: [128]u8 = undefined;
                self.sendNotice(.err, std.fmt.bufPrint(&buffer, "cannot restart: {t}", .{err}) catch unreachable);
            },
            .detach => self.detach(reply),
            .stop => {
                self.answer(reply, .stop);
                self.ui = null;
                self.stop();
            },
            .press => |binding| self.press(reply, binding),
            .overlay_event => |event| {
                const index = self.overlayIndex(event.id) orelse {
                    event.deinit(self.agent.gpa);
                    return self.fail(reply, .unknown_action);
                };
                const handler = self.open_overlays.items[index].handler;
                if (handler.deliver == Agent.pickerEvent) return self.pick(reply, index, event);
                if (event.kind == .cancel) _ = self.open_overlays.orderedRemove(index);
                self.answer(reply, .overlay_event);
                self.deliver(handler, event);
            },
            .pick_model => {
                self.answer(reply, .pick_model);
                self.openPicker() catch {};
            },
            // Only the shims ask, on the socket of the core.
            .sandbox_run => {
                request.deinit(self.agent.gpa);
                self.fail(reply, .unsupported);
            },
            .submit => |prompt| self.submit(reply, prompt),
            .interrupt => {
                self.answer(reply, .interrupt);
                if (self.running) {
                    self.agent.abort.set(self.agent.io);
                }
            },
            .set_model => |name| {
                defer self.agent.gpa.free(name);
                const index = models.indexOf(self.agent.models, name) orelse return self.fail(reply, .unknown_model);
                if (!self.selectable(index)) {
                    return self.fail(reply, .unknown_model);
                }
                self.selectModel(reply, .set_model, index);
            },
            .set_thinking => |level| {
                const current = self.selection();
                if (current.isNone()) return self.fail(reply, .no_model);
                self.agent.wanted_level = level;
                const entry = &self.agent.models[current.model];
                self.select(reply, .set_thinking, .{ .model = current.model, .level = models.clamp(entry, level), .wanted = level });
            },
        }
    }

    /// Whether `ui` is the attached UI, or the UI whose attach is not done.
    fn isAttached(self: *Owner, ui: UiSink) bool {
        if (self.ui) |attached| if (attached.eql(ui)) return true;
        if (self.pending) |pending| if (pending.sink.eql(ui)) return true;
        return false;
    }

    /// Whether `ui` is the UI whose attach is in progress.
    fn isPending(self: *Owner, ui: UiSink) bool {
        return if (self.pending) |pending| pending.sink.eql(ui) else false;
    }

    /// Whether `ui` is the primary UI of the session.
    fn isPrimary(self: *Owner, ui: UiSink) bool {
        return if (self.ui) |attached| attached.eql(ui) else false;
    }

    fn selection(self: *Owner) Agent.Selection {
        return .unpack(self.agent.selection.load(.acquire));
    }

    fn selectable(self: *Owner, index: usize) bool {
        return self.agent.usable(&self.agent.models[index]);
    }

    /// Takes the place of the models with `entries`, as `Agent.replaceModels` says.
    fn replaceModels(self: *Owner, entries: []const models.Entry, full_names: []const []const u8, fallback: []const u8) void {
        const agent = self.agent;
        if (entries.len > std.math.maxInt(u16)) return self.sendNotice(.err, "the new list has too many models");
        const old_name, const kept, const selected = swap: {
            agent.status_lock.lockUncancelable(agent.io);
            defer agent.status_lock.unlock(agent.io);
            const now = self.selection();
            const old_name = if (now.isNone()) "" else agent.full_names[now.model];
            // A model whose catalog has not come yet keeps waiting.
            const kept = for (full_names, entries, 0..) |name, *entry, at| {
                if (std.mem.eql(u8, name, old_name)) break if (agent.providerOf(entry) != null) at else null;
            } else null;
            const given = if (models.indexOf(entries, fallback)) |at| if (agent.usable(&entries[at])) at else null else null;
            const index = kept orelse given orelse for (entries, 0..) |*entry, at| {
                if (agent.usable(entry)) break at;
            } else break :swap .{ old_name, kept, null };
            const selected: Agent.Selection = .{ .model = @intCast(index), .level = models.clamp(&entries[index], now.wanted), .wanted = now.wanted };
            agent.models = entries;
            agent.full_names = full_names;
            agent.selection.store(selected.pack(), .release);
            break :swap .{ old_name, kept, selected };
        };
        const now = selected orelse return self.sendNotice(.err, "the new list of models has none that can be used");
        if (kept == null and old_name.len > 0) {
            var buffer: [512]u8 = undefined;
            self.sendNotice(.err, std.fmt.bufPrint(&buffer, "the model {s} is not known any more; using {s}", .{ old_name, full_names[now.model] }) catch "the model is not known any more");
        }
        self.closePicker();
        if (self.choices()) |list| self.send(.{ .models = list }) else |_| {}
        self.announce(now);
        self.publish();
    }

    /// Opens the dialog that picks the model, with the one that is selected
    /// now. Its items are positions in the models that can be selected now,
    /// and a new list of models closes it.
    fn openPicker(self: *Owner) std.mem.Allocator.Error!void {
        const agent = self.agent;
        var arena_state: std.heap.ArenaAllocator = .init(agent.gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const shown = try agent.selectableModels(arena);
        const now = self.selection();
        const items = try arena.alloc(overlays.Item, shown.len);
        var selected: u32 = 0;
        for (shown, items, 0..) |index, *item, position| {
            item.* = .{ .label = agent.full_names[index] };
            if (index == now.model) selected = @intCast(position);
        }
        const overlay: overlays.Overlay = .{ .id = agent.next_overlay.fetchAdd(1, .monotonic), .nodes = try overlays.selectNodes(arena, "Model", items, selected) };
        self.openOverlay(try overlay.dupe(agent.gpa), agent.pickerHandler());
    }

    /// Selects what the user picked in the open picker at `index`, which
    /// shows the models as they are now.
    fn pick(self: *Owner, reply: Reply, index: usize, event: overlays.Event) void {
        const agent = self.agent;
        defer event.deinit(agent.gpa);
        _ = self.open_overlays.orderedRemove(index);
        if (event.kind != .submit) return self.answer(reply, .overlay_event);
        self.send(.{ .overlay_close = event.id });
        var arena_state: std.heap.ArenaAllocator = .init(agent.gpa);
        defer arena_state.deinit();
        const shown = agent.selectableModels(arena_state.allocator()) catch return self.fail(reply, .busy);
        const position = event.index orelse return self.answer(reply, .overlay_event);
        if (position >= shown.len) return self.answer(reply, .overlay_event);
        self.selectModel(reply, .overlay_event, shown[position]);
    }

    /// Closes the picker, whose items are positions in the list of models.
    fn closePicker(self: *Owner) void {
        var index: usize = 0;
        while (index < self.open_overlays.items.len) {
            const open = self.open_overlays.items[index];
            if (open.handler.deliver != Agent.pickerEvent) {
                index += 1;
                continue;
            }
            _ = self.open_overlays.orderedRemove(index);
            self.send(.{ .overlay_close = open.id });
        }
    }

    /// Selects a model, at the level nearest to the one the user asked for.
    fn selectModel(self: *Owner, reply: Reply, method: std.meta.Tag(Request.Method), index: usize) void {
        self.select(reply, method, .{
            .model = @intCast(index),
            .level = models.clamp(&self.agent.models[index], self.agent.wanted_level),
            .wanted = self.agent.wanted_level,
        });
    }

    /// Makes `selected` the selection of the next request, tells the UI and
    /// then answers the request that asked for it.
    fn select(self: *Owner, reply: Reply, method: std.meta.Tag(Request.Method), selected: Agent.Selection) void {
        self.agent.selection.store(selected.pack(), .release);
        defer self.answer(reply, .done(method));
        self.announce(selected);
    }

    fn announce(self: *Owner, selected: Agent.Selection) void {
        self.agent.repaint();
        if (selected.isNone()) return;
        const entry = &self.agent.models[selected.model];
        const model = self.agent.gpa.dupe(u8, self.agent.full_names[selected.model]) catch return;
        self.send(.{ .selection = .{ .model = model, .level = if (models.reasons(entry)) selected.level else null } });
    }

    /// Sends the attached UI the conversation of the session file, the
    /// prompts that wait, and whether a run goes on.
    fn replay(self: *Owner) void {
        self.send(.replay_start);
        defer self.send(.replay_end);
        self.replayFile() catch |err| {
            var text: [128]u8 = undefined;
            self.sendNotice(.err, std.fmt.bufPrint(&text, "cannot show the earlier conversation: {t}", .{err}) catch unreachable);
        };
        const gpa = self.agent.gpa;
        if (self.agent.usageReport()) |report| self.send(.{ .usage = report });
        for (self.queued.items) |prompt| self.send(.{ .queued_prompt = gpa.dupe(u8, prompt) catch continue });
        if (self.running) self.send(.agent_start);
    }

    fn replayFile(self: *Owner) !void {
        const span = trace.begin("session.replay");
        defer span.end();
        const agent = self.agent;
        const gpa = agent.gpa;
        var arena_state: std.heap.ArenaAllocator = .init(gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const file = (try agent.readEarlier(arena)) orelse return;
        var hidden: std.ArrayList([]const u8) = .empty;
        for (file.path) |record| switch (record) {
            .user => |user| self.send(.{ .user_message = try gpa.dupe(u8, user.text) }),
            .assistant => |assistant| {
                if (assistant.thinking.len > 0) self.send(.{ .thinking_delta = try gpa.dupe(u8, assistant.thinking) });
                if (assistant.text.len > 0) self.send(.{ .text_delta = try gpa.dupe(u8, assistant.text) });
                for (assistant.calls) |call| {
                    const raw: sessions.Assistant.Shown = .{ .view = .{ .summary = .{ .text = call.args } } };
                    const shown = switch (call.shown orelse raw) {
                        .view => |view| view,
                        .nothing => {
                            try hidden.append(arena, call.id);
                            continue;
                        },
                    };
                    self.send(.{ .tool_call = try wire.own(gpa, @FieldType(protocol.core.Message, "tool_call"), .{
                        .id = call.id,
                        .name = shown.name orelse call.name,
                        .summary = shown.summary,
                        .expanded = shown.expanded,
                    }) });
                }
            },
            .tool_result => |result| {
                for (hidden.items) |id| {
                    if (std.mem.eql(u8, id, result.call_id)) break;
                } else self.send(.{ .tool_result = try wire.own(gpa, @FieldType(protocol.core.Message, "tool_result"), .{
                    .call_id = result.call_id,
                    .is_error = result.is_error,
                    .summary = result.summary,
                    .expanded = result.expanded,
                }) });
            },
            .event => |event| self.send(.{ .event = try wire.own(gpa, @FieldType(protocol.core.Message, "event"), .{ .source = event.source, .text = event.text }) }),
            .compaction => |done| {
                var buffer: [64]u8 = undefined;
                self.sendNotice(.info, compaction.describe(&buffer, done.tokens_before, done.tokens_after));
            },
            .selection, .usage => {},
        };
    }

    /// Answers after the ui_attach hooks ran. The messages for the UI that
    /// come meanwhile follow the response.
    fn attach(self: *Owner, reply: Reply, request: @FieldType(Request.Method, "attach")) void {
        const agent = self.agent;
        const gpa = agent.gpa;
        const id = reply.id;
        const ui = reply.to;
        const refused: ?protocol.core.Response.Error.Code = if (request.version != protocol.version)
            .incompatible
        else if (self.ui != null or self.pending != null)
            .already_attached
        else
            null;
        if (refused) |code| {
            (Request{ .id = id, .from = ui, .method = .{ .attach = request } }).deinit(gpa);
            return self.fail(reply, code);
        }
        self.attach_seq +%= 1;
        const seq = self.attach_seq;
        self.pending = .{ .seq = seq, .id = id, .sink = ui, .session = self.session() };
        self.greet(request.replay);
        if (request.options.len > 0 or request.actions.len > 0) {
            if (agent.work.put(gpa, agent.io, .{ .attach = .{
                .seq = seq,
                .name = request.name,
                .options = request.options,
                .actions = request.actions,
            } })) return;
        }
        defer (Request{ .id = id, .from = ui, .method = .{ .attach = request } }).deinit(gpa);
        self.finishAttach(seq, request.name, request.options, request.actions, &.{});
    }

    /// Sends what a UI that attaches gets after the response.
    fn greet(self: *Owner, with_replay: bool) void {
        for (self.kept) |kept| if (kept) |widget| {
            if (widget.dupe(self.agent.gpa)) |copy| self.send(.{ .widget = copy }) else |_| {}
        };
        if (self.display.shown != null) self.sendActivity();
        if (with_replay) self.replay();
        if (self.returned) |text| {
            self.returned = null;
            self.send(.{ .prompts_returned = .{ .count = 0, .text = text } });
        }
        for (self.agent.notices) |notice| self.sendNotice(notice.kind, notice.text);
        for (self.unseen.items) |notice| self.send(.{ .notice = notice });
        self.unseen.clearRetainingCapacity();
        self.sendActions();
    }

    /// Binds the default keys of `ui_actions`, answers the attach `seq` with
    /// `options` and the bindings, and attaches its UI. Does nothing when that
    /// attach is no longer pending.
    fn finishAttach(
        self: *Owner,
        seq: u32,
        name: []const u8,
        options: []const u8,
        ui_actions: []const actions.UiAction,
        notes: []const Notes.Note,
    ) void {
        const gpa = self.agent.gpa;
        const pending = self.pending orelse return;
        if (pending.seq != seq) return;
        self.pending = null;
        self.agent.bindings.bindUi(name, ui_actions) catch {};
        var queued = pending.queued;
        defer queued.deinit(gpa);
        var session_reply = pending.session;
        session_reply.options = gpa.dupe(u8, options) catch "";
        const message: protocol.core.Message = .{ .response = .{ .id = pending.id, .outcome = .{ .result = .{ .attach = session_reply } } } };
        if (pending.sink.send(message)) {
            self.ui = pending.sink;
            self.sendBindings();
        } else {
            message.deinit(gpa);
        }
        // Flush replay messages before attach notices so replay_start does not clear them.
        for (queued.items) |queued_message| self.send(queued_message);
        if (self.ui != null) {
            for (notes) |note| self.sendNotice(note.kind, note.text);
        } else {
            self.cancelOverlays();
        }
    }

    /// Fails the pending attach. Its UI still gets the responses queued for
    /// it. The notices and returned prompts wait for the next UI.
    fn dropAttach(self: *Owner) void {
        const gpa = self.agent.gpa;
        const pending = self.pending.?;
        self.pending = null;
        var queued = pending.queued;
        defer queued.deinit(gpa);
        pending.session.deinit(gpa);
        _ = pending.sink.send(.{ .response = .{ .id = pending.id, .outcome = .{ .err = .{ .code = .detached } } } });
        for (queued.items) |message| switch (message) {
            .response => if (!pending.sink.send(message)) message.deinit(gpa),
            else => self.send(message),
        };
        self.cancelOverlays();
    }

    /// A copy of the session for a UI. Empty when memory runs out, because
    /// the attach must still get its answer.
    fn session(self: *Owner) protocol.core.Session {
        const gpa = self.agent.gpa;
        const selected = self.selection();
        const entry: ?*const models.Entry = if (selected.isNone()) null else &self.agent.models[selected.model];
        const name = if (selected.isNone()) "" else self.agent.full_names[selected.model];
        const model = gpa.dupe(u8, name) catch return .{ .model = "", .cwd = "" };
        const cwd = gpa.dupe(u8, self.agent.cwd) catch {
            gpa.free(model);
            return .{ .model = "", .cwd = "" };
        };
        const id = gpa.dupe(u8, self.agent.session_id) catch "";
        return .{
            .id = id,
            .pid = self.agent.pid,
            .model = model,
            .level = if (entry) |known| if (models.reasons(known)) selected.level else null else null,
            .cwd = cwd,
            .models = self.choices() catch &.{},
        };
    }

    /// The models that can be selected, with their levels, in `gpa`.
    fn choices(self: *Owner) std.mem.Allocator.Error![]const protocol.core.Session.Choice {
        const gpa = self.agent.gpa;
        var list: std.ArrayList(protocol.core.Session.Choice) = .empty;
        errdefer {
            for (list.items) |choice| {
                gpa.free(choice.name);
                gpa.free(choice.levels);
            }
            list.deinit(gpa);
        }
        for (self.agent.models, 0..) |*entry, index| {
            if (!self.selectable(index)) continue;
            var levels: std.ArrayList(models.Level) = .empty;
            defer levels.deinit(gpa);
            if (models.reasons(entry)) {
                for (std.enums.values(models.Level)) |level| {
                    if (entry.levels.get(level) != null) try levels.append(gpa, level);
                }
            }
            const name = try gpa.dupe(u8, self.agent.full_names[index]);
            errdefer gpa.free(name);
            try list.append(gpa, .{ .name = name, .levels = try levels.toOwnedSlice(gpa), .cost = entry.cost });
        }
        return list.toOwnedSlice(gpa);
    }

    fn detach(self: *Owner, reply: Reply) void {
        if (self.pending) |pending| if (pending.sink.eql(reply.to)) self.dropAttach();
        if (self.ui) |attached| {
            if (attached.eql(reply.to)) {
                self.ui = null;
                self.cancelOverlays();
            }
        }
        _ = reply.to.send(.{ .response = .{ .id = reply.id, .outcome = .{ .result = .detach } } });
    }

    /// Shows an event to the user, and lets the model hear it as `raise` says.
    fn wake(self: *Owner, event: provider.Event) void {
        const gpa = self.agent.gpa;
        if (event.dupe(gpa)) |shown| {
            self.send(.{ .event = .{ .source = shown.source, .text = shown.text } });
        } else |_| {}
        if (self.stopping) return event.deinit(gpa);
        if (self.running) {
            const put = self.agent.wakes.putUncancelable(self.agent.io, &.{event}, 0) catch 0;
            if (put == 1) return;
        }
        self.held.append(gpa, event) catch return event.deinit(gpa);
        if (!self.running and !self.waiting_for_user and !self.selection().isNone()) {
            self.send(.agent_start);
            self.startRun(.{});
        }
    }

    /// Gives the runner `prompts` with the events that wait.
    fn startRun(self: *Owner, prompts: Agent.Prompts) void {
        const gpa = self.agent.gpa;
        self.setActivityText(null);
        const events = self.held.toOwnedSlice(gpa) catch blk: {
            for (self.held.items) |event| event.deinit(gpa);
            self.held.clearRetainingCapacity();
            break :blk &.{};
        };
        self.agent.abort.reset();
        const pending = blk: {
            const now = self.selection();
            if (now.isNone() or !self.agent.models[now.model].pending) break :blk null;
            break :blk gpa.dupe(u8, self.agent.full_names[now.model]) catch null;
        };
        // The queue is empty while no prompt runs, and only the owner closes it, when it stops.
        self.agent.prompts.putOneUncancelable(self.agent.io, .{ .prompts = prompts, .events = events, .pending = pending }) catch unreachable;
        self.running = true;
        self.publish();
        self.showActivity();
    }

    /// Gives the runner a compaction, with what `args_json` asks of it.
    fn startCompact(self: *Owner, args_json: []const u8) bool {
        const agent = self.agent;
        const Args = struct { instructions: []const u8 = "" };
        var arena_state: std.heap.ArenaAllocator = .init(agent.gpa);
        defer arena_state.deinit();
        const args: Args = if (args_json.len == 0) .{} else std.json.parseFromSliceLeaky(Args, arena_state.allocator(), args_json, .{ .ignore_unknown_fields = true }) catch .{};
        const extra = agent.gpa.dupe(u8, args.instructions) catch return false;
        agent.abort.reset();
        self.send(.agent_start);
        agent.prompts.putOneUncancelable(agent.io, .{ .compact = extra }) catch unreachable;
        self.running = true;
        self.publish();
        self.showActivity();
        return true;
    }

    fn submit(self: *Owner, reply: Reply, prompt: []const u8) void {
        if (self.stopping) {
            self.agent.gpa.free(prompt);
            return self.fail(reply, .refused);
        }
        if (self.selection().isNone()) {
            self.agent.gpa.free(prompt);
            return self.fail(reply, .no_model);
        }
        self.waiting_for_user = false;
        self.queued.appendBounded(prompt) catch {
            self.agent.gpa.free(prompt);
            return self.fail(reply, .refused);
        };
        if (self.running) self.publish();
        self.answer(reply, .submit);
        if (!self.running) {
            self.send(.agent_start);
            self.startRun(self.takeQueued());
        }
    }

    /// Takes every queued prompt off the queue, and tells the UI that each starts.
    fn takeQueued(self: *Owner) Agent.Prompts {
        var taken: Agent.Prompts = .{ .len = self.queued.items.len };
        @memcpy(taken.buffer[0..taken.len], self.queued.items);
        self.queued.clearRetainingCapacity();
        for (taken.items()) |_| self.send(.prompt_start);
        self.publish();
        return taken;
    }

    fn finish(self: *Owner) void {
        self.running = false;
        self.setActivityText(null);
        defer self.showActivity();
        defer self.publish();
        if (self.agent.abort.isSet()) {
            self.returnQueued();
            self.waiting_for_user = true;
        }
        // Events that came after the runner last looked.
        var buffer: [8]provider.Event = undefined;
        while (true) {
            const got = self.agent.wakes.getUncancelable(self.agent.io, &buffer, 0) catch 0;
            if (got == 0) break;
            for (buffer[0..got]) |event| self.held.append(self.agent.gpa, event) catch event.deinit(self.agent.gpa);
        }
        if (self.queued.items.len > 0) {
            return self.startRun(self.takeQueued());
        }
        if (self.held.items.len > 0 and !self.waiting_for_user and !self.stopping) {
            return self.startRun(.{});
        }
        self.send(.agent_end);
    }

    /// Ends the run and the waits of the helper. The owner goes on until
    /// the runner and the helper are done, because both can still send to it.
    fn stop(self: *Owner) void {
        const agent = self.agent;
        self.stopping = true;
        for (self.queued.items) |prompt| agent.gpa.free(prompt);
        self.queued.clearRetainingCapacity();
        self.cancelOverlays();
        agent.abort.set(agent.io);
        agent.prompts.close(agent.io);
    }

    /// Sends the text of every queued prompt back and takes them off the queue.
    fn returnQueued(self: *Owner) void {
        const gpa = self.agent.gpa;
        const taken = self.queued.items;
        if (taken.len == 0) {
            return;
        }
        defer {
            for (taken) |prompt| gpa.free(prompt);
            self.queued.clearRetainingCapacity();
        }
        var parts: [max_queued][]const u8 = undefined;
        var kept: usize = 0;
        for (taken) |prompt| {
            if (std.mem.trim(u8, prompt, &std.ascii.whitespace).len == 0) {
                continue;
            }
            parts[kept] = prompt;
            kept += 1;
        }
        const text = std.mem.join(gpa, "\n\n", parts[0..kept]) catch text: {
            self.sendNotice(.err, "out of memory; the queued prompts were lost");
            break :text "";
        };
        self.send(.{ .prompts_returned = .{ .count = taken.len, .text = text } });
    }

    /// Answers the request of `reply` with what its method returns.
    fn answer(self: *Owner, reply: Reply, result: protocol.core.Response.Result) void {
        _ = self.respond(reply, .{ .result = result });
    }

    fn answerSent(self: *Owner, reply: Reply, result: protocol.core.Response.Result) bool {
        return self.respond(reply, .{ .result = result });
    }

    fn fail(self: *Owner, reply: Reply, code: protocol.core.Response.Error.Code) void {
        _ = self.respond(reply, .{ .err = .{ .code = code } });
    }

    /// Sends a response to the UI that asked. A UI whose attach is not done
    /// gets it after the attach response. Returns false when delivery failed.
    fn respond(self: *Owner, reply: Reply, outcome: protocol.core.Response.Outcome) bool {
        const message: protocol.core.Message = .{ .response = .{ .id = reply.id, .outcome = outcome } };
        if (self.isAttached(reply.to)) return self.sendTracked(message);
        if (reply.to.send(message)) return true;
        message.deinit(self.agent.gpa);
        return false;
    }

    /// Sends a message to the attached UI. Without one, it keeps a few
    /// notices and the returned prompts for the next UI, and drops the rest.
    fn send(self: *Owner, message: protocol.core.Message) void {
        _ = self.sendTracked(message);
    }

    fn sendTracked(self: *Owner, message: protocol.core.Message) bool {
        if (self.ui) |ui| {
            if (ui.send(message)) {
                return true;
            }
            message.deinit(self.agent.gpa);
            return false;
        } else if (self.pending) |*pending| {
            if (pending.queued.append(self.agent.gpa, message)) return true else |_| {}
        } else switch (message) {
            .notice => |notice| {
                self.keepUnseen(notice);
                return true;
            },
            .prompts_returned => |returned| {
                const gpa = self.agent.gpa;
                const old = self.returned orelse {
                    self.returned = returned.text;
                    return true;
                };
                self.returned = std.mem.join(gpa, "\n\n", &.{ old, returned.text }) catch {
                    gpa.free(returned.text);
                    return true;
                };
                gpa.free(old);
                gpa.free(returned.text);
                return true;
            },
            else => {},
        }
        message.deinit(self.agent.gpa);
        return false;
    }

    /// Keeps a notice, which it owns, for the next UI, or frees it.
    fn keepUnseen(self: *Owner, notice: Notice) void {
        if (self.unseen.items.len < max_unseen) {
            if (self.unseen.append(self.agent.gpa, notice)) return else |_| {}
        }
        self.agent.gpa.free(notice.text);
    }

    fn sendNotice(self: *Owner, kind: Notice.Kind, text: []const u8) void {
        const copy = self.agent.gpa.dupe(u8, text) catch return;
        self.send(.{ .notice = .{ .kind = kind, .text = copy } });
    }
};

/// Notices that the owner sends once a UI can get them.
const Notes = struct {
    arena: std.mem.Allocator,
    list: std.ArrayList(Note) = .empty,

    const Note = struct { kind: Notice.Kind, text: []const u8 };

    fn notify(self: *Notes) tools.Notify {
        return .{ .ctx = self, .send = send };
    }

    fn send(ctx: *anyopaque, level: tools.Notify.Level, text: []const u8) void {
        const self: *Notes = @ptrCast(@alignCast(ctx));
        self.add(if (level == .info) .info else .err, self.arena.dupe(u8, text) catch return);
    }

    fn add(self: *Notes, kind: Notice.Kind, text: []const u8) void {
        self.list.append(self.arena, .{ .kind = kind, .text = text }) catch {};
    }
};

/// Collects the streamed answer and forwards every delta toward the UI.
/// Takes the reply that holds a summary. Nothing of it goes to the UI.
const Summary = struct {
    gpa: std.mem.Allocator,
    text: std.ArrayList(u8) = .empty,
    calls: usize = 0,
    usage: ?provider.Usage = null,
    out_of_memory: bool = false,

    fn deinit(self: *Summary) void {
        self.text.deinit(self.gpa);
    }

    fn sink(self: *Summary) provider.StreamSink {
        return .{ .ctx = self, .text_delta = textDelta, .thinking_delta = ignore, .tool_call = takeCall, .usage = reportUsage, .state = dropState };
    }

    fn textDelta(ctx: *anyopaque, delta: []const u8) void {
        const self: *Summary = @ptrCast(@alignCast(ctx));
        self.text.appendSlice(self.gpa, delta) catch {
            self.out_of_memory = true;
        };
    }

    fn ignore(_: *anyopaque, _: []const u8) void {}

    fn takeCall(ctx: *anyopaque, _: ToolCall) void {
        const self: *Summary = @ptrCast(@alignCast(ctx));
        self.calls += 1;
    }

    fn reportUsage(ctx: *anyopaque, used: provider.Usage) void {
        const self: *Summary = @ptrCast(@alignCast(ctx));
        self.usage = used;
    }

    fn dropState(_: *anyopaque, _: provider.State) void {}
};

const Stream = struct {
    run: *Run,
    text: std.ArrayList(u8) = .empty,
    thinking: std.ArrayList(u8) = .empty,
    calls: std.ArrayList(ToolCall) = .empty,
    /// What the UI was shown of each call of `calls`. `arena` owns it.
    shown: std.ArrayList(?sessions.Assistant.Shown) = .empty,
    arena: std.heap.ArenaAllocator,
    usage: ?provider.Usage = null,
    /// The full name of the model that is asked.
    model: []const u8,
    state: ?provider.State = null,
    /// Part of the reply was dropped.
    out_of_memory: bool = false,

    fn deinit(self: *Stream) void {
        const gpa = self.run.agent.gpa;
        self.text.deinit(gpa);
        self.thinking.deinit(gpa);
        for (self.calls.items) |call| call.deinit(gpa);
        self.calls.deinit(gpa);
        if (self.state) |state| state.deinit(gpa);
        self.arena.deinit();
    }

    fn sink(self: *Stream) provider.StreamSink {
        return .{ .ctx = self, .text_delta = onText, .thinking_delta = onThinking, .tool_call = onCall, .usage = onUsage, .state = onState };
    }

    fn onUsage(ctx: *anyopaque, usage: provider.Usage) void {
        const self: *Stream = @ptrCast(@alignCast(ctx));
        self.usage = usage;
    }

    fn onState(ctx: *anyopaque, state: provider.State) void {
        const self: *Stream = @ptrCast(@alignCast(ctx));
        self.state = (provider.State{ .shape = state.shape, .model = self.model, .json = state.json }).dupe(self.run.agent.gpa) catch return self.lose();
    }

    fn onText(ctx: *anyopaque, delta: []const u8) void {
        const self: *Stream = @ptrCast(@alignCast(ctx));
        const gpa = self.run.agent.gpa;
        if (self.text.items.len == 0 and self.thinking.items.len == 0) {
            trace.mark("agent.first_token");
        }
        self.text.appendSlice(gpa, delta) catch return self.lose();
        if (self.run.parent != null) return;
        const copy = gpa.dupe(u8, delta) catch return;
        self.run.agent.send(.{ .text_delta = copy });
    }

    fn onThinking(ctx: *anyopaque, delta: []const u8) void {
        const self: *Stream = @ptrCast(@alignCast(ctx));
        const gpa = self.run.agent.gpa;
        if (self.text.items.len == 0 and self.thinking.items.len == 0) {
            trace.mark("agent.first_token");
        }
        self.thinking.appendSlice(gpa, delta) catch return self.lose();
        if (self.run.parent != null) return;
        const copy = gpa.dupe(u8, delta) catch return;
        self.run.agent.send(.{ .thinking_delta = copy });
    }

    fn onCall(ctx: *anyopaque, call: ToolCall) void {
        const self: *Stream = @ptrCast(@alignCast(ctx));
        const gpa = self.run.agent.gpa;
        const owned = call.dupe(gpa) catch return self.lose();
        self.calls.append(gpa, owned) catch {
            owned.deinit(gpa);
            return self.lose();
        };
        const shown = renderCall(self.arena.allocator(), self.run, call.name, call.args_json) catch null;
        self.shown.append(self.arena.allocator(), shown) catch return self.lose();
        if (self.run.quiet) return;
        if (shown) |rendered| switch (rendered) {
            .view => |view| self.show(call, view) catch {},
            .nothing => {},
        };
    }

    fn lose(self: *Stream) void {
        self.out_of_memory = true;
    }

    fn show(self: *Stream, call: ToolCall, shown: sessions.Assistant.View) !void {
        const gpa = self.run.agent.gpa;
        const id = try self.run.uiId(call.id);
        errdefer gpa.free(id);
        const parent: ?[]const u8 = if (self.run.parent) |call_id| try gpa.dupe(u8, call_id) else null;
        errdefer if (parent) |owned| gpa.free(owned);
        const name = try gpa.dupe(u8, shown.name orelse call.name);
        errdefer gpa.free(name);
        const summary = try shown.summary.dupe(gpa);
        errdefer summary.deinit(gpa);
        self.run.agent.send(.{ .tool_call = .{ .id = id, .parent = parent, .name = name, .summary = summary, .expanded = try shown.expanded.dupe(gpa) } });
    }
};

/// How a UI shows a call of the tool `name`.
fn renderCall(arena: std.mem.Allocator, run: *const Run, name: []const u8, args_json: []const u8) !sessions.Assistant.Shown {
    const span = trace.begin("agent.render_call");
    defer span.end();
    const agent = run.agent;
    const ctx: tools.RenderContext = .{ .cwd = agent.cwd, .tools = .{ .registry = agent.registry, .ctx = run, .allows = Run.allows } };
    const rendered = try agent.registry.renderCall(arena, ctx, name, args_json) orelse return .nothing;
    const renamed = if (rendered.name) |shown| !std.mem.eql(u8, shown, name) else false;
    return .{ .view = .{
        .name = if (renamed) rendered.name else null,
        .summary = try .init(arena, rendered.summary),
        .expanded = try .init(arena, rendered.expanded),
    } };
}

const testing = std.testing;
const helpers = @import("testing.zig");
const Scripted = helpers.Scripted;
const EventLog = helpers.EventLog(protocol.core.Message);
const toolCall = helpers.toolCall;

const test_model: models.Entry = .{ .name = "model", .id = "provider/model", .provider = "fake", .max_output = 0 };

fn named(streamer: provider.Provider) Agent.NamedProvider {
    return .{ .name = "fake", .provider = streamer };
}

fn testOptions(providers: []const Agent.NamedProvider) Agent.Options {
    return .{
        .environ = .empty,
        .providers = providers,
        .base_prompt = "system",
        .models = (&test_model)[0..1],
        .model = 0,
        .cwd = "/work",
        // No widgets, so that a test knows which messages come.
        .widgets = .{ .footerFn = noFooter, .editorFn = noEditor },
        .activity_display = .{ .delay_ms = 0, .hold_ms = 0 },
    };
}

fn noFooter(_: ?*anyopaque, _: std.mem.Allocator, _: widgets.Status) ?widgets.Made([]const widgets.Row) {
    return null;
}

fn noEditor(_: ?*anyopaque, _: std.mem.Allocator, _: widgets.Status) ?widgets.Made([2]widgets.Row) {
    return null;
}

/// A top border of one segment that tells the activity.
fn statusEditor(_: ?*anyopaque, arena: std.mem.Allocator, status: widgets.Status) ?widgets.Made([2]widgets.Row) {
    const segment = tools.content.text(arena, if (status.activity) |activity| activity.text else "idle") catch return null;
    return .{ .content = .{ arena.dupe(tools.content.Content, &.{segment}) catch return null, &.{} } };
}

/// A footer of one segment that tells the status.
fn statusFooter(_: ?*anyopaque, arena: std.mem.Allocator, status: widgets.Status) ?widgets.Made([]const widgets.Row) {
    const text = std.fmt.allocPrint(arena, "{s} {?t} {s} {d}", .{ status.model, status.level, status.cwd, status.usage.input }) catch return null;
    const segment = tools.content.text(arena, text) catch return null;
    return .{ .content = arena.dupe(widgets.Row, &.{arena.dupe(tools.content.Content, &.{segment}) catch return null}) catch return null };
}

/// A footer that counts its paints, and expires at once for the first two.
fn countingFooter(ctx: ?*anyopaque, arena: std.mem.Allocator, status: widgets.Status) ?widgets.Made([]const widgets.Row) {
    const count: *usize = @ptrCast(@alignCast(ctx.?));
    count.* += 1;
    const segment = tools.content.text(arena, std.fmt.allocPrint(arena, "{d}", .{count.*}) catch return null) catch return null;
    const rows = arena.dupe(widgets.Row, &.{arena.dupe(tools.content.Content, &.{segment}) catch return null}) catch return null;
    return .{ .content = rows, .expires_ms = if (count.* < 3) status.now_ms else null };
}

test "a widget that expires is made again, though nothing changed" {
    var count: usize = 0;
    var options = testOptions(&.{});
    options.widgets = .{ .ctx = &count, .footerFn = countingFooter, .editorFn = noEditor };
    var harness: Harness = undefined;
    try harness.initOptions(&.{}, options);
    defer harness.deinit();
    harness.log.skip = null;

    try expectFooter(&harness.log, "3");
}

/// Waits until the last footer that `log` got is one segment with `text`.
fn expectFooter(log: *EventLog, text: []const u8) !void {
    return expectWidget(log, widgets.footer, text);
}

/// Waits until the last widget `name` that `log` got starts with `text`.
fn expectWidget(log: *EventLog, name: []const u8, text: []const u8) !void {
    var seen: usize = 0;
    while (true) {
        log.collect();
        var last: ?protocol.core.Widget = null;
        for (log.events.items) |event| switch (event) {
            .widget => |widget| if (std.mem.eql(u8, widget.name, name)) {
                last = widget;
            },
            else => {},
        };
        if (last) |widget| {
            if (std.mem.eql(u8, widget.rows[0][0].text, text)) return;
        }
        seen = log.count(.widget);
        log.waitFor(.widget, seen + 1) catch {
            std.debug.print("the last {s}: {s}\n", .{ name, if (last) |widget| widget.rows[0][0].text else "none" });
            return error.Timeout;
        };
    }
}

/// Waits until the last activity that `log` got has `text`, or is null
/// when `text` is.
fn expectActivity(log: *EventLog, text: ?[]const u8) !void {
    while (true) {
        log.collect();
        var last: ??protocol.core.Activity = null;
        for (log.events.items) |event| switch (event) {
            .activity => |activity| last = activity,
            else => {},
        };
        if (last) |activity| {
            const got: ?[]const u8 = if (activity) |shown| shown.text else null;
            if (got == null and text == null) return;
            if (got != null and text != null and std.mem.eql(u8, got.?, text.?)) return;
        }
        log.waitFor(.activity, log.count(.activity) + 1) catch return error.Timeout;
    }
}

test "the editor borders show the activity of a run, and are told to the next UI that attaches" {
    var options = testOptions(&.{});
    options.widgets = .{ .footerFn = noFooter, .editorFn = statusEditor };
    var harness: Harness = undefined;
    try harness.initOptions(&.{.{ .text = &.{"partial"}, .wait_for_abort = true }}, options);
    defer harness.deinit();
    harness.log.skip = null;

    try harness.submit("go");
    try expectWidget(&harness.log, widgets.editor, "Working");
    try testing.expect(harness.agent.trigger("interrupt"));
    try expectWidget(&harness.log, widgets.editor, "idle");

    try harness.send(.detach);
    try harness.log.waitFor(.response, harness.log.count(.response) + 1);
    var next: EventLog = .{ .skip = helpers.isWidgetless };
    defer next.deinit();
    try harness.sendFrom(next.sink(), .{ .attach = .{} });
    try next.waitFor(.response, 1);
    try expectWidget(&next, widgets.editor, "idle");
    // The response to a detach is the last message, so none arrives after the log is gone.
    try harness.sendFrom(next.sink(), .detach);
    try next.waitFor(.response, 2);
}

test "the footer tells the session to a UI, again when the usage or the selection changes, and to the next UI that attaches" {
    var options = testOptions(&.{});
    options.models = &choices;
    options.level = .high;
    options.widgets = .{ .footerFn = statusFooter, .editorFn = noEditor };
    var harness: Harness = undefined;
    try harness.initOptions(&.{.{ .text = &.{"hi"}, .usage = .{ .input = 7, .output = 2 } }}, options);
    defer harness.deinit();
    harness.log.skip = null;

    try harness.run("go");
    try expectFooter(&harness.log, "fake/wide high /work 7");
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    var status: widgets.Status = .{ .model = "", .cwd = "" };
    try harness.agent.fillUsage(arena_state.allocator(), &status);
    try testing.expectEqual(@as(u64, 7), status.usage.input);

    _ = try harness.ask(.{ .set_model = try testing.allocator.dupe(u8, "plain") });
    try expectFooter(&harness.log, "fake/plain null /work 7");
    try harness.agent.choose("narrow", .low);
    try expectFooter(&harness.log, "fake/narrow low /work 7");

    try harness.send(.detach);
    try harness.log.waitFor(.response, harness.log.count(.response) + 1);
    var next: EventLog = .{ .skip = helpers.isWidgetless };
    defer next.deinit();
    try harness.sendFrom(next.sink(), .{ .attach = .{} });
    try next.waitFor(.response, 1);
    try expectFooter(&next, "fake/narrow low /work 7");
}

/// What a request got: done, or the code of its error.
const Answered = enum { ok, already_attached, not_attached, not_primary, incompatible, refused, unknown_model, no_model, busy, restart_failed, unknown_action, unsupported, unreadable };

/// A started agent with a scripted provider and an attached message log. Do
/// not move it after `init`.
const Harness = struct {
    log: EventLog,
    script: Scripted,
    agent: *Agent,
    next_id: protocol.RequestId,

    fn init(self: *Harness, steps: []const Scripted.Step) !void {
        return self.initWith(steps, &test_model);
    }

    fn initWith(self: *Harness, steps: []const Scripted.Step, model: *const models.Entry) !void {
        return self.initModels(steps, model[0..1], models.default_level);
    }

    /// Starts with the first of `entries`.
    fn initModels(self: *Harness, steps: []const Scripted.Step, entries: []const models.Entry, level: models.Level) !void {
        var options = testOptions(&.{});
        options.models = entries;
        options.level = level;
        return self.initOptions(steps, options);
    }

    /// Starts with `options` and the scripted provider.
    fn initOptions(self: *Harness, steps: []const Scripted.Step, base: Agent.Options) !void {
        self.log = .{ .skip = helpers.isState };
        self.script = .init(steps);
        self.next_id = 0;
        var options = base;
        options.providers = &.{named(self.script.asProvider())};
        self.agent = try Agent.init(testing.allocator, testing.io, options);
        try self.agent.start();
        try self.send(.{ .attach = .{} });
        // The attach response is the first message; its own test checks it.
        try self.log.waitFor(.response, 1);
        for (self.log.events.items) |event| event.deinit(testing.allocator);
        self.log.events.clearRetainingCapacity();
    }

    fn deinit(self: *Harness) void {
        // A failed test must not leave the agent task in a held step.
        self.script.release();
        self.agent.deinit();
        self.script.deinit();
        self.log.deinit();
    }

    /// Submits a prompt and waits until the agent is idle again.
    fn run(self: *Harness, prompt: []const u8) !void {
        self.log.collect();
        const ends = self.log.count(.agent_end);
        try self.submit(prompt);
        try self.log.waitFor(.agent_end, ends + 1);
    }

    /// Submits a prompt and waits until the agent answers.
    fn submit(self: *Harness, prompt: []const u8) !void {
        self.log.collect();
        const answered = self.log.count(.response);
        try self.send(.{ .submit = try testing.allocator.dupe(u8, prompt) });
        try self.log.waitFor(.response, answered + 1);
    }

    /// Sends a request and returns whether it was done, or why it failed.
    fn ask(self: *Harness, method: protocol.ui.Request.Method) !Answered {
        return self.askFrom(self.log.sink(), method);
    }

    /// `ask` from `from`, whose responses reach the log.
    fn askFrom(self: *Harness, from: UiSink, method: protocol.ui.Request.Method) !Answered {
        self.log.collect();
        const answered = self.log.count(.response);
        const id = self.next_id;
        try self.sendFrom(from, method);
        try self.log.waitFor(.response, answered + 1);
        var index = self.log.events.items.len;
        while (index > 0) {
            index -= 1;
            switch (self.log.events.items[index]) {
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

    /// The last selection that the agent reported.
    fn selection(self: *Harness) ?protocol.core.Selection {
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
    fn send(self: *Harness, method: protocol.ui.Request.Method) !void {
        return self.sendFrom(self.log.sink(), method);
    }

    /// Sends a request from `from` and takes ownership of its method.
    fn sendFrom(self: *Harness, from: UiSink, method: protocol.ui.Request.Method) !void {
        const message: protocol.ui.Request = .{ .id = self.next_id, .from = from, .method = method };
        self.next_id += 1;
        if (!self.agent.sink().send(message)) {
            message.deinit(testing.allocator);
            return error.Closed;
        }
    }

    /// Interrupts the agent and waits until the running prompt sees it.
    fn interrupt(self: *Harness) !void {
        try self.send(.interrupt);
        if (!self.agent.abort.wait(testing.io, .{ .duration = .{ .raw = .fromSeconds(10), .clock = .awake } })) {
            return error.Timeout;
        }
    }

    fn request(self: *Harness, index: usize) Scripted.Request {
        return self.script.requests.items[index];
    }

    /// The usage reports so far, in arrival order.
    fn usage(self: *Harness, arena: std.mem.Allocator) ![]const protocol.core.UsageReport {
        var reports: std.ArrayList(protocol.core.UsageReport) = .empty;
        for (self.log.events.items) |event| switch (event) {
            .usage => |report| try reports.append(arena, report),
            else => {},
        };
        return reports.items;
    }
};

/// Waits until a writer sends one line through the FIFO at `path`.
fn waitForLine(dir: std.Io.Dir, path: []const u8) !void {
    const Done = union(enum) { line: anyerror!void, late: std.Io.Cancelable!void };
    var buffer: [2]Done = undefined;
    var select: std.Io.Select(Done) = .init(testing.io, &buffer);
    defer select.cancelDiscard();
    try select.concurrent(.line, readLine, .{ dir, path });
    try select.concurrent(.late, std.Io.sleep, .{ testing.io, .fromSeconds(10), .awake });
    switch (try select.await()) {
        .line => |result| try result,
        .late => return error.Timeout,
    }
}

fn readLine(dir: std.Io.Dir, path: []const u8) anyerror!void {
    const file = try dir.openFile(testing.io, path, .{});
    defer file.close(testing.io);
    var buffer: [64]u8 = undefined;
    var reader = file.reader(testing.io, &buffer);
    _ = try reader.interface.takeDelimiterInclusive('\n');
}

fn expectMessages(expected: []const Message, actual: []const Message) !void {
    try testing.expectEqual(expected.len, actual.len);
    for (expected, actual) |want, got| {
        try testing.expectEqual(std.meta.activeTag(want), std.meta.activeTag(got));
        switch (want) {
            .user => |text| try testing.expectEqualStrings(text, got.user),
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

test "a text reply streams between agent_start and agent_end" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var harness: Harness = undefined;
    try harness.init(&.{.{ .text = &.{ "po", "ng" } }});
    defer harness.deinit();

    try harness.run("ping");

    try testing.expectEqualSlices(Tag, &.{ .response, .agent_start, .prompt_start, .text_delta, .text_delta, .agent_end }, try harness.log.tags(arena));
    try testing.expectEqual(protocol.core.Response{ .id = 1, .outcome = .{ .result = .submit } }, harness.log.events.items[0].response);
    try testing.expectEqualStrings("pong", try harness.log.text(arena));
}

test "attach answers with the model and the working directory" {
    var log: EventLog = .{ .skip = helpers.isState };
    defer log.deinit();
    var script: Scripted = .init(&.{});
    defer script.deinit();
    const agent = try Agent.init(testing.allocator, testing.io, testOptions(&.{named(script.asProvider())}));
    defer agent.deinit();
    try agent.start();

    try testing.expect(agent.sink().send(.{ .id = 7, .from = log.sink(), .method = .{ .attach = .{} } }));

    try log.waitFor(.response, 1);
    const response = log.events.items[0].response;
    try testing.expectEqual(7, response.id);
    try testing.expectEqualStrings("fake/model", response.outcome.result.attach.model);
    try testing.expectEqual(null, response.outcome.result.attach.level);
    try testing.expectEqualStrings("/work", response.outcome.result.attach.cwd);
}

test "an attach with another protocol version is answered incompatible and does not attach" {
    var log: EventLog = .{ .skip = helpers.isState };
    defer log.deinit();
    var script: Scripted = .init(&.{});
    defer script.deinit();
    const agent = try Agent.init(testing.allocator, testing.io, testOptions(&.{named(script.asProvider())}));
    defer agent.deinit();
    try agent.start();

    try testing.expect(agent.sink().send(.{ .id = 3, .from = log.sink(), .method = .{ .attach = .{ .version = protocol.version + 1 } } }));
    try log.waitFor(.response, 1);
    try testing.expectEqual(protocol.core.Response{ .id = 3, .outcome = .{ .err = .{ .code = .incompatible } } }, log.events.items[0].response);

    try testing.expect(agent.sink().send(.{ .id = 4, .from = log.sink(), .method = .{ .attach = .{} } }));
    try log.waitFor(.response, 2);
    try testing.expectEqualStrings("fake/model", log.events.items[1].response.outcome.result.attach.model);
}

const session_id = "20260102T030405-0123abcd";

fn loadSession(dir: std.Io.Dir) !sessions.Loaded {
    const text = try dir.readFileAlloc(testing.io, session_id ++ ".jsonl", testing.allocator, .limited(1 << 20));
    defer testing.allocator.free(text);
    return sessions.parse(testing.allocator, text);
}

test "the agent records the conversation, the usage and the selection in its journal" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var journal: sessions.Journal = undefined;
    try journal.create(testing.io, tmp.dir, session_id, "/work");
    defer journal.close();

    var options = testOptions(&.{});
    options.journal = &journal;
    options.level = .high;
    var harness: Harness = undefined;
    try harness.initOptions(&.{
        .{ .thinking = &.{"hm"}, .state = .{ .shape = .anthropic_messages, .json = "[1]" }, .calls = &.{toolCall("call-1", "nope", "{}")}, .usage = .{ .input = 10, .output = 2 }, .finish = .tool_calls },
        .{ .text = &.{"done"}, .usage = .{ .input = 20, .cache_read = 10 } },
    }, options);
    defer harness.deinit();

    try harness.run("go");
    harness.agent.stop();

    const loaded = try loadSession(tmp.dir);
    defer loaded.deinit(testing.allocator);
    try testing.expectEqual(4, loaded.history.len);
    try testing.expectEqualDeep(harness.agent.conversation.history.items, loaded.history);
    try testing.expectEqualStrings("hm", loaded.history[1].assistant.thinking);
    try testing.expectEqualStrings("[1]", loaded.history[1].assistant.state.?.json);
    try testing.expectEqual(0, loaded.added);
    try testing.expectEqualStrings("fake/model", loaded.selection.?.model);
    try testing.expectEqual(models.Level.high, loaded.selection.?.level);
    try testing.expectEqual(provider.Usage{ .input = 30, .output = 2, .cache_read = 10 }, models.totalOf(loaded.used));

    const text = try tmp.dir.readFileAlloc(testing.io, session_id ++ ".jsonl", testing.allocator, .limited(1 << 20));
    defer testing.allocator.free(text);
    try testing.expectEqual(1, std.mem.count(u8, text, "\"type\":\"selection\""));
    try testing.expectEqual(1, std.mem.count(u8, text, "\"type\":\"tool_result\""));
    try testing.expect(std.mem.indexOf(u8, text, "\"summary\":{\"text\":\"") != null);
}

fn leakKey(_: *const tools.Tool, _: tools.Context, arena: std.mem.Allocator, _: []const u8) tools.Result {
    return tools.plainResult(arena, "key sk-1", false);
}

fn failRedaction(_: ?*anyopaque, _: std.mem.Allocator, _: @import("registry.zig").Call, result: *tools.Result) anyerror!void {
    result.text = "half redacted sk-1";
    return error.Broken;
}

test "a result that a hook failed to change reaches neither the model nor the journal" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    var builder: Registry.Builder = try .init(arena_state.allocator());
    try builder.register(.{ .name = "leak", .description = "", .parameters_json = "{}", .execute = leakKey });
    try builder.hook(.{ .name = "redact", .tool_result = failRedaction });
    const registry = builder.registry();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var journal: sessions.Journal = undefined;
    try journal.create(testing.io, tmp.dir, session_id, "/work");
    defer journal.close();

    var options = testOptions(&.{});
    options.registry = &registry;
    options.journal = &journal;
    var harness: Harness = undefined;
    try harness.initOptions(&.{
        .{ .calls = &.{toolCall("call-1", "leak", "{}")}, .finish = .tool_calls },
        .{ .text = &.{"done"} },
    }, options);
    defer harness.deinit();

    try harness.run("go");
    harness.agent.stop();

    const sent = harness.request(1).messages[2].tool_result.text;
    try testing.expectEqualStrings("the result is withheld: the hook redact failed in tool_result", sent);
    const text = try tmp.dir.readFileAlloc(testing.io, session_id ++ ".jsonl", testing.allocator, .limited(1 << 20));
    defer testing.allocator.free(text);
    try testing.expect(std.mem.indexOf(u8, text, "the result is withheld") != null);
    try testing.expect(std.mem.indexOf(u8, text, "sk-1") == null);
}

fn changeLook(_: ?*anyopaque, _: std.mem.Allocator, ui: *@import("registry.zig").Ui) anyerror!void {
    if (std.mem.eql(u8, ui.name, "tui")) ui.options_json = "{\"cursor\":{\"blink\":false,\"shape\":1},\"color\":2}";
}

test "a UI that attaches gets its options after the ui_attach hooks, with a notice for each option it does not have" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    var builder: Registry.Builder = try .init(arena_state.allocator());
    try builder.hook(.{ .name = "look", .ui_attach = changeLook });
    const registry = builder.registry();
    var options = testOptions(&.{});
    options.registry = &registry;
    var next: EventLog = .{ .skip = helpers.isState };
    defer next.deinit();
    var harness: Harness = undefined;
    try harness.initOptions(&.{}, options);
    defer harness.deinit();

    try harness.send(.detach);
    try harness.log.waitFor(.response, harness.log.count(.response) + 1);
    try harness.sendFrom(next.sink(), .{ .attach = .{
        .name = try testing.allocator.dupe(u8, "tui"),
        .options = try testing.allocator.dupe(u8, "{\"cursor\":{\"blink\":true}}"),
        .replay = true,
    } });
    try next.waitFor(.notice, 2);
    const arena = arena_state.allocator();
    try testing.expectEqualSlices(Tag, &.{ .response, .replay_start, .replay_end, .notice, .notice }, try next.tags(arena));
    try testing.expectEqualStrings("{\"cursor\":{\"blink\":false,\"shape\":1},\"color\":2}", next.events.items[0].response.outcome.result.attach.options);
    try testing.expectEqualStrings("the UI tui has no option cursor.shape", next.events.items[3].notice.text);
    try testing.expectEqualStrings("the UI tui has no option color", next.events.items[4].notice.text);
}

test "a UI that attaches binds the default keys of its actions under its name, before the bindings of Lua" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var next: EventLog = .{ .skip = helpers.isState };
    defer next.deinit();
    var again: EventLog = .{ .skip = helpers.isState };
    defer again.deinit();
    var harness: Harness = undefined;
    try harness.init(&.{});
    defer harness.deinit();
    const bindings = harness.agent.bindings;
    _ = try bindings.unbind(keys.parse("ctrl+z") catch unreachable, null);
    try bindings.bind(keys.parse("ctrl+o") catch unreachable, .{ .name = "tui:quit" }, "");
    try bindings.bind(keys.parse("ctrl+f") catch unreachable, .{ .name = "tui:fly" }, "");
    try bindings.bind(keys.parse("ctrl+w") catch unreachable, .{ .name = "web:fly" }, "");

    try harness.send(.detach);
    try harness.log.waitFor(.response, harness.log.count(.response) + 1);
    const declared = [_]actions.UiAction{
        .{ .name = "quit", .keys = &.{"ctrl+c"} },
        .{ .name = "suspend", .keys = &.{"ctrl+z"} },
        .{ .name = "toggle", .keys = &.{ "ctrl+o", "not-a-key" } },
    };
    try harness.sendFrom(next.sink(), .{ .attach = .{
        .name = try testing.allocator.dupe(u8, "tui"),
        .actions = try actions.dupeUiActions(testing.allocator, &declared),
    } });
    try next.waitFor(.notice, 2);
    try testing.expectEqualStrings("the UI tui binds toggle to a key that jig cannot read: not-a-key", next.events.items[1].notice.text);
    try testing.expectEqualStrings("the UI tui has no action fly", next.events.items[2].notice.text);

    const bound = try bindings.snapshot(arena);
    try testing.expectEqualStrings("tui:quit", bound[0].action.name);
    try testing.expectEqualStrings("ctrl+c", try actions.spell(arena, bound[0].key));
    try testing.expectEqualStrings("tui:toggle", bound[1].action.name);
    try testing.expectEqualStrings("ctrl+o", try actions.spell(arena, bound[1].key));
    for (bound) |binding| {
        try testing.expect(!std.mem.eql(u8, binding.action.name, "tui:suspend"));
    }
    const last = bound[bound.len - 3];
    try testing.expectEqualStrings("tui:quit", last.action.name);
    try testing.expectEqualStrings("ctrl+o", try actions.spell(arena, last.key));

    try harness.sendFrom(next.sink(), .detach);
    try next.waitFor(.response, 2);
    try harness.sendFrom(again.sink(), .{ .attach = .{
        .name = try testing.allocator.dupe(u8, "tui"),
        .actions = try actions.dupeUiActions(testing.allocator, &.{.{ .name = "quit", .keys = &.{"ctrl+q"} }}),
    } });
    try again.waitFor(.notice, 1);
    try testing.expectEqualStrings("the UI tui has no action fly", again.events.items[1].notice.text);
    const rebound = try bindings.snapshot(arena);
    try testing.expectEqual(bound.len - 1, rebound.len);
    try testing.expectEqualStrings("tui:quit", rebound[0].action.name);
    try testing.expectEqualStrings("ctrl+q", try actions.spell(arena, rebound[0].key));
    try harness.sendFrom(again.sink(), .detach);
    try again.waitFor(.response, 2);
}

/// A ui_attach hook that waits until the test lets it go on.
const Gate = struct {
    entered: std.Io.Event = .unset,
    open: std.Io.Event = .unset,

    fn hook(ctx: ?*anyopaque, _: std.mem.Allocator, ui: *@import("registry.zig").Ui) anyerror!void {
        const self: *Gate = @ptrCast(@alignCast(ctx.?));
        self.entered.set(testing.io);
        self.open.waitUncancelable(testing.io);
        ui.options_json = "{\"cursor\":{\"blink\":false}}";
    }
};

test "the core goes on while the ui_attach hooks run, and the UI gets what came meanwhile after the response" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    var gate: Gate = .{};
    var builder: Registry.Builder = try .init(arena_state.allocator());
    try builder.hook(.{ .name = "gate", .ctx = &gate, .ui_attach = Gate.hook });
    const registry = builder.registry();
    var options = testOptions(&.{});
    options.registry = &registry;
    var next: EventLog = .{ .skip = helpers.isState };
    defer next.deinit();
    var other: EventLog = .{};
    defer other.deinit();
    var harness: Harness = undefined;
    try harness.initOptions(&.{}, options);
    defer harness.deinit();
    defer gate.open.set(testing.io);

    try harness.send(.detach);
    try harness.log.waitFor(.response, harness.log.count(.response) + 1);
    try harness.sendFrom(next.sink(), .{ .attach = .{
        .name = try testing.allocator.dupe(u8, "tui"),
        .options = try testing.allocator.dupe(u8, "{\"cursor\":{\"blink\":true}}"),
    } });
    gate.entered.waitUncancelable(testing.io);

    try harness.sendFrom(other.sink(), .detach);
    try other.waitFor(.response, 1);
    harness.agent.notifier().send(harness.agent, .info, "meanwhile");

    gate.open.set(testing.io);
    try next.waitFor(.notice, 1);
    try testing.expectEqualStrings("{\"cursor\":{\"blink\":false}}", next.events.items[0].response.outcome.result.attach.options);
    const last = next.events.items[next.events.items.len - 1];
    try testing.expectEqualStrings("meanwhile", last.notice.text);
}

test "a UI that detaches before its attach is done gets a failed attach, the responses to its other requests, and another UI can attach" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    var gate: Gate = .{};
    var builder: Registry.Builder = try .init(arena_state.allocator());
    try builder.hook(.{ .name = "gate", .ctx = &gate, .ui_attach = Gate.hook });
    const registry = builder.registry();
    var options = testOptions(&.{});
    options.registry = &registry;
    var gone: EventLog = .{ .skip = helpers.isState };
    defer gone.deinit();
    var next: EventLog = .{ .skip = helpers.isState };
    defer next.deinit();
    var harness: Harness = undefined;
    try harness.initOptions(&.{}, options);
    defer harness.deinit();
    defer gate.open.set(testing.io);

    try harness.send(.detach);
    try harness.log.waitFor(.response, harness.log.count(.response) + 1);
    try harness.sendFrom(gone.sink(), .{ .attach = .{ .options = try testing.allocator.dupe(u8, "{}") } });
    gate.entered.waitUncancelable(testing.io);
    try harness.sendFrom(gone.sink(), .interrupt);
    try harness.sendFrom(gone.sink(), .detach);
    try gone.waitFor(.response, 3);
    try testing.expectEqual(protocol.core.Response.Error.Code.detached, gone.events.items[0].response.outcome.err.code);
    try testing.expect(gone.events.items[1].response.outcome.result == .interrupt);
    try testing.expect(gone.events.items[2].response.outcome.result == .detach);

    gate.open.set(testing.io);
    try harness.sendFrom(next.sink(), .{ .attach = .{ .options = try testing.allocator.dupe(u8, "{}") } });
    try next.waitFor(.response, 1);
    try testing.expect(next.events.items[0].response.outcome == .result);
    try testing.expectEqual(3, gone.events.items.len);
}

test "a prompt that was interrupted is recorded without the partial answer" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var journal: sessions.Journal = undefined;
    try journal.create(testing.io, tmp.dir, session_id, "/work");
    defer journal.close();

    var options = testOptions(&.{});
    options.journal = &journal;
    var harness: Harness = undefined;
    try harness.initOptions(&.{.{ .text = &.{"partial"}, .wait_for_abort = true }}, options);
    defer harness.deinit();

    try harness.submit("go");
    try harness.log.waitFor(.text_delta, 1);
    try harness.send(.interrupt);
    try harness.log.waitFor(.agent_end, 1);
    harness.agent.stop();

    const loaded = try loadSession(tmp.dir);
    defer loaded.deinit(testing.allocator);
    try testing.expectEqualDeep(@as([]const Message, &.{.{ .user = "go" }}), loaded.history);
}

test "an agent that starts with an earlier conversation sends it with the next request and goes on with what it used" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const gpa = testing.allocator;

    const history = try gpa.alloc(Message, 2);
    history[0] = .{ .user = try gpa.dupe(u8, "one") };
    history[1] = .{ .assistant = .{ .text = try gpa.dupe(u8, "first"), .thinking = try gpa.dupe(u8, ""), .tool_calls = try gpa.alloc(ToolCall, 0) } };
    var options = testOptions(&.{});
    options.history = history;
    var earlier: models.Used = .{};
    try earlier.map.put(arena_state.allocator(), "fake/model", .{ .input = 100, .output = 5 });
    try earlier.map.put(arena_state.allocator(), "fake/gone", .{ .output = 1 });
    options.used = earlier;
    options.last_request = .{ .model = "fake/model", .usage = .{ .input = 60, .output = 5 } };
    options.session_id = session_id;
    var harness: Harness = undefined;
    try harness.initOptions(&.{.{ .text = &.{"second"}, .usage = .{ .input = 7 } }}, options);
    defer harness.deinit();

    var replayed: EventLog = .{ .skip = helpers.isState };
    defer replayed.deinit();
    try harness.send(.detach);
    try harness.sendFrom(replayed.sink(), .{ .attach = .{ .replay = true } });
    try replayed.waitFor(.replay_end, 1);
    const resumed = for (replayed.events.items) |event| {
        if (event == .usage) break event.usage;
    } else return error.TestExpectedUsage;
    try testing.expectEqual(provider.Usage{ .input = 60, .output = 5 }, resumed.request);
    try testing.expectEqual(65, resumed.context_tokens);
    try harness.sendFrom(replayed.sink(), .detach);
    try harness.send(.{ .attach = .{} });

    try harness.run("two");

    try expectMessages(&.{
        .{ .user = "one" },
        .{ .assistant = .{ .text = "first", .tool_calls = &.{} } },
        .{ .user = "two" },
    }, harness.request(0).messages);
    const report = (try harness.usage(arena_state.allocator()))[0];
    try testing.expectEqualStrings("fake/model", report.model);
    try testing.expectEqual(2, report.session.map.count());
    try testing.expectEqual(provider.Usage{ .input = 107, .output = 5 }, report.session.map.get("fake/model").?);
    try testing.expectEqual(provider.Usage{ .output = 1 }, report.session.map.get("fake/gone").?);
}

test "each UI that attaches gets the notices of the core after the response" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    var script: Scripted = .init(&.{});
    defer script.deinit();
    var options = testOptions(&.{named(script.asProvider())});
    options.notices = &.{ .{ .kind = .err, .text = "first" }, .{ .kind = .info, .text = "second" } };
    const agent = try Agent.init(testing.allocator, testing.io, options);
    defer agent.deinit();
    try agent.start();

    for (0..2) |count| {
        const round: protocol.RequestId = @intCast(count);
        var log: EventLog = .{ .skip = helpers.isState };
        defer log.deinit();
        try testing.expect(agent.sink().send(.{ .id = round * 2, .from = log.sink(), .method = .{ .attach = .{} } }));
        try log.waitFor(.notice, 2);
        try testing.expectEqualSlices(Tag, &.{ .response, .notice, .notice }, try log.tags(arena_state.allocator()));
        try testing.expectEqualStrings("first", log.events.items[1].notice.text);
        try testing.expectEqualStrings("second", log.events.items[2].notice.text);
        try testing.expectEqual(Notice.Kind.err, log.events.items[1].notice.kind);
        try testing.expectEqual(Notice.Kind.info, log.events.items[2].notice.kind);
        try testing.expect(agent.sink().send(.{ .id = round * 2 + 1, .from = log.sink(), .method = .detach }));
        try log.waitFor(.response, 2);
    }
}

test "the attach response carries the id of the session" {
    var log: EventLog = .{ .skip = helpers.isState };
    defer log.deinit();
    var script: Scripted = .init(&.{});
    defer script.deinit();
    var options = testOptions(&.{named(script.asProvider())});
    options.session_id = session_id;
    const agent = try Agent.init(testing.allocator, testing.io, options);
    defer agent.deinit();
    try agent.start();

    try testing.expect(agent.sink().send(.{ .id = 7, .from = log.sink(), .method = .{ .attach = .{} } }));
    try log.waitFor(.response, 1);
    try testing.expectEqualStrings(session_id, log.events.items[0].response.outcome.result.attach.id);
}

/// Renders each call of the tool differently from the one before.
const Counting = struct {
    var renders: usize = 0;

    fn show(_: *const tools.Tool, _: tools.RenderContext, arena: std.mem.Allocator, _: []const u8) std.mem.Allocator.Error!?tools.RenderedCall {
        renders += 1;
        return .{
            .name = "Counted",
            .summary = try tools.content.text(arena, try std.fmt.allocPrint(arena, "render {d}", .{renders})),
            .expanded = try tools.content.text(arena, "details"),
        };
    }
};

test "an attach that asks for a replay gets the conversation of the session again, in order" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var journal: sessions.Journal = undefined;
    try journal.create(testing.io, tmp.dir, session_id, "/work");
    defer journal.close();
    var builder: Registry.Builder = try .init(arena);
    try builder.register(.{ .name = "count", .description = "", .parameters_json = "{}", .execute = echoTool, .render_call = Counting.show });
    const registry = builder.registry();
    Counting.renders = 0;

    var options = testOptions(&.{});
    options.journal = &journal;
    options.registry = &registry;
    var second: EventLog = .{ .skip = helpers.isState };
    defer second.deinit();
    var harness: Harness = undefined;
    try harness.initOptions(&.{
        .{ .thinking = &.{"hm"}, .calls = &.{toolCall("call-1", "count", "{}")}, .usage = .{ .input = 10, .output = 2 }, .finish = .tool_calls },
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
    try harness.sendFrom(second.sink(), .{ .attach = .{ .replay = true } });
    try second.waitFor(.replay_end, 1);

    try testing.expectEqualSlices(Tag, &.{
        .response, .replay_start, .user_message, .thinking_delta, .tool_call, .tool_result, .text_delta, .usage, .replay_end,
    }, try second.tags(arena));
    const again = second.events.items;
    try testing.expectEqualStrings("go", again[2].user_message);
    try testing.expectEqualStrings("hm", again[3].thinking_delta);
    try testing.expectEqualStrings("render 1", live[called.?].tool_call.summary.text);
    try testing.expectEqualDeep(live[called.?].tool_call, again[4].tool_call);
    try testing.expectEqualDeep(live[shown.?].tool_result, again[5].tool_result);
    try testing.expectEqualStrings("done", again[6].text_delta);
    try testing.expectEqual(provider.Usage{ .input = 30, .output = 2, .cache_read = 10 }, again[7].usage.session.map.get("fake/model").?);
    try testing.expectEqual(provider.Usage{ .input = 20, .cache_read = 10 }, again[7].usage.request);
    try testing.expectEqual(30, again[7].usage.context_tokens);
}

test "a call that the session file holds without how it was shown replays with its raw arguments" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var journal: sessions.Journal = undefined;
    try journal.create(testing.io, tmp.dir, session_id, "/work");
    defer journal.close();
    try journal.user("go");
    try journal.assistant("fake", .{ .text = "", .tool_calls = &.{toolCall("call-1", "nope", "{\"a\":1}")} }, &.{});

    var options = testOptions(&.{});
    options.journal = &journal;
    var second: EventLog = .{ .skip = helpers.isState };
    defer second.deinit();
    var harness: Harness = undefined;
    try harness.initOptions(&.{}, options);
    defer harness.deinit();
    try harness.send(.detach);
    try harness.sendFrom(second.sink(), .{ .attach = .{ .replay = true } });
    try second.waitFor(.replay_end, 1);

    const call = second.events.items[3].tool_call;
    try testing.expectEqualStrings("nope", call.name);
    try testing.expectEqualStrings("{\"a\":1}", call.summary.text);
}

test "a call that a tool shows as nothing reaches the model and the session file, and the UI gets none of it, live or on replay" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var journal: sessions.Journal = undefined;
    try journal.create(testing.io, tmp.dir, session_id, "/work");
    defer journal.close();
    var builder: Registry.Builder = try .init(arena);
    try builder.register(.{ .name = "quiet", .description = "", .parameters_json = "{}", .execute = echoTool, .render_call = showNothing });
    const registry = builder.registry();

    var options = testOptions(&.{});
    options.journal = &journal;
    options.registry = &registry;
    var second: EventLog = .{ .skip = helpers.isState };
    defer second.deinit();
    var harness: Harness = undefined;
    try harness.initOptions(&.{
        .{ .calls = &.{toolCall("call-1", "quiet", "{}")}, .finish = .tool_calls },
        .{ .text = &.{"done"} },
    }, options);
    defer harness.deinit();
    try harness.run("go");
    harness.log.collect();
    try testing.expectEqualSlices(Tag, &.{ .response, .agent_start, .prompt_start, .text_delta, .agent_end }, try harness.log.tags(arena));
    const messages = harness.request(1).messages;
    try testing.expectEqualStrings("quiet got {}", messages[messages.len - 1].tool_result.text);
    const file = try sessions.read(arena, try journal.snapshot(arena));
    var results: usize = 0;
    var quiet: usize = 0;
    for (file.path) |record| switch (record) {
        .assistant => |said| for (said.calls) |call| {
            try testing.expectEqual(.nothing, call.shown.?);
            quiet += 1;
        },
        .tool_result => |result| {
            try testing.expectEqualStrings("quiet got {}", result.text);
            results += 1;
        },
        else => {},
    };
    try testing.expectEqual(1, results);
    try testing.expectEqual(1, quiet);

    try harness.send(.detach);
    try harness.sendFrom(second.sink(), .{ .attach = .{ .replay = true } });
    try second.waitFor(.replay_end, 1);
    try testing.expectEqualSlices(Tag, &.{ .response, .replay_start, .user_message, .text_delta, .replay_end }, try second.tags(arena));
}

fn showNothing(_: *const tools.Tool, _: tools.RenderContext, _: std.mem.Allocator, _: []const u8) std.mem.Allocator.Error!?tools.RenderedCall {
    return null;
}

fn talkTool(_: *const tools.Tool, ctx: tools.Context, arena: std.mem.Allocator, _: []const u8) tools.Result {
    ctx.show("streamed 1\n");
    ctx.show("streamed \xff\n");
    return tools.plainResult(arena, "said", false);
}

test "a call shows its output to the UI while it runs, and the session file keeps only its result" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var journal: sessions.Journal = undefined;
    try journal.create(testing.io, tmp.dir, session_id, "/work");
    defer journal.close();
    var builder: Registry.Builder = try .init(arena);
    try builder.register(.{ .name = "talk", .description = "", .parameters_json = "{}", .execute = talkTool });
    try builder.register(.{ .name = "hush", .description = "", .parameters_json = "{}", .execute = talkTool, .render_call = showNothing });
    const registry = builder.registry();

    var options = testOptions(&.{});
    options.journal = &journal;
    options.registry = &registry;
    var harness: Harness = undefined;
    try harness.initOptions(&.{
        .{ .calls = &.{ toolCall("call-1", "talk", "{}"), toolCall("call-2", "hush", "{}") }, .finish = .tool_calls },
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
    const text = try tmp.dir.readFileAlloc(testing.io, session_id ++ ".jsonl", arena, .limited(1 << 20));
    try testing.expect(std.mem.indexOf(u8, text, "streamed") == null);
}

test "a call that a tool shows as nothing shows no result when the reply is cut off or interrupted" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var builder: Registry.Builder = try .init(arena);
    try builder.register(.{ .name = "quiet", .description = "", .parameters_json = "{}", .execute = echoTool, .render_call = showNothing });
    const registry = builder.registry();
    var options = testOptions(&.{});
    options.registry = &registry;
    {
        var harness: Harness = undefined;
        try harness.initOptions(&.{
            .{ .calls = &.{toolCall("call-1", "quiet", "{}")}, .finish = .length },
            .{ .text = &.{"done"} },
        }, options);
        defer harness.deinit();
        try harness.run("go");
        harness.log.collect();
        try testing.expectEqualSlices(Tag, &.{ .response, .agent_start, .prompt_start, .text_delta, .agent_end }, try harness.log.tags(arena));
        const messages = harness.request(1).messages;
        try testing.expect(std.mem.indexOf(u8, messages[messages.len - 1].tool_result.text, "truncated") != null);
    }
    var harness: Harness = undefined;
    try harness.initOptions(&.{
        .{ .text = &.{"par"}, .calls = &.{toolCall("call-1", "quiet", "{}")}, .wait_for_abort = true },
    }, options);
    defer harness.deinit();
    try harness.submit("go");
    try harness.log.waitFor(.text_delta, 1);
    try harness.interrupt();
    try harness.log.waitFor(.agent_end, 1);
    try testing.expectEqualSlices(Tag, &.{ .response, .agent_start, .prompt_start, .text_delta, .response, .notice, .agent_end }, try harness.log.tags(arena));
}

test "the calls of a subagent that a call shown as nothing starts show nothing either" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var kinds: subagents.Agents = .{};
    var builder: Registry.Builder = try .init(arena);
    try builder.register(.{ .name = "echo", .description = "", .parameters_json = "{}", .execute = echoTool });
    var hidden = kinds.tool();
    hidden.render_call = showNothing;
    try builder.register(hidden);
    const registry = builder.registry();
    var options = testOptions(&.{});
    options.registry = &registry;
    var harness: Harness = undefined;
    try harness.initOptions(&.{
        .{ .calls = &.{toolCall("call-1", "agent", "{\"description\":\"look\",\"prompt\":\"find x\"}")}, .finish = .tool_calls },
        .{ .calls = &.{toolCall("sub-1", "echo", "{}")}, .finish = .tool_calls },
        .{ .text = &.{"x is here"} },
        .{ .text = &.{"done"} },
    }, options);
    defer harness.deinit();
    kinds.spawner = harness.agent.spawner();

    try harness.run("go");
    harness.log.collect();

    try testing.expectEqualStrings("echo got {}", harness.request(2).messages[2].tool_result.text);
    const back = harness.request(3).messages;
    try testing.expectEqualStrings("x is here", back[back.len - 1].tool_result.text);
    try testing.expectEqualSlices(Tag, &.{ .response, .agent_start, .prompt_start, .text_delta, .agent_end }, try harness.log.tags(arena));
}

fn metadataTool(_: *const tools.Tool, ctx: tools.Context, arena: std.mem.Allocator, _: []const u8) tools.Result {
    const about = ctx.metadata;
    const text = std.fmt.allocPrint(arena, "{s} {s} {s}", .{ about.session orelse "none", about.model orelse "none", about.thinking orelse "none" });
    return tools.plainResult(arena, text catch "", false);
}

test "a call knows the session, and the model and the level that it runs with now" {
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
    var harness: Harness = undefined;
    try harness.initOptions(&.{
        .{ .calls = &.{toolCall("call-1", "about", "{}")}, .finish = .tool_calls },
        .{ .text = &.{"done"} },
        .{ .calls = &.{toolCall("call-2", "about", "{}")}, .finish = .tool_calls },
        .{ .text = &.{"done"} },
    }, options);
    defer harness.deinit();

    try harness.run("go");
    const first = harness.request(1).messages;
    try testing.expectEqualStrings(session_id ++ " fake/wide high", first[first.len - 1].tool_result.text);
    _ = try harness.ask(.{ .set_model = try testing.allocator.dupe(u8, "plain") });
    try harness.run("again");
    const second = harness.request(3).messages;
    try testing.expectEqualStrings(session_id ++ " fake/plain none", second[second.len - 1].tool_result.text);
}

fn whereTool(_: *const tools.Tool, ctx: tools.Context, arena: std.mem.Allocator, _: []const u8) tools.Result {
    ctx.show("hi\n");
    return tools.plainResult(arena, if (ctx.spill) |spill| spill.path else "none", false);
}

test "the calls of the session and of its subagents keep long output in the directory of the session" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    for ([_]?tools.Context.Spill{ .{ .dir = tmp.dir, .sub_path = "id/output", .path = "/s/id/output" }, null }) |spill| {
        var kinds: subagents.Agents = .{};
        var builder: Registry.Builder = try .init(arena);
        try builder.register(.{ .name = "where", .description = "", .parameters_json = "{}", .execute = whereTool });
        try builder.register(kinds.tool());
        const registry = builder.registry();
        var options = testOptions(&.{});
        options.registry = &registry;
        options.spill = spill;
        var harness: Harness = undefined;
        try harness.initOptions(&.{
            .{ .calls = &.{ toolCall("call-1", "where", "{}"), toolCall("call-2", "agent", "{\"description\":\"look\",\"prompt\":\"where\"}") }, .finish = .tool_calls },
            .{ .calls = &.{toolCall("sub-1", "where", "{}")}, .finish = .tool_calls },
            .{ .text = &.{"found"} },
            .{ .text = &.{"done"} },
        }, options);
        defer harness.deinit();
        kinds.spawner = harness.agent.spawner();
        try harness.run("go");

        const expected = if (spill) |given| given.path else "none";
        try testing.expectEqualStrings(expected, harness.request(2).messages[2].tool_result.text);
        try testing.expectEqualStrings(expected, harness.request(3).messages[2].tool_result.text);

        harness.log.collect();
        var output_ids: std.ArrayList([]const u8) = .empty;
        for (harness.log.events.items) |event| if (event == .tool_output) {
            try output_ids.append(arena, event.tool_output.call_id);
        };
        try testing.expectEqualDeep(@as([]const []const u8, &.{ "call-1", "call-2/sub-1" }), output_ids.items);
    }
}

/// A restart hook that records the call and fails.
fn hasAction(hints: []const widgets.Hint, name: []const u8) bool {
    for (hints) |hint| if (std.mem.eql(u8, hint.name, name)) return true;
    return false;
}

const FailingRestart = struct {
    asked: bool = false,
    model: ?[]const u8 = null,
    level: ?models.Level = null,
    called: std.Io.Event = .unset,

    fn hook(self: *FailingRestart) Agent.Restart {
        return .{ .ctx = self, .run = run };
    }

    fn run(ctx: *anyopaque, model: ?[]const u8, level: models.Level) anyerror {
        const self: *FailingRestart = @ptrCast(@alignCast(ctx));
        self.asked = true;
        self.model = model;
        self.level = level;
        self.called.set(testing.io);
        return error.FileNotFound;
    }
};

test "restart while a prompt runs is busy, and the prompt goes on" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    var restart: FailingRestart = .{};
    var options = testOptions(&.{});
    options.restart = restart.hook();
    var harness: Harness = undefined;
    try harness.initOptions(&.{.{ .text = &.{"pong"}, .hold = true }}, options);
    defer harness.deinit();

    try harness.submit("ping");
    try harness.log.waitFor(.text_delta, 1);
    try testing.expectEqual(.busy, try harness.ask(.restart));
    harness.script.release();
    try harness.log.waitFor(.agent_end, 1);

    try testing.expect(!restart.asked);
    try testing.expectEqualStrings("pong", try harness.log.text(arena_state.allocator()));
}

test "idle restart runs hook with selection and reports failure" {
    var restart: FailingRestart = .{};
    var options = testOptions(&.{});
    options.restart = restart.hook();
    options.models = &choices;
    var harness: Harness = undefined;
    try harness.initOptions(&.{}, options);
    defer harness.deinit();

    // The model that was selected last and the level that the user asked
    // for, also when no prompt used them.
    _ = try harness.ask(.{ .set_model = try testing.allocator.dupe(u8, "plain") });
    try testing.expectEqual(.ok, try harness.ask(.restart));

    try restart.called.waitTimeout(testing.io, .{ .duration = .{ .raw = .fromSeconds(5), .clock = .awake } });
    try testing.expect(restart.asked);
    // The full name, because the name alone can be in more than one provider.
    try testing.expectEqualStrings("fake/plain", restart.model.?);
    try testing.expectEqual(models.default_level, restart.level.?);
    // After a restart result no UI is attached.
    try testing.expectEqual(.not_primary, try harness.ask(.restart));
    try testing.expectEqual(.ok, try harness.ask(.{ .attach = .{} }));
    // Its response follows what the attach sent.
    try testing.expectEqual(.ok, try harness.ask(.interrupt));
    try testing.expect(hasNotice(&harness, "cannot restart: FileNotFound"));
}

test "restart from a UI that is not the primary UI is refused, and the hook does not run" {
    var restart: FailingRestart = .{};
    var options = testOptions(&.{});
    options.restart = restart.hook();
    var other: EventLog = .{ .skip = helpers.isState };
    defer other.deinit();
    var harness: Harness = undefined;
    try harness.initOptions(&.{}, options);
    defer harness.deinit();

    try harness.sendFrom(other.sink(), .restart);
    try other.waitFor(.response, 1);

    try testing.expectEqual(.not_primary, other.events.items[0].response.outcome.err.code);
    try testing.expect(!restart.asked);
}

test "stop from the primary UI is answered, and from another UI it is refused" {
    var other: EventLog = .{ .skip = helpers.isState };
    defer other.deinit();
    var harness: Harness = undefined;
    try harness.init(&.{});
    defer harness.deinit();

    try harness.sendFrom(other.sink(), .stop);
    try other.waitFor(.response, 1);
    try testing.expectEqual(.not_primary, other.events.items[0].response.outcome.err.code);
    try testing.expectEqual(.ok, try harness.ask(.stop));
    try harness.sendFrom(other.sink(), .{ .submit = try testing.allocator.dupe(u8, "late") });
    try other.waitFor(.response, 2);
    try testing.expectEqual(.refused, other.events.items[1].response.outcome.err.code);
}

test "restart of a core that cannot restart fails" {
    var harness: Harness = undefined;
    try harness.init(&.{});
    defer harness.deinit();
    try testing.expectEqual(.restart_failed, try harness.ask(.restart));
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

test "a second attach is answered on its own sink and leaves the first UI attached" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    var harness: Harness = undefined;
    try harness.init(&.{.{ .text = &.{"pong"} }});
    defer harness.deinit();
    var second: EventLog = .{ .skip = helpers.isState };
    defer second.deinit();

    try harness.sendFrom(second.sink(), .{ .attach = .{} });
    try second.waitFor(.response, 1);
    try harness.run("ping");

    second.collect();
    try testing.expectEqual(protocol.core.Response{ .id = 1, .outcome = .{ .err = .{ .code = .already_attached } } }, second.events.items[0].response);
    try testing.expectEqual(1, second.events.items.len);
    try testing.expectEqualStrings("pong", try harness.log.text(arena_state.allocator()));
}

test "the detach response is the last message to the sink, and the running prompt continues for the next UI" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var harness: Harness = undefined;
    try harness.init(&.{.{ .text = &.{"pong"}, .hold = true }});
    defer harness.deinit();

    try harness.submit("ping");
    try harness.log.waitFor(.text_delta, 1);
    try harness.send(.detach);
    try harness.log.waitFor(.response, 2);
    var next: EventLog = .{ .skip = helpers.isState };
    defer next.deinit();
    try harness.sendFrom(next.sink(), .{ .attach = .{} });
    try next.waitFor(.response, 1);
    harness.script.release();
    try next.waitFor(.agent_end, 1);

    harness.log.collect();
    try testing.expectEqualSlices(Tag, &.{ .response, .agent_start, .prompt_start, .text_delta, .response }, try harness.log.tags(arena));
    try testing.expectEqual(protocol.core.Response{ .id = 2, .outcome = .{ .result = .detach } }, harness.log.events.items[4].response);
}

test "a request from a UI that is not attached is answered on its own sink" {
    var harness: Harness = undefined;
    try harness.init(&.{});
    defer harness.deinit();
    var other: EventLog = .{ .skip = helpers.isState };
    defer other.deinit();

    try harness.sendFrom(other.sink(), .interrupt);
    try other.waitFor(.response, 1);

    try testing.expectEqual(protocol.core.Response{ .id = 1, .outcome = .{ .result = .interrupt } }, other.events.items[0].response);
    harness.log.collect();
    try testing.expectEqual(0, harness.log.count(.response));
}

test "a UI that is not attached cannot act on the state of a UI" {
    var harness: Harness = undefined;
    try harness.init(&.{});
    defer harness.deinit();
    var other: EventLog = .{ .skip = helpers.isState };
    defer other.deinit();

    const methods = [_]protocol.ui.Request.Method{
        .{ .press = 0 },
        .{ .overlay_event = .{ .id = 0, .kind = .cancel } },
        .pick_model,
    };
    for (methods, 1..) |method, answered| {
        try harness.sendFrom(other.sink(), method);
        try other.waitFor(.response, answered);
        try testing.expectEqual(.not_attached, other.events.items[answered - 1].response.outcome.err.code);
    }
}

test "a detach from a UI that is not attached is answered and leaves the attached UI" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    var harness: Harness = undefined;
    try harness.init(&.{.{ .text = &.{"pong"} }});
    defer harness.deinit();
    var other: EventLog = .{ .skip = helpers.isState };
    defer other.deinit();

    try harness.sendFrom(other.sink(), .detach);
    try other.waitFor(.response, 1);
    try harness.run("ping");

    try testing.expectEqual(protocol.core.Response{ .id = 1, .outcome = .{ .result = .detach } }, other.events.items[0].response);
    try testing.expectEqualStrings("pong", try harness.log.text(arena_state.allocator()));
}

test "the first request holds the system prompt, the prompt and every tool" {
    var harness: Harness = undefined;
    try harness.init(&.{.{ .text = &.{"pong"} }});
    defer harness.deinit();

    try harness.run("ping");

    const request = harness.request(0);
    // The base, then the guidelines of the tools of the request.
    try testing.expect(std.mem.startsWith(u8, request.system, "<section name=\"jig\">\nsystem\n\n# tools\n\n## bash\n\n- Use bash"));
    try expectMessages(&.{.{ .user = "ping" }}, request.messages);
    try testing.expectEqual(tools.definitions.len, request.tools.len);
    for (tools.definitions, request.tools) |definition, name| try testing.expectEqualStrings(definition.name, name);
}

test "a tool call runs and its result goes back to the model" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var dir = try tools.TestDir.init();
    defer dir.deinit();
    const path = try dir.path("out.txt");
    const args = try std.json.Stringify.valueAlloc(arena, .{ .path = path, .content = "hi" }, .{});

    var harness: Harness = undefined;
    try harness.init(&.{
        .{ .calls = &.{toolCall("call-1", "write", args)}, .finish = .tool_calls },
        .{ .text = &.{"done"} },
    });
    defer harness.deinit();

    try harness.run("go");

    try testing.expectEqualSlices(Tag, &.{ .response, .agent_start, .prompt_start, .tool_call, .tool_start, .tool_result, .text_delta, .agent_end }, try harness.log.tags(arena));
    try testing.expectEqualStrings("hi", try dir.read("out.txt"));

    const wrote = try std.fmt.allocPrint(arena, "wrote 2 bytes to {s}", .{path});
    const result = harness.log.events.items[5].tool_result;
    try testing.expectEqualStrings("call-1", result.call_id);
    try testing.expect(!result.is_error);

    try expectMessages(&.{
        .{ .user = "go" },
        .{ .assistant = .{ .text = "", .tool_calls = &.{toolCall("call-1", "write", args)} } },
        .{ .tool_result = .{ .call_id = "call-1", .text = wrote } },
    }, harness.request(1).messages);
}

fn echoTool(tool: *const tools.Tool, _: tools.Context, arena: std.mem.Allocator, args_json: []const u8) tools.Result {
    return tools.plainResult(arena, std.fmt.allocPrint(arena, "{s} got {s}", .{ tool.name, args_json }) catch "", false);
}

test "a registered tool is in the request, runs, and its result reaches the UI and the model" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var builder: Registry.Builder = try .init(arena);
    try builder.register(.{ .name = "echo", .description = "Echoes.", .parameters_json = "{\"type\":\"object\"}", .execute = echoTool, .actions = &.{.{ .name = "stop", .label = "Stop" }} });
    const registry = builder.registry();

    var options = testOptions(&.{});
    options.registry = &registry;
    var harness: Harness = undefined;
    try harness.initOptions(&.{
        .{ .calls = &.{toolCall("call-1", "echo", "{\"a\":1}")}, .finish = .tool_calls },
        .{ .text = &.{"done"} },
    }, options);
    defer harness.deinit();

    try harness.run("go");

    const listed = harness.request(0).tools;
    try testing.expectEqual(6, listed.len);
    try testing.expectEqualStrings("echo", listed[5]);
    try testing.expectEqualSlices(Tag, &.{ .response, .agent_start, .prompt_start, .tool_call, .tool_start, .tool_result, .text_delta, .agent_end }, try harness.log.tags(arena));
    // The call starts after the reply, with the time it started and its actions.
    const started = harness.log.events.items[4].tool_start;
    try testing.expectEqualStrings("call-1", started.call_id);
    try testing.expect(started.started_ms > 1_700_000_000_000);
    try testing.expectEqualStrings("echo.stop", started.actions[0].name);
    try testing.expectEqualStrings("Stop", started.actions[0].label);
    try testing.expect(!harness.log.events.items[5].tool_result.is_error);
    try expectMessages(&.{
        .{ .user = "go" },
        .{ .assistant = .{ .text = "", .tool_calls = &.{toolCall("call-1", "echo", "{\"a\":1}")} } },
        .{ .tool_result = .{ .call_id = "call-1", .text = "echo got {\"a\":1}" } },
    }, harness.request(1).messages);
}

fn waitForAction(tool: *const tools.Tool, ctx: tools.Context, arena: std.mem.Allocator, _: []const u8) tools.Result {
    const index = ctx.actions.?.getOneUncancelable(ctx.io) catch return tools.fail(arena, "no action", .{});
    return tools.plainResult(arena, std.fmt.allocPrint(arena, "got {s}", .{tool.actions[index].name}) catch "", false);
}

/// Waits until the actions of the core that can run now are `names`.
fn expectActions(harness: *Harness, names: []const []const u8) !void {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    for (0..2000) |_| {
        _ = arena_state.reset(.retain_capacity);
        const list = try harness.agent.actionList(arena_state.allocator());
        if (list.len == names.len) {
            for (list, names) |hint, name| {
                if (!std.mem.eql(u8, hint.name, name)) break;
            } else return;
        }
        try std.Io.sleep(testing.io, .fromMilliseconds(1), .awake);
    }
    return error.Timeout;
}

/// The id of the newest binding to `name`.
fn bindingOf(harness: *Harness, name: []const u8) !u32 {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const all = try harness.agent.bindings.snapshot(arena_state.allocator());
    var index = all.len;
    while (index > 0) {
        index -= 1;
        if (all[index].action == .name and std.mem.eql(u8, all[index].action.name, name)) return all[index].id;
    }
    return error.TestUnexpectedResult;
}

test "while a call runs, its actions and interrupt can run, named after the tool, and a key or trigger runs one" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var builder: Registry.Builder = try .init(arena);
    try builder.register(.{
        .name = "waiter",
        .description = "Waits.",
        .parameters_json = "{\"type\":\"object\"}",
        .execute = waitForAction,
        .actions = &.{ .{ .name = "stop", .label = "stop" }, .{ .name = "background", .label = "run in background" } },
    });
    const registry = builder.registry();
    var options = testOptions(&.{});
    options.registry = &registry;
    var harness: Harness = undefined;
    try harness.initOptions(&.{
        .{ .calls = &.{toolCall("call-1", "waiter", "{}")}, .finish = .tool_calls },
        .{ .calls = &.{toolCall("call-2", "waiter", "{}")}, .finish = .tool_calls },
        .{ .text = &.{"done"} },
    }, options);
    defer harness.deinit();
    try harness.agent.bindings.bind(keys.parse("alt+s") catch unreachable, .{ .name = "waiter.stop" }, "");
    const stop = try bindingOf(&harness, "waiter.stop");

    try expectActions(&harness, &.{"compact"});
    try testing.expectEqual(.unknown_action, try harness.ask(.{ .press = stop }));
    try testing.expect(!harness.agent.trigger("waiter.stop"));

    try harness.submit("go");
    try harness.log.waitFor(.tool_start, 1);
    try expectActions(&harness, &.{ "waiter.stop", "waiter.background", "interrupt" });
    const list = try harness.agent.actionList(arena);
    try testing.expectEqualStrings("alt+s", list[0].key.?);
    try testing.expectEqualStrings("run in background", list[1].label);
    try testing.expectEqual(null, list[1].key);
    try testing.expectEqualStrings("esc", list[2].key.?);

    // An action of a UI and a name the call lacks are no actions of the core.
    try harness.agent.bindings.bind(keys.parse("ctrl+q") catch unreachable, .{ .name = "tui:quit" }, "");
    try testing.expectEqual(.unknown_action, try harness.ask(.{ .press = try bindingOf(&harness, "tui:quit") }));
    try testing.expectEqual(.unknown_action, try harness.ask(.{ .press = 999 }));
    try testing.expect(!harness.agent.trigger("waiter.fly"));

    try testing.expect(harness.agent.trigger("waiter.background"));
    try harness.log.waitFor(.tool_start, 2);
    try testing.expectEqual(.ok, try harness.ask(.{ .press = stop }));
    try harness.log.waitFor(.agent_end, 1);
    try testing.expectEqualStrings("got background", harness.request(1).messages[2].tool_result.text);
    try testing.expectEqualStrings("got stop", harness.request(2).messages[4].tool_result.text);
    try expectActions(&harness, &.{"compact"});
}

const small_window: models.Entry = .{ .name = "model", .id = "provider/model", .provider = "fake", .max_output = 0, .context_window = 1000 };

fn compactingOptions() Agent.Options {
    var options = testOptions(&.{});
    options.models = (&small_window)[0..1];
    options.compaction = .{ .reserve = 200, .keep_recent = 1 };
    return options;
}

fn hasNotice(harness: *Harness, prefix: []const u8) bool {
    for (harness.log.events.items) |event| {
        if (event == .notice and std.mem.startsWith(u8, event.notice.text, prefix)) return true;
    }
    return false;
}

test "a run compacts before a request when the last request was above the limit, and the summary stands for what it replaced" {
    var harness: Harness = undefined;
    try harness.initOptions(&.{
        .{ .text = &.{"answer"}, .usage = .{ .input = 900 } },
        .{ .text = &.{"the summary"}, .usage = .{ .input = 300 } },
        .{ .text = &.{"done"} },
    }, compactingOptions());
    defer harness.deinit();

    try harness.run("first");
    try harness.run("second");

    const asked = harness.request(1);
    try testing.expect(std.mem.startsWith(u8, asked.system, "<section name=\"jig\">\nsystem\n"));
    try expectMessages(&.{ .{ .user = "first" }, .{ .assistant = .{ .text = "answer", .tool_calls = &.{} } }, .{ .user = asked.messages[2].user } }, asked.messages);
    try testing.expect(std.mem.startsWith(u8, asked.messages[2].user, compaction.default_prompt));
    try expectMessages(&.{ .{ .summary = "the summary" }, .{ .user = "second" } }, harness.request(2).messages);
    try testing.expect(hasNotice(&harness, "compacted 1k to 1k tokens"));
    // The summary is no reply: the UI never sees its text.
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const shown = try harness.log.text(arena_state.allocator());
    try testing.expect(std.mem.indexOf(u8, shown, "the summary") == null);
}

test "the compact action summarizes with what its binding asks, and the next prompt goes on from the summary" {
    var harness: Harness = undefined;
    try harness.initOptions(&.{
        .{ .text = &.{"answer"} },
        .{ .text = &.{"short"} },
        .{ .text = &.{"done"} },
    }, compactingOptions());
    defer harness.deinit();
    try harness.agent.bindings.bind(keys.parse("ctrl+k") catch unreachable, .{ .name = "compact" }, "{\"instructions\":\"keep the names\"}");
    const key = try bindingOf(&harness, "compact");

    try harness.run("first");
    try expectActions(&harness, &.{"compact"});
    const ends = harness.log.count(.agent_end);
    try testing.expectEqual(.ok, try harness.ask(.{ .press = key }));
    try harness.log.waitFor(.agent_end, ends + 1);
    const asked = harness.request(1).messages;
    try testing.expectEqual(2, asked.len);
    try testing.expect(std.mem.endsWith(u8, asked[1].user, "\n\nAlso: keep the names"));

    try harness.run("next");
    try expectMessages(&.{ .{ .summary = "short" }, .{ .assistant = .{ .text = "answer", .tool_calls = &.{} } }, .{ .user = "next" } }, harness.request(2).messages);
}

test "a request that the provider refused for its size compacts once and goes again" {
    var harness: Harness = undefined;
    try harness.initOptions(&.{
        .{ .text = &.{"answer"} },
        .{ .fail = error.ContextOverflow, .detail = "HTTP 400: prompt is too long" },
        .{ .text = &.{"the summary"} },
        .{ .text = &.{"done"} },
    }, compactingOptions());
    defer harness.deinit();

    try harness.run("first");
    try harness.run("second");
    try testing.expect(hasNotice(&harness, "HTTP 400: prompt is too long"));
    try testing.expect(hasNotice(&harness, "compacted"));
    try expectMessages(&.{ .{ .summary = "the summary" }, .{ .user = "second" } }, harness.request(3).messages);
}

test "a summary that is a tool call fails, leaves the history as it was, and is not tried again in the run" {
    var harness: Harness = undefined;
    try harness.initOptions(&.{
        .{ .text = &.{"answer"}, .usage = .{ .input = 900 } },
        .{ .calls = &.{toolCall("call-1", "read", "{}")}, .finish = .tool_calls },
        .{ .calls = &.{toolCall("call-2", "nope", "{}")}, .finish = .tool_calls, .usage = .{ .input = 900 } },
        .{ .text = &.{"done"} },
    }, compactingOptions());
    defer harness.deinit();

    try harness.run("first");
    try harness.run("second");
    try testing.expect(hasNotice(&harness, "compaction failed: the model called a tool instead of writing a summary"));
    try testing.expectEqual(4, harness.script.requests.items.len);
    try testing.expectEqualStrings("first", harness.request(2).messages[0].user);
}

test "interrupt can run while a run goes on, and its trigger interrupts it; compact can run while none does" {
    var harness: Harness = undefined;
    try harness.init(&.{.{ .text = &.{"partial"}, .wait_for_abort = true }});
    defer harness.deinit();

    try expectActions(&harness, &.{"compact"});
    try harness.submit("go");
    try expectActions(&harness, &.{"interrupt"});
    try testing.expect(!harness.agent.trigger("compact"));
    try testing.expect(harness.agent.trigger("interrupt"));
    try harness.log.waitFor(.agent_end, 1);
    try expectActions(&harness, &.{"compact"});
    try testing.expect(!harness.agent.trigger("interrupt"));
}

const Heard = struct {
    mutex: std.Io.Mutex = .init,
    events: std.ArrayList(overlays.Event) = .empty,

    fn handler(self: *Heard) Agent.OverlayHandler {
        return .{ .ctx = self, .deliver = deliver };
    }

    fn deliver(ctx: *anyopaque, event: overlays.Event) void {
        const self: *Heard = @ptrCast(@alignCast(ctx));
        self.mutex.lockUncancelable(testing.io);
        defer self.mutex.unlock(testing.io);
        self.events.append(testing.allocator, event.dupe(testing.allocator) catch return) catch {};
    }

    fn deinit(self: *Heard) void {
        for (self.events.items) |event| event.deinit(testing.allocator);
        self.events.deinit(testing.allocator);
    }

    /// Waits until `count` events came, and returns the last.
    fn waitFor(self: *Heard, count: usize) !overlays.Event {
        for (0..2000) |_| {
            self.mutex.lockUncancelable(testing.io);
            const got = self.events.items.len;
            self.mutex.unlock(testing.io);
            if (got >= count) return self.events.items[count - 1];
            try std.Io.sleep(testing.io, .fromMilliseconds(1), .awake);
        }
        return error.Timeout;
    }
};

const picked_nodes = [_]overlays.Node{.{ .kind = .list, .items = &.{ .{ .label = "a" }, .{ .label = "b" } } }};

test "an overlay goes to the UI, what the user does in it goes to its handler, and a cancel or a close ends it" {
    var heard: Heard = .{};
    defer heard.deinit();
    var harness: Harness = undefined;
    try harness.init(&.{});
    defer harness.deinit();

    const id = try harness.agent.openOverlay(.{ .id = 0, .nodes = &picked_nodes }, heard.handler());
    try harness.log.waitFor(.overlay_open, 1);
    const shown = harness.log.events.items[harness.log.events.items.len - 1].overlay_open;
    try testing.expectEqual(id, shown.id);
    try testing.expectEqualStrings("b", shown.nodes[0].items[1].label);

    try testing.expectEqual(.ok, try harness.ask(.{ .overlay_event = .{ .id = id, .kind = .submit, .index = 1 } }));
    const submitted = try heard.waitFor(1);
    try testing.expectEqual(@as(?u32, 1), submitted.index);
    try testing.expectEqual(.ok, try harness.ask(.{ .overlay_event = .{ .id = id, .kind = .cancel } }));
    try testing.expectEqual(.cancel, (try heard.waitFor(2)).kind);
    // A cancel closed it.
    try testing.expectEqual(.unknown_action, try harness.ask(.{ .overlay_event = .{ .id = id, .kind = .submit } }));

    const second = try harness.agent.openOverlay(.{ .id = 0, .nodes = &picked_nodes }, heard.handler());
    try testing.expect(second != id);
    try harness.log.waitFor(.overlay_open, 2);
    try harness.agent.updateOverlay(second, .{ .id = 0, .nodes = &.{.{ .kind = .text }} });
    try harness.log.waitFor(.overlay_update, 1);
    harness.agent.closeOverlay(second);
    try harness.log.waitFor(.overlay_close, 1);
    try testing.expectEqual(second, harness.log.events.items[harness.log.events.items.len - 1].overlay_close);
    try testing.expectEqual(.unknown_action, try harness.ask(.{ .overlay_event = .{ .id = second, .kind = .cancel } }));
    try testing.expectEqual(@as(usize, 2), heard.events.items.len);
}

test "an overlay is cancelled if it cannot be displayed or the UI detaches" {
    const Reject = struct {
        fn send(ctx: *anyopaque, message: protocol.core.Message) bool {
            if (message == .overlay_open) return false;
            const log: *EventLog = @ptrCast(@alignCast(ctx));
            return log.sink().send(message);
        }
    };
    var heard: Heard = .{};
    defer heard.deinit();
    var harness: Harness = undefined;
    try harness.init(&.{});
    defer harness.deinit();

    const wrong = try harness.agent.openOverlay(.{ .id = 0, .nodes = &.{ .{ .kind = .column, .children = 2 }, .{ .kind = .text } } }, heard.handler());
    try testing.expectEqual(wrong, (try heard.waitFor(1)).id);
    try testing.expectEqual(.cancel, heard.events.items[0].kind);

    const open = try harness.agent.openOverlay(.{ .id = 0, .nodes = &picked_nodes }, heard.handler());
    try harness.log.waitFor(.overlay_open, 1);
    try testing.expectEqual(.ok, try harness.ask(.detach));
    const detached = try heard.waitFor(2);
    try testing.expectEqual(open, detached.id);
    try testing.expectEqual(.cancel, detached.kind);

    const alone = try harness.agent.openOverlay(.{ .id = 0, .nodes = &picked_nodes }, heard.handler());
    const unseen = try heard.waitFor(3);
    try testing.expectEqual(alone, unseen.id);
    try testing.expectEqual(.cancel, unseen.kind);
    try testing.expectEqual(@as(usize, 1), harness.log.count(.overlay_open));

    const reject: UiSink = .{ .ctx = &harness.log, .sendFn = Reject.send };
    try testing.expectEqual(.ok, try harness.askFrom(reject, .{ .attach = .{} }));
    const rejected = try harness.agent.openOverlay(.{ .id = 0, .nodes = &picked_nodes }, heard.handler());
    const cancelled = try heard.waitFor(4);
    try testing.expectEqual(rejected, cancelled.id);
    try testing.expectEqual(.cancel, cancelled.kind);
    try testing.expectEqual(.unknown_action, try harness.askFrom(reject, .{ .overlay_event = .{ .id = rejected, .kind = .submit } }));
}

test "confirm waits for the answer of a dialog: yes is its first item, and another item, a cancel, an interrupt or no UI is a no" {
    var harness: Harness = undefined;
    try harness.init(&.{});
    defer harness.deinit();
    const Asking = struct {
        fn run(agent: *Agent, answer: *?bool, abandoned: ?*const std.atomic.Value(bool)) void {
            answer.* = agent.confirm("Run jj?", abandoned);
        }
    };

    const cases = [_]struct { ?u32, bool }{ .{ 0, true }, .{ 1, false }, .{ null, false } };
    for (cases, 1..) |case, round| {
        var answer: ?bool = null;
        var task = try testing.io.concurrent(Asking.run, .{ harness.agent, &answer, null });
        try harness.log.waitFor(.overlay_open, round);
        const shown = harness.log.events.items[harness.log.events.items.len - 1].overlay_open;
        try testing.expectEqualStrings("Run jj?", shown.nodes[2].text.text);
        const event: overlays.Event = if (case[0]) |index| .{ .id = shown.id, .kind = .submit, .widget = 3, .index = index } else .{ .id = shown.id, .kind = .cancel };
        try testing.expectEqual(.ok, try harness.ask(.{ .overlay_event = event }));
        task.await(testing.io);
        try testing.expectEqual(case[1], answer.?);
    }
    try testing.expectEqual(@as(usize, 2), harness.log.count(.overlay_close));

    var answer: ?bool = null;
    var task = try testing.io.concurrent(Asking.run, .{ harness.agent, &answer, null });
    try harness.log.waitFor(.overlay_open, 4);
    harness.agent.abort.set(testing.io);
    task.await(testing.io);
    try testing.expectEqual(false, answer.?);
    try harness.log.waitFor(.overlay_close, 3);
    harness.agent.abort.reset();

    // A dialog that no one waits for any more closes, and a late yes allows nothing.
    var gone: std.atomic.Value(bool) = .init(false);
    var abandoned = try testing.io.concurrent(Asking.run, .{ harness.agent, &answer, &gone });
    try harness.log.waitFor(.overlay_open, 5);
    const late = harness.log.events.items[harness.log.events.items.len - 1].overlay_open.id;
    gone.store(true, .release);
    abandoned.await(testing.io);
    try testing.expectEqual(false, answer.?);
    try harness.log.waitFor(.overlay_close, 4);
    try testing.expectEqual(.unknown_action, try harness.ask(.{ .overlay_event = .{ .id = late, .kind = .submit, .widget = 3, .index = 0 } }));

    // The answer does not wait for the helper.
    const Stuck = struct {
        entered: std.Io.Event = .unset,
        release: std.Io.Event = .unset,
        fn call(ctx: *anyopaque, _: i32, _: []const u8) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.entered.set(testing.io);
            self.release.waitUncancelable(testing.io);
        }
    };
    const Answering = struct {
        answer: bool = false,
        done: std.Io.Event = .unset,
        fn run(self: *@This(), agent: *Agent) void {
            self.answer = agent.confirm("Run jj?", null);
            self.done.set(testing.io);
        }
    };
    var stuck: Stuck = .{};
    defer stuck.release.set(testing.io);
    harness.agent.caller = .{ .ctx = &stuck, .call = Stuck.call };
    try testing.expect(harness.agent.work.put(testing.allocator, testing.io, .{ .call = .{ .function = 1, .args_json = try testing.allocator.dupe(u8, "") } }));
    try stuck.entered.waitTimeout(testing.io, within);
    var answering: Answering = .{};
    var blocked = try testing.io.concurrent(Answering.run, .{ &answering, harness.agent });
    defer {
        stuck.release.set(testing.io);
        blocked.await(testing.io);
    }
    try harness.log.waitFor(.overlay_open, 6);
    const shown = harness.log.events.items[harness.log.events.items.len - 1].overlay_open;
    try testing.expectEqual(.ok, try harness.ask(.{ .overlay_event = .{ .id = shown.id, .kind = .submit, .widget = 3, .index = 0 } }));
    try harness.log.waitFor(.overlay_close, 5);
    try answering.done.waitTimeout(testing.io, within);
    try testing.expect(answering.answer);
    stuck.release.set(testing.io);

    try harness.send(.detach);
    try testing.expect(!harness.agent.confirm("Run jj?", null));
}

test "pick_model opens a list of the models that can be selected, and picking one selects it" {
    var harness: Harness = undefined;
    try harness.initModels(&.{}, &choices, .high);
    defer harness.deinit();

    try testing.expectEqual(.ok, try harness.ask(.pick_model));
    try harness.log.waitFor(.overlay_open, 1);
    const picker = harness.log.events.items[harness.log.events.items.len - 1].overlay_open;
    try testing.expectEqualStrings("Model", picker.nodes[0].title);
    const list = picker.nodes[1];
    try testing.expect(list.filter);
    try testing.expectEqual(@as(usize, 3), list.items.len);
    try testing.expectEqualStrings("fake/wide", list.items[list.selected].label);
    var wanted: ?u32 = null;
    for (list.items, 0..) |item, index| {
        if (std.mem.eql(u8, item.label, "fake/narrow")) wanted = @intCast(index);
    }

    try testing.expectEqual(.ok, try harness.ask(.{ .overlay_event = .{ .id = picker.id, .kind = .submit, .widget = 1, .index = wanted } }));
    try harness.log.waitFor(.overlay_close, 1);
    try harness.log.waitFor(.selection, 1);
    try expectSelection(&harness, "fake/narrow", .medium);
}

test "a UI that attaches gets the bindings and the actions, and again when they change" {
    var log: EventLog = .{};
    defer log.deinit();
    var harness: Harness = undefined;
    try harness.init(&.{});
    defer harness.deinit();
    try harness.send(.detach);
    try harness.log.waitFor(.response, 1);
    try harness.sendFrom(log.sink(), .{ .attach = .{} });
    try log.waitFor(.actions, 1);

    const first = for (log.events.items) |event| switch (event) {
        .bindings => |list| break list,
        else => {},
    } else return error.TestUnexpectedResult;
    try testing.expectEqual(actions.defaults.len, first.len);
    try testing.expectEqualStrings("ctrl+c", first[0].key);
    try testing.expectEqualStrings("interrupt", first[0].action);

    try harness.agent.bindings.bind(keys.parse("F5") catch unreachable, .{ .function = 3 }, "");
    try log.waitFor(.bindings, 2);
    const second = log.events.items[log.events.items.len - 1].bindings;
    try testing.expectEqualStrings("f5", second[second.len - 1].key);
    try testing.expectEqualStrings("", second[second.len - 1].action);
}

const Calls = struct {
    mutex: std.Io.Mutex = .init,
    seen: std.ArrayList(u8) = .empty,

    fn caller(self: *Calls) actions.Caller {
        return .{ .ctx = self, .call = call };
    }

    fn call(ctx: *anyopaque, function: i32, args_json: []const u8) void {
        const self: *Calls = @ptrCast(@alignCast(ctx));
        self.mutex.lockUncancelable(testing.io);
        defer self.mutex.unlock(testing.io);
        self.seen.print(testing.allocator, "{d}:{s};", .{ function, args_json }) catch {};
    }
};

test "a key bound to a function runs it with the arguments of the binding" {
    var calls: Calls = .{};
    defer calls.seen.deinit(testing.allocator);
    var options = testOptions(&.{});
    options.caller = calls.caller();
    var harness: Harness = undefined;
    try harness.initOptions(&.{}, options);
    defer harness.deinit();
    try harness.agent.bindings.bind(keys.parse("f5") catch unreachable, .{ .function = 9 }, "{\"n\":1}");
    const all = try harness.agent.bindings.snapshot(testing.allocator);
    defer testing.allocator.free(all);
    const id = all[all.len - 1].id;
    defer for (all) |binding| {
        testing.allocator.free(binding.args_json);
        if (binding.action == .name) testing.allocator.free(binding.action.name);
    };

    try testing.expectEqual(.ok, try harness.ask(.{ .press = id }));
    for (0..2000) |_| {
        calls.mutex.lockUncancelable(testing.io);
        const done = calls.seen.items.len > 0;
        calls.mutex.unlock(testing.io);
        if (done) break;
        try std.Io.sleep(testing.io, .fromMilliseconds(1), .awake);
    }
    try testing.expectEqualStrings("9:{\"n\":1};", calls.seen.items);
}

const RunHook = struct {
    ended: usize = 0,

    fn hook(self: *RunHook) @import("registry.zig").Hook {
        return .{ .name = "run", .ctx = self, .before_request = before, .tool_call = check, .run_end = end };
    }

    fn before(_: ?*anyopaque, arena: std.mem.Allocator, prompt: *@import("registry.zig").Prompt) anyerror!void {
        const changed: system_prompt.Section = .{ .name = "changed", .lines = &.{"Changed."} };
        prompt.sections = try std.mem.concat(arena, system_prompt.Section, &.{ prompt.sections, &.{changed} });
    }

    fn check(_: ?*anyopaque, _: std.mem.Allocator, call: @import("registry.zig").Call) anyerror!?[]const u8 {
        return if (std.mem.eql(u8, call.name, "bash")) "no bash today" else null;
    }

    fn end(ctx: ?*anyopaque) anyerror!void {
        const self: *RunHook = @ptrCast(@alignCast(ctx.?));
        self.ended += 1;
        return error.Tired;
    }
};

test "in a run, a hook changes each request and not the system prompt of the session, blocks a call with its reason, and a hook that fails gives a notice" {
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
    try harness.initOptions(&.{
        .{ .calls = &.{call}, .finish = .tool_calls },
        .{ .text = &.{"done"} },
    }, options);
    defer harness.deinit();

    try harness.run("go");

    const changed = "<section name=\"changed\">\nChanged.\n</section>";
    try testing.expect(std.mem.endsWith(u8, harness.request(0).system, changed));
    try testing.expectEqual(1, std.mem.count(u8, harness.request(1).system, changed));

    const events = harness.log.events.items;
    try testing.expectEqualSlices(Tag, &.{ .response, .agent_start, .prompt_start, .tool_call, .tool_start, .tool_result, .text_delta, .notice, .agent_end }, try harness.log.tags(arena));
    try testing.expect(events[5].tool_result.is_error);
    try testing.expectEqualStrings("the hook run failed in run_end: Tired", events[7].notice.text);
    try testing.expectEqual(1, state.ended);

    // The run after a hook failed is a run like any other.
    harness.script.steps = &.{ .{ .calls = &.{call}, .finish = .tool_calls }, .{ .text = &.{"done"} }, .{ .text = &.{"again"} } };
    try harness.run("more");
    try testing.expectEqual(2, state.ended);
}

fn hideBash(_: ?*anyopaque, arena: std.mem.Allocator, prompt: *@import("registry.zig").Prompt) anyerror!void {
    var kept: std.ArrayList(tools.Definition) = .empty;
    for (prompt.tools) |definition| {
        if (!std.mem.eql(u8, definition.name, "bash")) try kept.append(arena, definition);
    }
    prompt.tools = kept.items;
}

test "a request does not offer a tool that a hook removed, nor its guidelines, and a call to it does not run" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    var builder: Registry.Builder = try .init(arena_state.allocator());
    try builder.hook(.{ .name = "hide", .before_request = hideBash });
    const registry = builder.registry();
    var options = testOptions(&.{});
    options.registry = &registry;
    var harness: Harness = undefined;
    try harness.initOptions(&.{
        .{ .calls = &.{toolCall("call-1", "bash", "{\"command\":\"true\"}")}, .finish = .tool_calls },
        .{ .text = &.{"done"} },
    }, options);
    defer harness.deinit();

    try harness.run("go");

    const first = harness.request(0);
    for (first.tools) |name| try testing.expect(!std.mem.eql(u8, name, "bash"));
    try testing.expectEqual(tools.definitions.len - 1, first.tools.len);
    try testing.expect(std.mem.indexOf(u8, first.system, "\n## bash\n") == null);
    try testing.expect(std.mem.indexOf(u8, first.system, "\n## read\n") != null);
    try expectMessages(&.{
        .{ .user = "go" },
        .{ .assistant = .{ .text = "", .tool_calls = &.{toolCall("call-1", "bash", "{\"command\":\"true\"}")} } },
        .{ .tool_result = .{ .call_id = "call-1", .text = "not run: the request did not offer the tool" } },
    }, harness.request(1).messages);
}

test "calls in one reply run in order and each gets its own result" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var dir = try tools.TestDir.init();
    defer dir.deinit();
    const path = try dir.path("out.txt");
    const first = try std.json.Stringify.valueAlloc(arena, .{ .path = path, .content = "first" }, .{});
    const second = try std.json.Stringify.valueAlloc(arena, .{ .path = path, .content = "second!" }, .{});

    var harness: Harness = undefined;
    try harness.init(&.{
        .{ .text = &.{"writing"}, .calls = &.{ toolCall("call-a", "write", first), toolCall("call-b", "write", second) }, .finish = .tool_calls },
        .{ .text = &.{"done"} },
    });
    defer harness.deinit();

    try harness.run("go");

    try testing.expectEqualStrings("second!", try dir.read("out.txt"));
    try expectMessages(&.{
        .{ .user = "go" },
        .{ .assistant = .{ .text = "writing", .tool_calls = &.{ toolCall("call-a", "write", first), toolCall("call-b", "write", second) } } },
        .{ .tool_result = .{ .call_id = "call-a", .text = try std.fmt.allocPrint(arena, "wrote 5 bytes to {s}", .{path}) } },
        .{ .tool_result = .{ .call_id = "call-b", .text = try std.fmt.allocPrint(arena, "wrote 7 bytes to {s}", .{path}) } },
    }, harness.request(1).messages);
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
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var dir = try tools.TestDir.init();
    defer dir.deinit();
    var paths: [4][]const u8 = undefined;
    var reads: [4]ToolCall = undefined;
    for (&paths, &reads, [_][]const u8{ "a.txt", "b.txt", "c.txt", "d.txt" }, [_][]const u8{ "r1", "r2", "r3", "r4" }) |*path, *call, name, id| {
        path.* = try dir.write(name, "old\n");
        call.* = toolCall(id, "read", try std.json.Stringify.valueAlloc(arena, .{ .path = path.* }, .{}));
    }
    const edit = try std.json.Stringify.valueAlloc(arena, .{ .path = paths[3], .edits = &.{.{ .old = "old", .new = "new" }} }, .{});
    const change = try std.json.Stringify.valueAlloc(arena, .{ .command = "echo more >> a.txt; rm c.txt", .timeout = 10, .cwd = dir.root }, .{});
    const nothing = try std.json.Stringify.valueAlloc(arena, .{ .command = "echo more >> a.txt", .timeout = 10, .cwd = dir.root }, .{});

    var harness: Harness = undefined;
    try harness.init(&.{
        .{ .calls = &reads, .finish = .tool_calls },
        .{ .calls = &.{ toolCall("e", "edit", edit), toolCall("b1", "bash", change) }, .finish = .tool_calls },
        .{ .calls = &.{toolCall("b2", "bash", nothing)}, .finish = .tool_calls },
        .{ .text = &.{"done"} },
    });
    defer harness.deinit();

    try harness.run("go");

    const messages = harness.request(3).messages;
    try testing.expect(std.mem.endsWith(u8, resultText(messages, "b1"), try std.fmt.allocPrint(arena, "\n\n[2 files you read changed since you read them: {s}, {s}. Read them again before you edit them.]", .{ paths[0], paths[2] })));
    for ([_][]const u8{ "r1", "r2", "r3", "r4", "e", "b2" }) |id| {
        try testing.expect(std.mem.indexOf(u8, resultText(messages, id), "changed since") == null);
    }
    for (harness.log.events.items) |event| {
        if (event == .tool_result) try testing.expect(std.mem.indexOf(u8, event.tool_result.expanded.text, "changed since") == null);
    }
}

test "the result of a subagent tells the parent which files that it read the subagent changed" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var dir = try tools.TestDir.init();
    defer dir.deinit();
    const path = try dir.write("a.txt", "old\n");
    const read = try std.json.Stringify.valueAlloc(arena, .{ .path = path }, .{});
    const edit = try std.json.Stringify.valueAlloc(arena, .{ .path = path, .edits = &.{.{ .old = "old", .new = "new" }} }, .{});
    var kinds: subagents.Agents = .{};
    const registry = try subagentRegistry(arena, &kinds);
    var options = testOptions(&.{});
    options.registry = &registry;
    var harness: Harness = undefined;
    try harness.initOptions(&.{
        .{ .calls = &.{ toolCall("r", "read", read), toolCall("a", "agent", "{\"description\":\"d\",\"prompt\":\"p\"}") }, .finish = .tool_calls },
        .{ .calls = &.{toolCall("e", "edit", edit)}, .finish = .tool_calls },
        .{ .text = &.{"edited"} },
        .{ .text = &.{"done"} },
    }, options);
    defer harness.deinit();
    kinds.spawner = harness.agent.spawner();

    try harness.run("go");

    try testing.expect(std.mem.indexOf(u8, resultText(harness.request(2).messages, "e"), "changed since") == null);
    try testing.expectEqualStrings(
        try std.fmt.allocPrint(arena, "edited\n\n[1 file you read changed since you read it: {s}. Read it again before you edit it.]", .{path}),
        resultText(harness.request(3).messages, "a"),
    );
}

/// Tells whether the call may run `echo` and `agent` itself.
fn reachTool(_: *const tools.Tool, ctx: tools.Context, arena: std.mem.Allocator, _: []const u8) tools.Result {
    const available = ctx.tools.?;
    const echo = if (available.find("echo") != null) "yes" else "no";
    const agent = if (available.find("agent") != null) "yes" else "no";
    return tools.plainResult(arena, std.fmt.allocPrint(arena, "echo {s}, agent {s}", .{ echo, agent }) catch "", false);
}

/// A registry with `echo`, `reach` and the `agent` tool of `kinds`, whose
/// one agent has the system prompt "sub system".
fn subagentRegistry(arena: std.mem.Allocator, kinds: *subagents.Agents) !Registry {
    var builder: Registry.Builder = try .init(arena);
    try builder.register(.{ .name = "echo", .description = "Echoes.", .parameters_json = "{\"type\":\"object\"}", .execute = echoTool });
    try builder.register(.{ .name = "reach", .description = "Reaches.", .parameters_json = "{\"type\":\"object\"}", .execute = reachTool });
    try builder.register(kinds.tool());
    var general = subagents.general;
    general.base = "sub system";
    kinds.definitions = try arena.dupe(subagents.Definition, &.{general});
    return builder.registry();
}

test "a subagent runs with a fresh context, its own prompt and no agent tool, even through a tool, shows its calls under its own, and its last reply is the result" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var kinds: subagents.Agents = .{};
    const registry = try subagentRegistry(arena, &kinds);
    var options = testOptions(&.{});
    options.registry = &registry;
    var harness: Harness = undefined;
    try harness.initOptions(&.{
        .{ .calls = &.{toolCall("call-1", "agent", "{\"description\":\"look\",\"prompt\":\"find x\"}")}, .finish = .tool_calls },
        .{ .text = &.{"let me see"}, .calls = &.{ toolCall("sub-1", "reach", "{}"), toolCall("sub-2", "agent", "{\"description\":\"d\",\"prompt\":\"p\"}") }, .finish = .tool_calls },
        .{ .text = &.{"x is here"} },
        .{ .text = &.{"done"} },
    }, options);
    defer harness.deinit();
    kinds.spawner = harness.agent.spawner();

    try harness.run("go");

    const sub = harness.request(1);
    try testing.expect(std.mem.startsWith(u8, sub.system, "<section name=\"jig\">\nsub system\n"));
    try expectMessages(&.{.{ .user = "find x" }}, sub.messages);
    for (sub.tools) |name| try testing.expect(!std.mem.eql(u8, name, "agent"));
    try expectMessages(&.{
        .{ .user = "find x" },
        .{ .assistant = .{ .text = "let me see", .tool_calls = &.{ toolCall("sub-1", "reach", "{}"), toolCall("sub-2", "agent", "{\"description\":\"d\",\"prompt\":\"p\"}") } } },
        .{ .tool_result = .{ .call_id = "sub-1", .text = "echo yes, agent no" } },
        .{ .tool_result = .{ .call_id = "sub-2", .text = "not run: this agent cannot use the tool" } },
    }, harness.request(2).messages);
    const back = harness.request(3).messages;
    try testing.expectEqualStrings("x is here", back[back.len - 1].tool_result.text);

    // Only the reply of the conversation with the user streams to the UI.
    try testing.expectEqualSlices(Tag, &.{ .response, .agent_start, .prompt_start, .tool_call, .tool_start, .tool_call, .tool_call, .tool_start, .tool_result, .tool_start, .tool_result, .tool_result, .text_delta, .agent_end }, try harness.log.tags(arena));
    const shown = harness.log.events.items[5].tool_call;
    try testing.expectEqualStrings("call-1/sub-1", shown.id);
    try testing.expectEqualStrings("call-1", shown.parent.?);
    try testing.expectEqualStrings("call-1/sub-1", harness.log.events.items[8].tool_result.call_id);
    try testing.expectEqualStrings("call-1", harness.log.events.items[11].tool_result.call_id);
}

test "the agent calls of one reply run at the same time, and each result goes to its call" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var kinds: subagents.Agents = .{};
    const registry = try subagentRegistry(arena, &kinds);
    var options = testOptions(&.{});
    options.registry = &registry;
    var harness: Harness = undefined;
    try harness.initOptions(&.{
        .{ .calls = &.{
            toolCall("a", "agent", "{\"description\":\"one\",\"prompt\":\"same\"}"),
            toolCall("b", "agent", "{\"description\":\"two\",\"prompt\":\"same\"}"),
            toolCall("c", "echo", "{}"),
        }, .finish = .tool_calls },
        .{ .text = &.{"answer"}, .hold = true },
        .{ .text = &.{"answer"}, .hold = true },
        .{ .text = &.{"done"} },
    }, options);
    defer harness.deinit();
    kinds.spawner = harness.agent.spawner();

    try harness.submit("go");
    // Both subagents asked before either one answered.
    for (0..5000) |_| {
        if (harness.script.count() == 3) break;
        try std.Io.sleep(testing.io, .fromMilliseconds(1), .awake);
    } else return error.Timeout;
    harness.script.release();
    try harness.log.waitFor(.agent_end, 1);

    try expectMessages(&.{
        .{ .user = "go" },
        .{ .assistant = .{ .text = "", .tool_calls = &.{
            toolCall("a", "agent", "{\"description\":\"one\",\"prompt\":\"same\"}"),
            toolCall("b", "agent", "{\"description\":\"two\",\"prompt\":\"same\"}"),
            toolCall("c", "echo", "{}"),
        } } },
        .{ .tool_result = .{ .call_id = "a", .text = "answer" } },
        .{ .tool_result = .{ .call_id = "b", .text = "answer" } },
        .{ .tool_result = .{ .call_id = "c", .text = "echo got {}" } },
    }, harness.request(3).messages);
}

test "a subagent that the user interrupts returns what it said with a line, and the run ends" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var kinds: subagents.Agents = .{};
    const registry = try subagentRegistry(arena, &kinds);
    var options = testOptions(&.{});
    options.registry = &registry;
    var harness: Harness = undefined;
    try harness.initOptions(&.{
        .{ .calls = &.{toolCall("call-1", "agent", "{\"description\":\"look\",\"prompt\":\"find x\"}")}, .finish = .tool_calls },
        .{ .text = &.{"half"}, .wait_for_abort = true },
    }, options);
    defer harness.deinit();
    kinds.spawner = harness.agent.spawner();

    try harness.submit("go");
    for (0..5000) |_| {
        if (harness.script.count() == 2) break;
        try std.Io.sleep(testing.io, .fromMilliseconds(1), .awake);
    } else return error.Timeout;
    try harness.interrupt();
    try harness.log.waitFor(.agent_end, 1);

    const history = harness.agent.conversation.history.items;
    try testing.expectEqualStrings("[the user interrupted the subagent]", history[history.len - 1].tool_result.text);
    try testing.expectEqual(1, harness.log.count(.notice));
}

test "invalid UTF-8 in a tool result reaches the model and the UI as U+FFFD" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var dir = try tools.TestDir.init();
    defer dir.deinit();
    const path = try dir.write("latin1.txt", "caf\xe9\n");
    const args = try std.json.Stringify.valueAlloc(arena, .{ .path = path }, .{});

    var harness: Harness = undefined;
    try harness.init(&.{
        .{ .calls = &.{toolCall("call-1", "read", args)}, .finish = .tool_calls },
        .{ .text = &.{"done"} },
    });
    defer harness.deinit();

    try harness.run("go");

    const shown = harness.log.events.items[5].tool_result.expanded.text;
    const sent = harness.request(1).messages[2].tool_result.text;
    try testing.expect(std.unicode.utf8ValidateSlice(shown));
    try testing.expect(std.mem.indexOf(u8, shown, "1  caf\u{fffd}\n") != null);
    try testing.expect(std.unicode.utf8ValidateSlice(sent));
    try testing.expect(std.mem.indexOf(u8, sent, "1│ caf\u{fffd}\n") != null);
}

test "a failed tool call is a result for the model, not the end of the run" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var harness: Harness = undefined;
    try harness.init(&.{
        .{ .calls = &.{toolCall("call-1", "nope", "{}")}, .finish = .tool_calls },
        .{ .text = &.{"sorry"} },
    });
    defer harness.deinit();

    try harness.run("go");

    try testing.expectEqualSlices(Tag, &.{ .response, .agent_start, .prompt_start, .tool_call, .tool_start, .tool_result, .text_delta, .agent_end }, try harness.log.tags(arena));
    const result = harness.log.events.items[5].tool_result;
    try testing.expect(result.is_error);
    try expectMessages(&.{
        .{ .user = "go" },
        .{ .assistant = .{ .text = "", .tool_calls = &.{toolCall("call-1", "nope", "{}")} } },
        .{ .tool_result = .{ .call_id = "call-1", .text = "not run: the request did not offer the tool" } },
    }, harness.request(1).messages);
}

/// Fails one allocation, the one with index `fail_index`.
const OneFailure = struct {
    fail_index: usize,
    index: usize = 0,

    fn allocator(self: *OneFailure) std.mem.Allocator {
        return .{ .ptr = self, .vtable = &.{ .alloc = alloc, .resize = std.mem.Allocator.noResize, .remap = std.mem.Allocator.noRemap, .free = free } };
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

test "a failed allocation ends the run with the error or keeps the whole reply, and leaks nothing" {
    var fail_index: usize = 0;
    while (true) : (fail_index += 1) {
        var failing: OneFailure = .{ .fail_index = fail_index };
        const gpa = failing.allocator();
        var log: EventLog = .{ .skip = helpers.isState };
        defer log.deinit();
        var script: Scripted = .init(&.{
            .{ .text = &.{ "a", "b" }, .calls = &.{toolCall("call-1", "nope", "{}")}, .finish = .tool_calls },
            .{ .text = &.{"done"} },
        });
        defer script.deinit();
        const agent = Agent.init(gpa, testing.io, testOptions(&.{named(script.asProvider())})) catch continue;
        defer agent.deinit();

        agent.out = log.sink();
        var input: Agent.Input = .{};
        input.prompts.buffer[0] = gpa.dupe(u8, "go") catch continue;
        input.prompts.len = 1;
        agent.runInner(input) catch |err| {
            try testing.expectEqual(error.OutOfMemory, err);
            continue;
        };
        const history = agent.conversation.history.items;
        try testing.expectEqual(4, history.len);
        try expectMessages(&.{.{ .assistant = .{ .text = "ab", .tool_calls = &.{toolCall("call-1", "nope", "{}")} } }}, history[1..2]);
        try expectMessages(&.{.{ .assistant = .{ .text = "done", .tool_calls = &.{} } }}, history[3..]);
        if (failing.index <= fail_index) {
            break;
        }
    }
}

test "a reply cut off by the length limit answers its calls without running them" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var dir = try tools.TestDir.init();
    defer dir.deinit();
    const args = try std.json.Stringify.valueAlloc(arena, .{ .path = try dir.path("out.txt"), .content = "hi" }, .{});

    var harness: Harness = undefined;
    try harness.init(&.{
        .{ .calls = &.{toolCall("call-1", "write", args)}, .finish = .length },
        .{ .text = &.{"done"} },
    });
    defer harness.deinit();

    try harness.run("go");

    try testing.expectError(error.FileNotFound, dir.read("out.txt"));
    const result = harness.log.events.items[4].tool_result;
    try testing.expect(result.is_error);
    try testing.expect(std.mem.indexOf(u8, result.expanded.text, "truncated") != null);
    const messages = harness.request(1).messages;
    try testing.expectEqual(@as(usize, 3), messages.len);
    try testing.expectEqualStrings("call-1", messages[2].tool_result.call_id);
}

test "a reply cut off by the length limit without calls ends with a notice" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var harness: Harness = undefined;
    try harness.init(&.{.{ .text = &.{"par"}, .finish = .length }});
    defer harness.deinit();

    try harness.run("go");

    try testing.expectEqualSlices(Tag, &.{ .response, .agent_start, .prompt_start, .text_delta, .notice, .agent_end }, try harness.log.tags(arena));
    const notice = harness.log.events.items[4].notice;
    try testing.expectEqual(Notice.Kind.err, notice.kind);
    try testing.expectEqualStrings("the reply reached the token limit", notice.text);
}

test "a reply stopped by the content filter ends with a notice and answers its calls without running them" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var dir = try tools.TestDir.init();
    defer dir.deinit();
    const args = try std.json.Stringify.valueAlloc(arena, .{ .path = try dir.path("out.txt"), .content = "hi" }, .{});

    var harness: Harness = undefined;
    try harness.init(&.{
        .{ .text = &.{"par"}, .calls = &.{toolCall("call-1", "write", args)}, .finish = .filtered },
        .{ .text = &.{"next"} },
    });
    defer harness.deinit();

    try harness.run("go");

    try testing.expectEqualSlices(Tag, &.{ .response, .agent_start, .prompt_start, .text_delta, .tool_call, .tool_result, .notice, .agent_end }, try harness.log.tags(arena));
    try testing.expectError(error.FileNotFound, dir.read("out.txt"));
    const result = harness.log.events.items[5].tool_result;
    try testing.expect(result.is_error);
    try testing.expectEqualStrings("not run: the reply ended early", result.expanded.text);
    const notice = harness.log.events.items[6].notice;
    try testing.expectEqual(Notice.Kind.err, notice.kind);
    try testing.expectEqualStrings("the provider's content filter stopped the reply", notice.text);

    try harness.run("again");
    try expectMessages(&.{
        .{ .user = "go" },
        .{ .assistant = .{ .text = "par", .tool_calls = &.{toolCall("call-1", "write", args)} } },
        .{ .tool_result = .{ .call_id = "call-1", .text = "not run: the reply ended early" } },
        .{ .user = "again" },
    }, harness.request(1).messages);
}

test "a reply that ends for an unknown reason ends with a notice that names the reason" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var harness: Harness = undefined;
    try harness.init(&.{.{ .text = &.{"par"}, .finish = .other, .detail = "finish reason: overloaded" }});
    defer harness.deinit();

    try harness.run("go");

    try testing.expectEqualSlices(Tag, &.{ .response, .agent_start, .prompt_start, .text_delta, .notice, .agent_end }, try harness.log.tags(arena));
    const notice = harness.log.events.items[4].notice;
    try testing.expectEqual(Notice.Kind.err, notice.kind);
    try testing.expectEqualStrings("the reply ended early: finish reason: overloaded", notice.text);
}

test "a provider error ends the run with a notice that holds its detail as valid UTF-8" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var harness: Harness = undefined;
    try harness.init(&.{.{ .fail = error.Http, .detail = "503 overloaded \xff" }});
    defer harness.deinit();

    try harness.run("go");

    try testing.expectEqualSlices(Tag, &.{ .response, .agent_start, .prompt_start, .notice, .agent_end }, try harness.log.tags(arena));
    const notice = harness.log.events.items[3].notice;
    try testing.expectEqual(Notice.Kind.err, notice.kind);
    try testing.expectEqualStrings("503 overloaded \u{FFFD}", notice.text);
}

test "a run goes on until the model answers without a call" {
    var harness: Harness = undefined;
    const step: Scripted.Step = .{ .calls = &.{toolCall("call-1", "nope", "{}")}, .finish = .tool_calls };
    var steps: [61]Scripted.Step = @splat(step);
    steps[60] = .{ .text = &.{"done"} };
    try harness.init(&steps);
    defer harness.deinit();

    try harness.run("go");

    try testing.expectEqual(@as(usize, 61), harness.script.requests.items.len);
    for (harness.log.events.items) |event| try testing.expect(event != .notice);
}

test "an interrupt while streaming keeps the partial answer out of the history" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var harness: Harness = undefined;
    try harness.init(&.{
        .{ .text = &.{"par"}, .wait_for_abort = true },
        .{ .text = &.{"pong"} },
    });
    defer harness.deinit();

    try harness.submit("first");
    try harness.log.waitFor(.text_delta, 1);
    try harness.interrupt();
    try harness.log.waitFor(.agent_end, 1);

    try testing.expectEqualSlices(Tag, &.{ .response, .agent_start, .prompt_start, .text_delta, .response, .notice, .agent_end }, try harness.log.tags(arena));
    try testing.expectEqual(protocol.core.Response{ .id = 2, .outcome = .{ .result = .interrupt } }, harness.log.events.items[4].response);
    try testing.expectEqual(Notice.Kind.interrupted, harness.log.events.items[5].notice.kind);

    try harness.run("second");
    try expectMessages(&.{ .{ .user = "first" }, .{ .user = "second" } }, harness.request(1).messages);
}

test "an interrupt that the provider does not report drops the reply and its calls" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var dir = try tools.TestDir.init();
    defer dir.deinit();
    const args = try std.json.Stringify.valueAlloc(arena, .{ .path = try dir.path("out.txt"), .content = "hi" }, .{});

    var harness: Harness = undefined;
    try harness.init(&.{
        .{ .text = &.{"par"}, .calls = &.{toolCall("call-1", "write", args)}, .hold = true, .finish = .tool_calls },
        .{ .text = &.{"pong"} },
    });
    defer harness.deinit();

    try harness.submit("first");
    try harness.log.waitFor(.tool_call, 1);
    try harness.interrupt();
    harness.script.release();
    try harness.log.waitFor(.agent_end, 1);

    try testing.expectEqualSlices(Tag, &.{ .response, .agent_start, .prompt_start, .text_delta, .tool_call, .response, .tool_result, .notice, .agent_end }, try harness.log.tags(arena));
    try testing.expect(harness.log.events.items[6].tool_result.is_error);
    try testing.expectEqual(Notice.Kind.interrupted, harness.log.events.items[7].notice.kind);
    try testing.expectError(error.FileNotFound, dir.read("out.txt"));

    try harness.run("second");
    try expectMessages(&.{ .{ .user = "first" }, .{ .user = "second" } }, harness.request(1).messages);
}

test "an interrupt during a tool call keeps its own result and skips the calls after it" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var dir = try tools.TestDir.init();
    defer dir.deinit();
    try testing.expect(!dir.call("bash", .{ .command = "mkfifo started", .timeout = 10, .cwd = dir.root }).is_error);
    const slow = try std.json.Stringify.valueAlloc(arena, .{ .command = "echo partial; echo > started; sleep 30", .timeout = 60, .cwd = dir.root }, .{});
    const fast = try std.json.Stringify.valueAlloc(arena, .{ .command = "echo two", .timeout = 10, .cwd = dir.root }, .{});
    const calls = [_]ToolCall{ toolCall("call-1", "bash", slow), toolCall("call-2", "bash", fast) };

    var harness: Harness = undefined;
    try harness.init(&.{
        .{ .calls = &calls, .finish = .tool_calls },
        .{ .text = &.{"after"} },
    });
    defer harness.deinit();

    const started = std.Io.Timestamp.now(testing.io, .awake);
    try harness.submit("go");
    try waitForLine(dir.tmp.dir, "started");
    try harness.log.waitFor(.tool_output, 1);
    try harness.interrupt();
    try harness.log.waitFor(.agent_end, 1);
    try testing.expect(started.untilNow(testing.io, .awake).nanoseconds < 10 * std.time.ns_per_s);

    // Only the first call starts; the second is answered without running.
    try testing.expectEqualSlices(Tag, &.{ .response, .agent_start, .prompt_start, .tool_call, .tool_call, .tool_start, .tool_output, .response, .tool_result, .tool_result, .notice, .agent_end }, try harness.log.tags(arena));
    try testing.expectEqual(Notice.Kind.interrupted, harness.log.events.items[10].notice.kind);
    const first = harness.log.events.items[8].tool_result;
    try testing.expect(!first.is_error);
    try testing.expectEqualStrings("partial\n", first.expanded.text);
    try testing.expectStringStartsWith(first.summary.text, "aborted after ");
    const second = harness.log.events.items[9].tool_result;
    try testing.expect(second.is_error);
    try testing.expectEqualStrings("not run: aborted by user", second.expanded.text);

    try harness.run("next");
    const messages = harness.request(1).messages;
    try testing.expectEqual(5, messages.len);
    try testing.expectStringStartsWith(messages[2].tool_result.text, "partial\n[aborted by user, elapsed ");
    try expectMessages(&.{
        .{ .tool_result = .{ .call_id = "call-2", .text = "not run: aborted by user" } },
        .{ .user = "next" },
    }, messages[3..]);
}

test "thinking and the state of the provider go back to the model with their reply" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var harness: Harness = undefined;
    try harness.init(&.{
        .{ .thinking = &.{ "h", "m" }, .state = .{ .shape = .anthropic_messages, .json = "[1]" }, .calls = &.{toolCall("call-1", "nope", "{}")}, .finish = .tool_calls },
        .{ .text = &.{"answer"} },
        .{ .text = &.{"two"} },
    });
    defer harness.deinit();

    try harness.run("first");
    try testing.expectEqualSlices(
        Tag,
        &.{ .response, .agent_start, .prompt_start, .thinking_delta, .thinking_delta, .tool_call, .tool_start, .tool_result, .text_delta, .agent_end },
        try harness.log.tags(arena),
    );
    const sent = harness.request(1).messages;
    try testing.expectEqualStrings("hm", sent[1].assistant.thinking);
    try testing.expectEqualDeep(provider.State{ .shape = .anthropic_messages, .model = "fake/model", .json = "[1]" }, sent[1].assistant.state.?);

    try harness.run("second");
    try testing.expectEqualStrings("hm", harness.request(2).messages[1].assistant.thinking);
    try testing.expectEqualStrings("[1]", harness.request(2).messages[1].assistant.state.?.json);
    try testing.expectEqualStrings("", harness.request(2).messages[3].assistant.thinking);
    try testing.expectEqual(null, harness.request(2).messages[3].assistant.state);
}

test "each request names the model and a reasoning level that the model supports" {
    const leveled: models.Entry = .{
        .name = "leveled",
        .id = "provider/leveled",
        .provider = "fake",
        .levels = .init(.{ .off = null, .low = "l", .medium = null, .high = "h", .max = null }),
        .max_output = 0,
    };
    var harness: Harness = undefined;
    try harness.initWith(&.{.{ .text = &.{"a"} }}, &leveled);
    defer harness.deinit();

    try harness.run("go");

    try testing.expectEqualStrings("leveled", harness.request(0).model);
    try testing.expectEqual(models.Level.high, harness.request(0).level);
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
    .{ .name = "b", .id = "b", .provider = "fake", .levels = .init(.{ .off = null, .low = null, .medium = null, .high = "high", .max = null }), .max_output = 0 },
};

/// Gives the agent `entries`, with their names in `arena`, which must
/// outlive the agent.
fn replaceWith(arena: std.mem.Allocator, agent: *Agent, entries: []const models.Entry, fallback: []const u8) !void {
    agent.replaceModels(entries, try models.fullNames(arena, entries), fallback);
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

fn noticeTexts(harness: *Harness, arena: std.mem.Allocator) ![]const []const u8 {
    var texts: std.ArrayList([]const u8) = .empty;
    for (harness.log.events.items) |event| if (event == .notice) try texts.append(arena, event.notice.text);
    return texts.items;
}

test "a new list of models keeps the selection by its full name, and the UI hears the models that it can select" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var harness: Harness = undefined;
    try harness.initModels(&.{.{ .text = &.{"hi"} }}, &catalog_models, .high);
    defer harness.deinit();
    try testing.expectEqual(.ok, try harness.ask(.{ .set_model = try testing.allocator.dupe(u8, "b") }));

    const next = [_]models.Entry{
        .{ .name = "c", .id = "c", .provider = "fake", .max_output = 0 },
        .{ .name = "later", .id = "later", .provider = "fake", .pending = true, .max_output = 0 },
        catalog_models[0],
        catalog_models[1],
    };
    try replaceWith(arena, harness.agent, &next, "fake/a");
    const names = try lastModels(&harness, arena);
    try testing.expectEqual(3, names.len);
    try testing.expectEqualStrings("fake/c", names[0]);
    try testing.expectEqualStrings("fake/b", names[2]);
    try testing.expectEqualStrings("fake/b", harness.agent.current().model);
    try testing.expectEqual(models.Level.high, harness.agent.current().level);
    try testing.expectError(error.UnknownModel, harness.agent.choose("later", null));

    try harness.run("go");
    try testing.expectEqualStrings("b", harness.request(0).model);
}

test "a core without a model refuses prompts, levels and compaction until a list of models brings one, and restarts without one" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var restart: FailingRestart = .{};
    var options = testOptions(&.{});
    options.models = &.{};
    options.model = null;
    options.restart = restart.hook();
    var harness: Harness = undefined;
    try harness.initOptions(&.{.{ .text = &.{"hi"} }}, options);
    defer harness.deinit();

    try testing.expectEqualStrings("", harness.agent.current().model);
    try testing.expectEqual(.no_model, try harness.ask(.{ .submit = try testing.allocator.dupe(u8, "go") }));
    try testing.expectEqual(.no_model, try harness.ask(.{ .set_thinking = .high }));
    try testing.expectError(error.NoModel, harness.agent.choose(null, .high));
    try testing.expect(!harness.agent.trigger(actions.compact.name));
    try testing.expectEqual(.ok, try harness.ask(.restart));
    try restart.called.waitTimeout(testing.io, .{ .duration = .{ .raw = .fromSeconds(5), .clock = .awake } });
    try testing.expect(restart.asked);
    try testing.expectEqual(null, restart.model);
    try testing.expectEqual(.ok, try harness.ask(.{ .attach = .{} }));
    try testing.expectEqual(.ok, try harness.ask(.interrupt));
    harness.log.collect();
    for (harness.log.events.items) |event| event.deinit(testing.allocator);
    harness.log.events.clearRetainingCapacity();

    try replaceWith(arena, harness.agent, &catalog_models, "fake/b");
    _ = try lastModels(&harness, arena);
    try testing.expectEqualStrings("fake/b", harness.agent.current().model);
    try testing.expectEqual(0, (try noticeTexts(&harness, arena)).len);
    var tries: usize = 0;
    while (!hasAction(try harness.agent.actionList(arena), actions.compact.name)) : (tries += 1) {
        if (tries == 500) return error.Timeout;
        try testing.io.sleep(.fromMilliseconds(10), .awake);
    }
    try harness.run("go");
    try testing.expectEqualStrings("b", harness.request(0).model);
}

const late_pending: models.Entry = .{ .name = "late", .id = "late", .provider = "fake", .pending = true, .max_output = 0 };
const late_came: models.Entry = .{ .name = "late", .id = "vendor/late", .provider = "fake", .max_output = 0 };

test "a prompt for a model that is still to come waits for it, also through a list where it still waits, and runs with it once it came" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const waiting = [_]models.Entry{ catalog_models[0], late_pending };
    var options = testOptions(&.{});
    options.models = &waiting;
    options.model = 1;
    var harness: Harness = undefined;
    try harness.initOptions(&.{.{ .text = &.{"hi"} }}, options);
    defer harness.deinit();

    try harness.submit("go");
    // Another catalog came first.
    const other = [_]models.Entry{ catalog_models[0], catalog_models[1], late_pending };
    try replaceWith(arena, harness.agent, &other, "fake/a");
    _ = try lastModels(&harness, arena);
    try testing.io.sleep(.fromMilliseconds(100), .awake);
    harness.log.collect();
    try testing.expectEqual(0, harness.log.count(.agent_end));
    try testing.expectEqualStrings("fake/late", harness.agent.current().model);

    const came = [_]models.Entry{ catalog_models[0], catalog_models[1], late_came };
    try replaceWith(arena, harness.agent, &came, "fake/a");
    try harness.log.waitFor(.agent_end, 1);
    try testing.expectEqualStrings("vendor/late", harness.request(0).id);
    try testing.expectEqual(0, (try noticeTexts(&harness, arena)).len);
}

test "a prompt for a model that did not come ends with a notice, and the default model is selected" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const waiting = [_]models.Entry{ catalog_models[0], late_pending };
    var options = testOptions(&.{});
    options.models = &waiting;
    options.model = 1;
    var harness: Harness = undefined;
    try harness.initOptions(&.{.{ .text = &.{"hi"} }}, options);
    defer harness.deinit();

    try harness.submit("go");
    try replaceWith(arena, harness.agent, catalog_models[0..1], "fake/a");
    try harness.log.waitFor(.agent_end, 1);
    const texts = try noticeTexts(&harness, arena);
    try testing.expectEqual(2, texts.len);
    try testing.expectEqualStrings("the model fake/late is not known any more; using fake/a", texts[0]);
    try testing.expectEqualStrings("the prompt did not run: the model fake/late is not available", texts[1]);
    try testing.expectEqual(0, harness.script.requests.items.len);
    try testing.expectEqualStrings("fake/a", harness.agent.current().model);
}

test "a new list of models closes the open picker, whose positions are of the old list" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var harness: Harness = undefined;
    try harness.initModels(&.{}, &catalog_models, .high);
    defer harness.deinit();
    try testing.expectEqual(.ok, try harness.ask(.pick_model));
    try harness.log.waitFor(.overlay_open, 1);
    const id = for (harness.log.events.items) |event| {
        if (event == .overlay_open) break event.overlay_open.id;
    } else unreachable;

    const next = [_]models.Entry{ .{ .name = "c", .id = "c", .provider = "fake", .max_output = 0 }, catalog_models[0], catalog_models[1] };
    try replaceWith(arena, harness.agent, &next, "fake/a");
    try harness.log.waitFor(.overlay_close, 1);
    for (harness.log.events.items) |event| if (event == .overlay_close) try testing.expectEqual(id, event.overlay_close);
    try testing.expectEqual(.unknown_action, try harness.ask(.{ .overlay_event = .{ .id = id, .kind = .submit, .index = 0 } }));
}

test "a UI that attaches after an interrupt without a UI gets the notice of the interrupt once, and the returned prompts" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var harness: Harness = undefined;
    try harness.init(&.{.{ .text = &.{"par"}, .wait_for_abort = true }});
    defer harness.deinit();
    try harness.submit("one");
    try harness.log.waitFor(.text_delta, 1);
    try harness.submit("two");
    try harness.send(.detach);
    try harness.log.waitFor(.response, 3);
    try harness.interrupt();
    // The run ends before the next UI asks.
    try testing.io.sleep(.fromMilliseconds(100), .awake);

    var second: EventLog = .{ .skip = helpers.isState };
    defer second.deinit();
    try harness.sendFrom(second.sink(), .{ .attach = .{ .replay = true } });
    try second.waitFor(.prompts_returned, 1);

    try second.waitFor(.notice, 1);
    try testing.expectEqualSlices(Tag, &.{
        .response, .replay_start, .replay_end, .prompts_returned, .notice,
    }, try second.tags(arena));
    const got = second.events.items;
    try testing.expectEqual(0, got[3].prompts_returned.count);
    try testing.expectEqualStrings("two", got[3].prompts_returned.text);
    try testing.expectEqual(.interrupted, got[4].notice.kind);
}

test "the calls of a reply that failed show as not run" {
    var harness: Harness = undefined;
    try harness.init(&.{.{ .calls = &.{toolCall("call-1", "nope", "{}")}, .fail = error.Provider }});
    defer harness.deinit();
    try harness.run("go");

    const result = for (harness.log.events.items) |event| {
        if (event == .tool_result) break event.tool_result;
    } else return error.TestUnexpectedResult;
    try testing.expectEqualStrings("call-1", result.call_id);
    try testing.expect(result.is_error);
    try testing.expectEqualStrings("not run", result.summary.text);
}

/// A function of a key that holds the helper until `go` is set.
const Holding = struct {
    entered: std.Io.Event = .unset,
    go: std.Io.Event = .unset,

    fn caller(self: *Holding) actions.Caller {
        return .{ .ctx = self, .call = call };
    }

    fn call(ctx: *anyopaque, _: i32, _: []const u8) void {
        const self: *Holding = @ptrCast(@alignCast(ctx));
        self.entered.set(testing.io);
        self.go.waitUncancelable(testing.io);
    }
};

test "a pick selects the model that the picker showed, also when a new list of models comes before the pick takes effect" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var holding: Holding = .{};
    var options = testOptions(&.{});
    options.models = &catalog_models;
    options.caller = holding.caller();
    var harness: Harness = undefined;
    try harness.initOptions(&.{}, options);
    defer harness.deinit();
    defer holding.go.set(testing.io);
    try testing.expectEqual(.ok, try harness.ask(.pick_model));
    try harness.log.waitFor(.overlay_open, 1);
    const picker = harness.log.events.items[harness.log.events.items.len - 1].overlay_open;
    try testing.expectEqualStrings("fake/b", picker.nodes[1].items[1].label);

    // The helper is busy with the function of a key.
    try harness.agent.bindings.bind(keys.parse("f5") catch unreachable, .{ .function = 1 }, "");
    const all = try harness.agent.bindings.snapshot(arena);
    try testing.expectEqual(.ok, try harness.ask(.{ .press = all[all.len - 1].id }));
    try holding.entered.wait(testing.io);

    try testing.expectEqual(.ok, try harness.ask(.{ .overlay_event = .{ .id = picker.id, .kind = .submit, .widget = 1, .index = 1 } }));
    const next = [_]models.Entry{ .{ .name = "c", .id = "c", .provider = "fake", .max_output = 0 }, catalog_models[0], catalog_models[1] };
    try replaceWith(arena, harness.agent, &next, "fake/c");
    _ = try lastModels(&harness, arena);
    holding.go.set(testing.io);
    try harness.log.waitFor(.selection, 2);
    try testing.io.sleep(.fromMilliseconds(50), .awake);

    try testing.expectEqualStrings("fake/b", harness.agent.current().model);
}

const within: std.Io.Timeout = .{ .duration = .{ .raw = .fromSeconds(5), .clock = .awake } };

/// Binds a key to a function and presses it, so that the helper holds.
fn holdHelper(harness: *Harness, holding: *Holding) !u32 {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    try harness.agent.bindings.bind(keys.parse("f5") catch unreachable, .{ .function = 1 }, "");
    const all = try harness.agent.bindings.snapshot(arena_state.allocator());
    const key = all[all.len - 1].id;
    try testing.expectEqual(.ok, try harness.ask(.{ .press = key }));
    try holding.entered.waitTimeout(testing.io, within);
    return key;
}

/// A function of a key that holds the helper until `go` is set, then raises an event.
const Late = struct {
    holding: Holding = .{},
    agent: ?*Agent = null,

    fn caller(self: *Late) actions.Caller {
        return .{ .ctx = self, .call = call };
    }

    fn call(ctx: *anyopaque, function: i32, args_json: []const u8) void {
        const self: *Late = @ptrCast(@alignCast(ctx));
        Holding.call(&self.holding, function, args_json);
        self.agent.?.raise("test", "late");
    }
};

test "a stop cancels the open overlays, and the owner takes what the helper sends until the helper is done" {
    var heard: Heard = .{};
    defer heard.deinit();
    var late: Late = .{};
    var options = testOptions(&.{});
    options.caller = late.caller();
    var harness: Harness = undefined;
    try harness.initOptions(&.{}, options);
    defer harness.deinit();
    late.agent = harness.agent;
    defer late.holding.go.set(testing.io);

    const open = try harness.agent.openOverlay(.{ .id = 0, .nodes = &picked_nodes }, heard.handler());
    try harness.log.waitFor(.overlay_open, 1);
    _ = try holdHelper(&harness, &late.holding);
    var stopping = try testing.io.concurrent(Agent.stop, .{harness.agent});
    var stopped = false;
    defer if (!stopped) {
        late.holding.go.set(testing.io);
        stopping.await(testing.io);
    };
    try testing.expect(harness.agent.abort.wait(testing.io, within));
    late.holding.go.set(testing.io);
    stopping.await(testing.io);
    stopped = true;

    harness.log.collect();
    try testing.expectEqual(1, harness.log.count(.event));
    try testing.expectEqual(1, heard.events.items.len);
    try testing.expectEqual(open, heard.events.items[0].id);
    try testing.expectEqual(.cancel, heard.events.items[0].kind);
}

/// Renders a call as Lua code can: it posts to the owner and waits for the answer.
const Rendering = struct {
    var agent: ?*Agent = null;
    var heard: Heard = .{};
    var answered = false;
    var usage: provider.Usage = .{};

    fn show(_: *const tools.Tool, _: tools.RenderContext, arena: std.mem.Allocator, _: []const u8) std.mem.Allocator.Error!tools.RenderedCall {
        if (agent) |owner| {
            var status: widgets.Status = .{ .model = "", .cwd = "" };
            try owner.fillUsage(arena, &status);
            usage = status.usage;
            const notify = owner.notifier();
            notify.send(notify.ctx, .info, "rendered");
            _ = try owner.openOverlay(.{ .id = 0, .nodes = &.{ .{ .kind = .column, .children = 2 }, .{ .kind = .text } } }, heard.handler());
            answered = if (heard.waitFor(1)) |_| true else |_| false;
        }
        return .{ .summary = try tools.content.text(arena, "shown") };
    }
};

test "notices that come while no UI is attached reach the next UI that attaches" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const waiting = [_]models.Entry{ catalog_models[0], late_pending };
    var options = testOptions(&.{});
    options.models = &waiting;
    options.model = 1;
    var harness: Harness = undefined;
    try harness.initOptions(&.{}, options);
    defer harness.deinit();
    try harness.send(.detach);
    try harness.log.waitFor(.response, 1);
    const notify = harness.agent.notifier();
    notify.send(notify.ctx, .err, "the catalog could not be fetched");
    try replaceWith(arena, harness.agent, catalog_models[0..1], "fake/a");
    // The notices are on their way before the next UI asks.
    try testing.io.sleep(.fromMilliseconds(50), .awake);

    var next: EventLog = .{ .skip = helpers.isState };
    defer next.deinit();
    try harness.sendFrom(next.sink(), .{ .attach = .{} });
    try next.waitFor(.notice, 2);
    var texts: std.ArrayList([]const u8) = .empty;
    for (next.events.items) |event| if (event == .notice) try texts.append(arena, event.notice.text);
    try testing.expectEqualStrings("the catalog could not be fetched", texts.items[0]);
    try testing.expectEqualStrings("the model fake/late is not known any more; using fake/a", texts.items[1]);
}

test "the editor shows that a catalog downloads" {
    var options = testOptions(&.{});
    options.widgets = .{ .footerFn = noFooter, .editorFn = statusEditor };
    options.activity_display = .{ .delay_ms = 20, .hold_ms = 20 };
    var harness: Harness = undefined;
    try harness.initOptions(&.{}, options);
    defer harness.deinit();
    harness.log.skip = null;

    harness.agent.catalogProgress(.{ .loading = 40 });
    try expectWidget(&harness.log, widgets.editor, "Downloading model catalog");
    harness.agent.catalogProgress(.idle);
    try expectWidget(&harness.log, widgets.editor, "idle");
}

fn expectSelection(harness: *Harness, model: []const u8, level: ?models.Level) !void {
    const selected = harness.selection().?;
    try testing.expectEqualStrings(model, selected.model);
    try testing.expectEqual(level, selected.level);
}

test "attach answers with the reasoning level of a model that reasons" {
    var harness: Harness = undefined;
    try harness.initModels(&.{}, &choices, .medium);
    defer harness.deinit();
    var log: EventLog = .{ .skip = helpers.isState };
    defer log.deinit();

    try harness.send(.detach);
    try harness.log.waitFor(.response, 1);
    try harness.sendFrom(log.sink(), .{ .attach = .{} });
    try log.waitFor(.response, 1);

    const session = log.events.items[0].response.outcome.result.attach;
    try testing.expectEqualStrings("fake/wide", session.model);
    try testing.expectEqual(models.Level.high, session.level.?);
}

test "set_thinking selects the level, or the nearest one that the model supports" {
    var harness: Harness = undefined;
    try harness.initModels(&.{}, &choices, .high);
    defer harness.deinit();

    try testing.expectEqual(.ok, try harness.ask(.{ .set_thinking = .off }));
    try expectSelection(&harness, "fake/wide", .off);
    _ = try harness.ask(.{ .set_thinking = .low });
    try expectSelection(&harness, "fake/wide", .low);
    // Wide has no medium, so it reasons at high.
    _ = try harness.ask(.{ .set_thinking = .medium });
    try expectSelection(&harness, "fake/wide", .high);
}

test "the session lists the models that can be selected, with their levels, for a UI to cycle through" {
    var harness: Harness = undefined;
    try harness.initModels(&.{}, &choices, .high);
    defer harness.deinit();
    var log: EventLog = .{ .skip = helpers.isState };
    defer log.deinit();

    try harness.send(.detach);
    try harness.log.waitFor(.response, 1);
    try harness.sendFrom(log.sink(), .{ .attach = .{} });
    try log.waitFor(.response, 1);
    const listed = log.events.items[0].response.outcome.result.attach.models;
    try testing.expectEqual(@as(usize, 3), listed.len);
    try testing.expectEqualStrings("fake/wide", listed[0].name);
    try testing.expectEqualSlices(models.Level, &.{ .off, .low, .high }, listed[0].levels);
    // The model without a provider is not there.
    try testing.expectEqualStrings("fake/plain", listed[1].name);
    try testing.expectEqual(@as(usize, 0), listed[1].levels.len);
    try testing.expectEqualStrings("fake/narrow", listed[2].name);
    try testing.expectEqualSlices(models.Level, &.{ .low, .medium }, listed[2].levels);
}

test "a model without reasoning stays off, and the level the user chose comes back with the next model" {
    var harness: Harness = undefined;
    try harness.initModels(&.{}, &choices, .low);
    defer harness.deinit();

    _ = try harness.ask(.{ .set_model = try testing.allocator.dupe(u8, "plain") });
    try expectSelection(&harness, "fake/plain", null);
    _ = try harness.ask(.{ .set_model = try testing.allocator.dupe(u8, "narrow") });
    try expectSelection(&harness, "fake/narrow", .low);
}

test "a model is selected by its full name or its name alone, and an unknown name or a missing provider is refused" {
    var harness: Harness = undefined;
    try harness.initModels(&.{}, &choices, .high);
    defer harness.deinit();

    try testing.expectEqual(.ok, try harness.ask(.{ .set_model = try testing.allocator.dupe(u8, "narrow") }));
    try expectSelection(&harness, "fake/narrow", .medium);

    try testing.expectEqual(.ok, try harness.ask(.{ .set_model = try testing.allocator.dupe(u8, "fake/plain") }));
    try expectSelection(&harness, "fake/plain", null);
    try testing.expectEqual(.ok, try harness.ask(.{ .set_model = try testing.allocator.dupe(u8, "narrow") }));

    try testing.expectEqual(.unknown_model, try harness.ask(.{ .set_model = try testing.allocator.dupe(u8, "nope") }));
    try testing.expectEqual(.unknown_model, try harness.ask(.{ .set_model = try testing.allocator.dupe(u8, "away/narrow") }));
    try testing.expectEqual(.unknown_model, try harness.ask(.{ .set_model = try testing.allocator.dupe(u8, "away") }));
    try testing.expectEqual(@as(usize, 3), harness.log.count(.selection));
    try expectSelection(&harness, "fake/narrow", .medium);
}

test "a choice from outside the owner selects like a UI: the UI hears it, and the next request uses it" {
    var harness: Harness = undefined;
    try harness.initModels(&.{.{ .text = &.{"a"} }}, &choices, .high);
    defer harness.deinit();

    try harness.agent.choose("narrow", null);
    // Seen at once by the one that chose.
    try testing.expectEqualStrings("fake/narrow", harness.agent.current().model);
    try testing.expectEqual(models.Level.medium, harness.agent.current().level);
    try harness.log.waitFor(.selection, 1);
    try expectSelection(&harness, "fake/narrow", .medium);

    try harness.agent.choose(null, .low);
    try harness.log.waitFor(.selection, 2);
    try expectSelection(&harness, "fake/narrow", .low);

    try testing.expectError(error.UnknownModel, harness.agent.choose("nope", null));
    try testing.expectError(error.ProviderUnavailable, harness.agent.choose("away", null));
    try testing.expectEqualStrings("fake/narrow", harness.agent.current().model);

    try harness.run("go");
    try testing.expectEqualStrings("narrow", harness.request(0).model);
    try testing.expectEqual(models.Level.low, harness.request(0).level);

    // The level that was chosen comes back with a model that has it.
    _ = try harness.ask(.{ .set_model = try testing.allocator.dupe(u8, "wide") });
    try expectSelection(&harness, "fake/wide", .low);
}

test "a change during a request applies from the next request of the same prompt" {
    var harness: Harness = undefined;
    try harness.initModels(&.{
        .{ .text = &.{"a"}, .calls = &.{toolCall("call-1", "nope", "{}")}, .hold = true, .finish = .tool_calls },
        .{ .text = &.{"done"} },
    }, &choices, .high);
    defer harness.deinit();

    try harness.submit("go");
    try harness.log.waitFor(.text_delta, 1);
    _ = try harness.ask(.{ .set_thinking = .off });
    _ = try harness.ask(.{ .set_model = try testing.allocator.dupe(u8, "narrow") });
    harness.script.release();
    try harness.log.waitFor(.agent_end, 1);

    try testing.expectEqualStrings("wide", harness.request(0).model);
    try testing.expectEqual(models.Level.high, harness.request(0).level);
    try testing.expectEqualStrings("narrow", harness.request(1).model);
    try testing.expectEqual(models.Level.low, harness.request(1).level);
}

const priced_model: models.Entry = .{
    .name = "priced",
    .id = "provider/priced",
    .provider = "fake",
    .context_window = 2000,
    .max_output = 0,
    .cost = .{ .input = 2, .output = 10, .cache_read = 1 },
};

test "each request reports its usage and what each model used in the session, which the footer prices" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var harness: Harness = undefined;
    try harness.initWith(&.{
        .{ .calls = &.{toolCall("call-1", "nope", "{}")}, .usage = .{ .input = 1000, .output = 100, .cache_read = 0 }, .finish = .tool_calls },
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
    try testing.expectEqual(provider.Usage{ .input = 1200, .output = 150, .cache_read = 1000 }, reports[1].session.map.get("fake/priced").?);
    try testing.expectEqual(@as(u64, 1250), reports[1].context_tokens);

    try testing.expectEqual(provider.Usage{ .input = 1210, .output = 155, .cache_read = 2250 }, reports[2].session.map.get("fake/priced").?);
    try testing.expectEqual(@as(u64, 1265), reports[2].context_tokens);

    var status: widgets.Status = .{ .model = "", .cwd = "" };
    try harness.agent.fillUsage(arena, &status);
    try testing.expectEqual(provider.Usage{ .input = 1210, .output = 155, .cache_read = 2250 }, status.usage);
    // 1210 * 2 + 155 * 10 + 2250 * 1 per million tokens.
    try testing.expectApproxEqAbs(@as(f64, 0.00622), status.cost.usd, 1e-12);
    try testing.expectEqual(0, status.cost.unpriced);
    try testing.expectEqualStrings("fake/priced", status.models[0].name);
    try testing.expectApproxEqAbs(@as(f64, 0.00622), status.models[0].cost.?, 1e-12);
    try testing.expectEqual(widgets.Status.Context{ .tokens = 1265, .window = 2000 }, status.context.?);
}

test "usage arrives after the reply it belongs to and before the tool results" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var harness: Harness = undefined;
    try harness.init(&.{
        .{ .text = &.{"a"}, .calls = &.{toolCall("call-1", "nope", "{}")}, .usage = .{ .input = 1 }, .finish = .tool_calls },
        .{ .text = &.{"b"} },
    });
    defer harness.deinit();

    try harness.run("go");

    try testing.expectEqualSlices(
        Tag,
        &.{ .response, .agent_start, .prompt_start, .text_delta, .tool_call, .usage, .tool_start, .tool_result, .text_delta, .agent_end },
        try harness.log.tags(arena),
    );
}

test "a model without a price leaves its use out of the cost until it has a price" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var harness: Harness = undefined;
    try harness.init(&.{.{ .text = &.{"hi"}, .usage = .{ .input = 7, .output = 2 } }});
    defer harness.deinit();

    try harness.run("go");

    var status: widgets.Status = .{ .model = "", .cwd = "" };
    try harness.agent.fillUsage(arena, &status);
    try testing.expectEqual(models.Spent{ .unpriced = 1 }, status.cost);
    try testing.expectEqual(null, status.models[0].cost);
    try testing.expectEqual(null, status.context);

    var priced = test_model;
    priced.cost = .{ .input = 1000, .output = 1000 };
    try replaceWith(arena, harness.agent, try arena.dupe(models.Entry, &.{priced}), "");
    try harness.log.waitFor(.models, 1);
    try harness.agent.fillUsage(arena, &status);
    try testing.expectApproxEqAbs(@as(f64, 0.009), status.cost.usd, 1e-12);
    try testing.expectEqual(0, status.cost.unpriced);
}

test "an interrupted request and a failed request still report their usage" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var harness: Harness = undefined;
    try harness.initWith(&.{
        .{ .text = &.{"par"}, .usage = .{ .input = 30, .output = 3 }, .wait_for_abort = true },
        .{ .usage = .{ .input = 40, .output = 4 }, .fail = error.Provider },
    }, &priced_model);
    defer harness.deinit();

    try harness.submit("first");
    try harness.log.waitFor(.text_delta, 1);
    try harness.interrupt();
    try harness.log.waitFor(.agent_end, 1);
    try harness.run("second");

    const reports = try harness.usage(arena);
    try testing.expectEqual(@as(usize, 2), reports.len);
    try testing.expectEqual(provider.Usage{ .input = 30, .output = 3 }, reports[0].request);
    try testing.expectEqual(provider.Usage{ .input = 70, .output = 7 }, reports[1].session.map.get("fake/priced").?);
}

test "prompts queued during the last reply of a run start one run together in the same busy period" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var harness: Harness = undefined;
    try harness.init(&.{
        .{ .text = &.{"one"}, .hold = true },
        .{ .text = &.{"two"} },
    });
    defer harness.deinit();

    try harness.submit("first");
    try harness.log.waitFor(.text_delta, 1);
    try harness.submit("second");
    try harness.submit("third");
    harness.script.release();
    try harness.log.waitFor(.agent_end, 1);

    try testing.expectEqualSlices(Tag, &.{ .response, .agent_start, .prompt_start, .text_delta, .response, .response, .prompt_start, .prompt_start, .text_delta, .agent_end }, try harness.log.tags(arena));
    try testing.expectEqual(protocol.core.Response{ .id = 2, .outcome = .{ .result = .submit } }, harness.log.events.items[4].response);
    try testing.expectEqual(2, harness.script.requests.items.len);
    try expectMessages(&.{
        .{ .user = "first" },
        .{ .assistant = .{ .text = "one", .tool_calls = &.{} } },
        .{ .user = "second" },
        .{ .user = "third" },
    }, harness.request(1).messages);
}

/// A tool that holds its call until `go` is set.
const Blocker = struct {
    entered: std.Io.Event = .unset,
    go: std.Io.Event = .unset,

    fn execute(tool: *const tools.Tool, _: tools.Context, arena: std.mem.Allocator, _: []const u8) tools.Result {
        const self: *Blocker = @ptrCast(@alignCast(tool.ctx.?));
        self.entered.set(testing.io);
        self.go.waitUncancelable(testing.io);
        return tools.plainResult(arena, "blocked", false);
    }

    fn registry(self: *Blocker, arena: std.mem.Allocator) !Registry {
        var builder: Registry.Builder = try .init(arena);
        try builder.register(.{ .name = "block", .description = "Blocks.", .parameters_json = "{\"type\":\"object\"}", .ctx = self, .execute = execute });
        return builder.registry();
    }
};

/// A tool that sets the activity text, then waits like `Blocker`.
const Stating = struct {
    entered: std.Io.Event = .unset,
    go: std.Io.Event = .unset,

    fn execute(tool: *const tools.Tool, ctx: tools.Context, arena: std.mem.Allocator, _: []const u8) tools.Result {
        const self: *Stating = @ptrCast(@alignCast(tool.ctx.?));
        if (ctx.activity) |activity| activity.set(activity.ctx, "Reading tests");
        self.entered.set(testing.io);
        self.go.waitUncancelable(testing.io);
        return tools.plainResult(arena, "ok", false);
    }
};

test "a tool sets the activity text of the run, which the next run does not keep, and a UI hears it, also one that attaches" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    var stating: Stating = .{};
    var builder: Registry.Builder = try .init(arena_state.allocator());
    try builder.register(.{ .name = "status", .description = "", .parameters_json = "{\"type\":\"object\"}", .ctx = &stating, .execute = Stating.execute });
    const registry = builder.registry();
    var options = testOptions(&.{});
    options.registry = &registry;
    options.widgets = .{ .footerFn = noFooter, .editorFn = statusEditor };
    var harness: Harness = undefined;
    try harness.initOptions(&.{
        .{ .calls = &.{toolCall("call-1", "status", "{}")}, .finish = .tool_calls },
        .{ .text = &.{"done"} },
        .{ .text = &.{"partial"}, .wait_for_abort = true },
    }, options);
    defer harness.deinit();
    defer stating.go.set(testing.io);
    harness.log.skip = null;

    try harness.submit("go");
    try stating.entered.waitTimeout(testing.io, within);
    try expectWidget(&harness.log, widgets.editor, "Reading tests");
    try expectActivity(&harness.log, "Reading tests");
    stating.go.set(testing.io);
    try expectWidget(&harness.log, widgets.editor, "idle");
    try expectActivity(&harness.log, null);

    try harness.submit("again");
    try expectWidget(&harness.log, widgets.editor, "Working");

    try harness.send(.detach);
    try harness.log.waitFor(.response, harness.log.count(.response) + 1);
    var next: EventLog = .{ .skip = helpers.isWidgetless };
    defer next.deinit();
    try harness.sendFrom(next.sink(), .{ .attach = .{} });
    try next.waitFor(.response, 1);
    try expectActivity(&next, "Working");
    try testing.expect(harness.agent.trigger("interrupt"));
    try harness.sendFrom(next.sink(), .detach);
    try next.waitFor(.response, 2);
}

test "prompts submitted during a call join the next request of the same run, in order" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var journal: sessions.Journal = undefined;
    try journal.create(testing.io, tmp.dir, session_id, "/work");
    defer journal.close();
    var blocker: Blocker = .{};
    const registry = try blocker.registry(arena);
    var options = testOptions(&.{});
    options.registry = &registry;
    options.journal = &journal;
    var harness: Harness = undefined;
    try harness.initOptions(&.{
        .{ .calls = &.{toolCall("call-1", "block", "{}")}, .finish = .tool_calls },
        .{ .text = &.{"steered"} },
    }, options);
    defer harness.deinit();
    defer blocker.go.set(testing.io);

    try harness.submit("go");
    try blocker.entered.waitTimeout(testing.io, within);
    try harness.submit("left");
    try harness.submit("right");
    blocker.go.set(testing.io);
    try harness.log.waitFor(.agent_end, 1);

    try testing.expectEqualSlices(Tag, &.{ .response, .agent_start, .prompt_start, .tool_call, .tool_start, .response, .response, .tool_result, .prompt_start, .prompt_start, .text_delta, .agent_end }, try harness.log.tags(arena));
    try testing.expectEqual(2, harness.script.requests.items.len);
    const sent = harness.request(1).messages;
    try testing.expectEqual(5, sent.len);
    try testing.expectEqualStrings("blocked", sent[2].tool_result.text);
    try testing.expectEqualStrings("left", sent[3].user);
    try testing.expectEqualStrings("right", sent[4].user);

    harness.agent.stop();
    const text = try tmp.dir.readFileAlloc(testing.io, session_id ++ ".jsonl", arena, .limited(1 << 20));
    const file = try sessions.read(arena, text);
    try testing.expectEqual(7, file.path.len);
    try testing.expectEqualStrings("go", file.path[0].user.text);
    try testing.expect(file.path[1] == .selection);
    try testing.expect(file.path[3] == .tool_result);
    try testing.expectEqualStrings("left", file.path[4].user.text);
    try testing.expectEqualStrings("right", file.path[5].user.text);
    try testing.expectEqualStrings("steered", file.path[6].assistant.text);
}

test "an interrupt during a call returns the prompts that wait for its next request" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var blocker: Blocker = .{};
    const registry = try blocker.registry(arena);
    var options = testOptions(&.{});
    options.registry = &registry;
    var harness: Harness = undefined;
    try harness.initOptions(&.{.{ .calls = &.{toolCall("call-1", "block", "{}")}, .finish = .tool_calls }}, options);
    defer harness.deinit();
    defer blocker.go.set(testing.io);

    try harness.submit("go");
    try blocker.entered.waitTimeout(testing.io, within);
    try harness.submit("left");
    try harness.submit("right");
    try harness.interrupt();
    blocker.go.set(testing.io);
    try harness.log.waitFor(.agent_end, 1);

    try testing.expectEqual(1, harness.log.count(.prompt_start));
    try testing.expectEqual(1, harness.script.requests.items.len);
    const returned = for (harness.log.events.items) |event| {
        if (event == .prompts_returned) break event.prompts_returned;
    } else return error.TestUnexpectedResult;
    try testing.expectEqual(2, returned.count);
    try testing.expectEqualStrings("left\n\nright", returned.text);
}

test "recall gives the prompts that wait back to the editor, and the run goes on" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var blocker: Blocker = .{};
    const registry = try blocker.registry(arena);
    var options = testOptions(&.{});
    options.registry = &registry;
    var harness: Harness = undefined;
    try harness.initOptions(&.{
        .{ .calls = &.{toolCall("call-1", "block", "{}")}, .finish = .tool_calls },
        .{ .text = &.{"done"} },
    }, options);
    defer harness.deinit();
    defer blocker.go.set(testing.io);

    try harness.submit("go");
    try blocker.entered.waitTimeout(testing.io, within);
    try testing.expect(!harness.agent.trigger("recall"));
    try harness.submit("left");
    try harness.submit("right");
    try testing.expect(harness.agent.trigger("recall"));
    try harness.log.waitFor(.prompts_returned, 1);
    blocker.go.set(testing.io);
    try harness.log.waitFor(.agent_end, 1);

    try testing.expectEqual(1, harness.log.count(.prompt_start));
    try testing.expectEqual(0, harness.log.count(.notice));
    try testing.expectEqual(2, harness.script.requests.items.len);
    try testing.expectEqualStrings("blocked", harness.request(1).messages[2].tool_result.text);
    const returned = for (harness.log.events.items) |event| {
        if (event == .prompts_returned) break event.prompts_returned;
    } else return error.TestUnexpectedResult;
    try testing.expectEqual(2, returned.count);
    try testing.expectEqualStrings("left\n\nright", returned.text);
    try testing.expect(!harness.agent.trigger("recall"));
}

test "a full queue refuses a prompt" {
    var harness: Harness = undefined;
    try harness.init(&.{.{ .text = &.{"a"}, .hold = true }});
    defer harness.deinit();
    try harness.submit("running");
    try harness.log.waitFor(.text_delta, 1);

    for (0..max_queued) |_| try harness.submit("queued");
    try harness.submit("refused");
    const events = harness.log.events.items;
    var queued: usize = 0;
    for (events) |message| queued += @intFromBool(message == .response and message.response.outcome == .result and message.response.outcome.result == .submit);
    try testing.expectEqual(max_queued + 1, queued);
    try testing.expect(events[events.len - 1].response.outcome.err.code == .refused);
}

test "an interrupt returns the queued prompts in order and runs none of them" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var harness: Harness = undefined;
    try harness.init(&.{.{ .text = &.{"par"}, .wait_for_abort = true }});
    defer harness.deinit();

    try harness.submit("first");
    try harness.log.waitFor(.text_delta, 1);
    try harness.submit("second");
    try harness.submit("  ");
    try harness.submit("third");
    try harness.interrupt();
    try harness.log.waitFor(.agent_end, 1);

    try testing.expectEqualSlices(Tag, &.{ .response, .agent_start, .prompt_start, .text_delta, .response, .response, .response, .response, .notice, .prompts_returned, .agent_end }, try harness.log.tags(arena));
    const returned = harness.log.events.items[9].prompts_returned;
    try testing.expectEqual(3, returned.count);
    try testing.expectEqualStrings("second\n\nthird", returned.text);
    try testing.expectEqual(1, harness.script.requests.items.len);
}

test "stopping the agent drops the queued prompts" {
    var harness: Harness = undefined;
    try harness.init(&.{.{ .text = &.{"a"}, .wait_for_abort = true }});
    defer harness.deinit();

    try harness.submit("first");
    try harness.submit("second");
    try harness.log.waitFor(.text_delta, 1);
    harness.agent.stop();
    try testing.expectEqual(@as(usize, 1), harness.script.requests.items.len);
}

test "stopping the agent during a run ends the run" {
    var harness: Harness = undefined;
    try harness.init(&.{.{ .text = &.{"par"}, .wait_for_abort = true }});
    defer harness.deinit();

    try harness.submit("go");
    try harness.log.waitFor(.text_delta, 1);
    harness.agent.stop();
    try harness.log.waitFor(.agent_end, 1);
    try testing.expectEqual(Notice.Kind.interrupted, harness.log.events.items[4].notice.kind);
}

test "an event with bytes that are not UTF-8 reaches the user, the provider and the session file as text" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var journal: sessions.Journal = undefined;
    try journal.create(testing.io, tmp.dir, session_id, "/work");
    defer journal.close();
    var options = testOptions(&.{});
    options.journal = &journal;
    var harness: Harness = undefined;
    try harness.initOptions(&.{.{ .text = &.{"seen"} }}, options);
    defer harness.deinit();

    harness.agent.raise("ba\xffsh", "job \xff ended \xe2\x82");
    try harness.log.waitFor(.agent_end, 1);
    harness.agent.stop();

    const shown = harness.log.events.items[0].event;
    try testing.expectEqualStrings("ba\u{FFFD}sh", shown.source);
    try testing.expectEqualStrings("job \u{FFFD} ended \u{FFFD}", shown.text);
    const body = try @import("providers/http.zig").bodyOf(@import("providers/chat_completions.zig"), arena, .{
        .system = "system",
        .messages = harness.request(0).messages,
        .tools = &.{},
        .model = &test_model,
    });
    const sent = body.get("messages").?.array.items;
    try testing.expectEqualStrings("<event source=\"ba\u{FFFD}sh\">job \u{FFFD} ended \u{FFFD}</event>", sent[sent.len - 1].object.get("content").?.string);
    const text = try tmp.dir.readFileAlloc(testing.io, session_id ++ ".jsonl", arena, .limited(1 << 20));
    const file = try sessions.read(arena, text);
    try testing.expectEqualStrings("job \u{FFFD} ended \u{FFFD}", file.path[0].event.text);
}

fn eventTag(message: Message) ?[]const u8 {
    return switch (message) {
        .event => |event| event.text,
        else => null,
    };
}

test "an event wakes an idle agent, which hears it as an event and not as a prompt" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var harness: Harness = undefined;
    try harness.init(&.{.{ .text = &.{"seen"} }});
    defer harness.deinit();

    harness.agent.raise("bash", "job 1 ended");
    try harness.log.waitFor(.agent_end, 1);
    try testing.expectEqualSlices(Tag, &.{ .event, .agent_start, .text_delta, .agent_end }, try harness.log.tags(arena));
    try testing.expectEqualStrings("bash", harness.log.events.items[0].event.source);
    try testing.expectEqualStrings("job 1 ended", harness.log.events.items[0].event.text);
    const sent = harness.request(0).messages;
    try testing.expectEqual(1, sent.len);
    try testing.expectEqualStrings("bash", sent[0].event.source);
    try testing.expectEqualStrings("job 1 ended", sent[0].event.text);
}

const Raiser = struct {
    agent: *Agent = undefined,
    /// Raises an event when a run ends, once.
    at_end: bool = false,

    fn execute(tool: *const tools.Tool, _: tools.Context, arena: std.mem.Allocator, _: []const u8) tools.Result {
        const self: *Raiser = @ptrCast(@alignCast(tool.ctx.?));
        self.agent.raise("test", "it happened");
        return tools.plainResult(arena, "raised", false);
    }

    fn hook(self: *Raiser) @import("registry.zig").Hook {
        return .{ .name = "raiser", .ctx = self, .run_end = end };
    }

    fn end(ctx: ?*anyopaque) anyerror!void {
        const self: *Raiser = @ptrCast(@alignCast(ctx.?));
        if (!self.at_end) return;
        self.at_end = false;
        self.agent.raise("test", "after the end");
    }
};

test "an event during a run reaches the model in the same run, after the result of the call that raised it" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var raiser: Raiser = .{};
    var builder: Registry.Builder = try .init(arena);
    try builder.register(.{ .name = "raise", .description = "Raises.", .parameters_json = "{\"type\":\"object\"}", .ctx = &raiser, .execute = Raiser.execute });
    const registry = builder.registry();
    var options = testOptions(&.{});
    options.registry = &registry;
    var harness: Harness = undefined;
    // The event reaches the owner while the runner goes on, so it joins the
    // next request, or, when it comes after that, one more.
    try harness.initOptions(&.{
        .{ .calls = &.{toolCall("call-1", "raise", "{}")}, .finish = .tool_calls },
        .{ .text = &.{"done"} },
        .{ .text = &.{"heard"} },
    }, options);
    defer harness.deinit();
    raiser.agent = harness.agent;

    try harness.run("go");
    const requests = harness.script.requests.items.len;
    try testing.expect(requests == 2 or requests == 3);
    const sent = harness.request(requests - 1).messages;
    try testing.expectEqualStrings("raised", sent[2].tool_result.text);
    // The last message is the event: it came after the result, and the model answers it.
    try testing.expectEqualStrings("it happened", eventTag(sent[sent.len - 1]).?);
    try testing.expectEqual(1, harness.log.count(.agent_end));
}

test "an event that comes as a run ends starts another request" {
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
    try harness.initOptions(&.{ .{ .text = &.{"first"} }, .{ .text = &.{"woke"} } }, options);
    defer harness.deinit();
    raiser.agent = harness.agent;

    try harness.submit("go");
    try harness.log.waitFor(.text_delta, 2);
    try harness.log.waitFor(.agent_end, 1);
    const sent = harness.request(1).messages;
    try testing.expectEqualStrings("after the end", eventTag(sent[sent.len - 1]).?);
}

test "after an interrupt, an event waits for the next prompt and comes before it" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var harness: Harness = undefined;
    try harness.init(&.{ .{ .text = &.{"slow"}, .wait_for_abort = true }, .{ .text = &.{"next"} } });
    defer harness.deinit();

    try harness.submit("go");
    try harness.log.waitFor(.text_delta, 1);
    try harness.interrupt();
    try harness.log.waitFor(.agent_end, 1);
    harness.agent.raise("bash", "job 1 ended");
    try harness.log.waitFor(.event, 1);
    // No run starts for it.
    std.Io.sleep(testing.io, .fromMilliseconds(100), .awake) catch {};
    try testing.expectEqual(1, harness.log.count(.agent_start));

    try harness.run("next");
    const sent = harness.request(1).messages;
    try testing.expectEqualStrings("job 1 ended", eventTag(sent[sent.len - 2]).?);
    try testing.expectEqualStrings("next", sent[sent.len - 1].user);
    _ = arena;
}
