//! A session's state and its turn's commands. A child agent's session nests its
//! tool calls under its parent call. It returns errors as tool results instead
//! of notices.

const std = @import("std");

const Latch = @import("../base/Latch.zig");
const Locked = @import("../base/locked.zig").Locked;
const logging = @import("../base/log.zig");
const deep = @import("../base/owned.zig");
const trace = @import("../base/trace.zig");
const tripwire = @import("../base/tripwire.zig");
const agents = @import("../prompt/agents.zig");
const system_prompt = @import("../prompt/prompt.zig");
const actions = @import("../protocol/actions.zig");
const meter = @import("../protocol/meter.zig");
const protocol = @import("../protocol/protocol.zig");
const models = @import("../providers/models.zig");
const provider = @import("../providers/provider.zig");
const Journal = @import("../session/Journal.zig");
const image_size = @import("../tools/image_size.zig");
const HookCall = @import("../tools/registry.zig").Call;
const DirectoryChange = @import("../tools/registry.zig").DirectoryChange;
const HookPrompt = @import("../tools/registry.zig").Prompt;
const Registry = @import("../tools/registry.zig").Registry;
const tools = @import("../tools/tools.zig");
const compaction = @import("compaction.zig");
const Core = @import("core.zig").Core;
const DeferredContent = @import("DeferredContent.zig");
const PartialObject = @import("partial_json.zig").PartialObject;
const Place = @import("Place.zig");
const Turn = @import("Turn.zig");
const Vars = @import("Vars.zig");

const log = logging.Scoped(.session);
const Block = protocol.Block;
const Notice = protocol.Notice;

const Message = provider.Message;
const ToolCall = provider.ToolCall;

const assert = std.debug.assert;

const Session = @This();
const ClientSink = protocol.Sink(protocol.Message);

/// How long a request waits for the tools of servers that still connect.
const tools_wait: std.Io.Duration = .fromSeconds(5);

/// Self-contained prompt snapshot from the root session's last real request,
/// reused for byte-identical idle cache-warming pings.
pub const LastPrompt = struct {
    arena: ?std.heap.ArenaAllocator = null,
    system: []const u8 = "",
    system_static_len: usize = 0,
    tools: tools.Set = .empty,

    pub fn save(
        self: *LastPrompt,
        gpa: std.mem.Allocator,
        system: []const u8,
        system_static_len: usize,
        tool_set: tools.Set,
    ) void {
        self.clear();
        self.* = clone(gpa, system, system_static_len, tool_set) catch return;
    }

    fn clone(
        gpa: std.mem.Allocator,
        system: []const u8,
        system_static_len: usize,
        tool_set: tools.Set,
    ) std.mem.Allocator.Error!LastPrompt {
        var arena_state: std.heap.ArenaAllocator = .init(gpa);
        errdefer arena_state.deinit();
        const arena = arena_state.allocator();
        const system_copy = try arena.dupe(u8, system);
        const tools_copy = try Core.dupeToolSet(arena, tool_set);
        return .{
            .arena = arena_state,
            .system = system_copy,
            .system_static_len = system_static_len,
            .tools = tools_copy,
        };
    }

    pub fn clear(self: *LastPrompt) void {
        if (self.arena) |*arena| arena.deinit();
        self.* = .{};
    }

    pub fn deinit(self: *LastPrompt) void {
        self.clear();
        self.* = undefined;
    }
};

pub const HistoryState = struct {
    history: Journal.History = .empty,
    /// Nested tool_call and tool_result entries held in memory when no journal
    /// records them (`--no-session`, live ephemeral agents, or write failure).
    nested: std.ArrayList(Journal.Snapshot) = .empty,
    has_nested: bool = false,
    /// Next entry id when no journal records the session (or after a write error).
    next_id: u32 = 0,
    /// Whether `history` holds the history.
    loaded: bool = true,
};

core: *Core,
/// Guards mutations and cross-task snapshots of `history`, `nested`, `next_id`, and `loaded`.
history_state: Locked(HistoryState) = .init(.{}),
/// Running history queries. While it is above zero, the history stays loaded
/// and the session is not freed. Guarded by `Core.status`.
history_readers: u32 = 0,
/// `unload` found running queries. Guarded by `Core.status`.
unload_deferred: bool = false,
/// Append-only line index of `journal` for incremental history queries.
history_index: Locked(Journal.HistoryIndex) = .init(.{}),
/// The file that records the session, which the session owns. It is
/// allocated with the core's `gpa`. Null when the session is not recorded.
journal: ?*Journal = null,
posts: std.ArrayList(Journal.Post) = .empty,
/// A write to `journal` failed, so the session writes no more to it.
unrecorded: std.atomic.Value(bool) = .init(false),
journaled: ?struct { model: []const u8, wanted: protocol.Level } = null,
/// The working directory that the journal holds last. Null until the first
/// request, which takes the directory where the session began. Owned by
/// `core.gpa`.
journaled_cwd: ?[]u8 = null,
/// The context of the last request, or a guess after a compaction.
context_tokens: u64 = 0,
/// Prompt token count (`input + cache_read + cache_write`) of the last real request.
last_prefix_tokens: u64 = 0,
/// System prompt and direct tools sent on the root session's last real request.
last_prompt: LastPrompt = .{},
used: meter.Used = .{},
agent_used: meter.Used = .{},
/// USD that the agent and the agents below it spent since the core started, at
/// the price of each request's time. Guarded by `core.status`.
spent_usd: f64 = 0,
/// The agent's last request that reported usage. Null until one did.
/// Guarded by `core.status`.
last: ?Core.Last = null,
/// The agent the session runs. Null for the core's root agent.
agent: ?*const agents.Definition = null,
/// The model and level of the next request. Guarded by `core.status`.
selection: Core.Selection,
/// The actions that the agent can run now: core actions first, then
/// extension actions. Guarded by `core.status`, owned by `core.gpa`.
available: []actions.Available = &.{},
/// How many of `available` are core actions. Guarded by `core.status`.
core_actions: usize = 0,
/// The running calls and their actions, in the order they started.
/// Guarded by `core.status`, owned by `core.gpa`.
running_calls: []const Core.RunningCall = &.{},
/// Ends the session's run.
abort: Latch = .{},
/// Per-call stop and detach signals for the currently running batch.
call_controls: CallControls = .{},
/// The agent's protocol id, `<session id>/<number>`, or the session id for
/// the root. Set when the session is made and never changed.
id: []const u8,
number: u32 = 0,
/// The id of the agent whose call started this one. Null for the root.
caller: ?[]const u8 = null,
/// The wire id of the call that started the agent. Empty for the root.
call_id: []const u8 = "",
/// How many agents sit above the session's agent. The root session is at 0.
depth: u32 = 0,
/// The current step of the agent's work, from 1. 0 before the first step.
step: u32 = 0,
/// USD spent on the agent's work before the current step.
work_cost: f64 = 0,
/// Unix milliseconds when this session was last active, loaded from its journal.
last_active_ms: i64 = 0,
/// A child agent session's last problem, for its result.
problem: std.ArrayList(u8) = .empty,
/// Whether the UI shows nothing of the session.
quiet: bool = false,
/// Whether UIs leave the agent out of their lists of agents.
hidden: bool = false,
lifetime: Lifetime = .session,
/// Usage that no journal on disk holds yet. Empty when `lifetime` is
/// `.session`. Guarded by `core.status`.
unsaved_used: meter.Used = .{},
/// The title of the agent, for the user. Guarded by `core.status`,
/// owned by `core.gpa`.
title: []u8 = &.{},
/// Whether `title` changed since it was last written to `journal`. Guarded by
/// `core.status`.
title_dirty: bool = false,
/// The agent's variables. They stay while its history is unloaded.
vars: Vars,
restart_interrupted: std.atomic.Value(bool) = .init(false),
/// Takes the session's messages for clients. Null uses the core's sink.
out: ?ClientSink = null,
/// The data of the turn in progress. Null between turns.
turn_context: ?TurnContext = null,
/// The calls that run now.
batch: ?Batch = null,
/// Memory that lasts as long as the session, such as its agent and `id`.
memory: std.heap.ArenaAllocator,
/// The place of the session's working directory, which the session uses.
place: *Place,
/// The places that a cd left, which the session uses until it ends.
left: std.ArrayList(*Place) = .empty,

/// How long an agent stays in the tree.
pub const Lifetime = enum {
    /// As long as the session. Its journal is on disk.
    session,
    /// Until its work ends.
    work,
    /// As long as the agent above it, which does not last for the session.
    parent,
};

pub const Options = struct {
    /// The id of the agent whose call starts the session.
    caller: []const u8,
    /// The wire id of that call.
    call_id: []const u8,
    /// How many agents sit above the session's agent.
    depth: u32,
    quiet: bool,
    hidden: bool,
    lifetime: Lifetime,
    title: []const u8,
    agent: agents.Definition,
    selection: Core.Selection,
    /// The place of the caller's session.
    place: *Place,
};

pub const RestoreOptions = struct {
    number: u32,
    /// The id of the agent whose call started it.
    caller: []const u8,
    call_id: []const u8,
    depth: u32,
    quiet: bool,
    hidden: bool,
    title: []const u8,
    agent: agents.Definition,
    selection: Core.Selection,
    /// The place of the caller's session.
    place: *Place,
    /// The closed file of the session.
    file: *Journal,
    /// What the file holds.
    loaded: *const Journal.Loaded,
};

fn initChild(core: *Core, options: anytype) error{OutOfMemory}!*Session {
    const gpa = core.gpa;
    const self = try gpa.create(Session);
    errdefer gpa.destroy(self);
    core.enter(options.place);
    self.* = .{
        .core = core,
        .id = "",
        .selection = options.selection,
        .depth = options.depth,
        .quiet = options.quiet,
        .hidden = options.hidden,
        .vars = .init(gpa, core.io),
        .memory = .init(gpa),
        .place = options.place,
    };
    errdefer self.deinit();
    const memory = self.memory.allocator();
    self.caller = try memory.dupe(u8, options.caller);
    self.call_id = try memory.dupe(u8, options.call_id);
    self.title = try gpa.dupe(u8, options.title);
    const agent = try memory.create(agents.Definition);
    agent.* = try options.agent.dupe(memory);
    self.agent = agent;
    return self;
}

pub const create_tw = tripwire.Module(enum {
    append_session,
}, error{OutOfMemory});

/// Starts the session of a new child agent and adds it to the core's
/// sessions. `destroy` frees it.
pub fn create(core: *Core, options: Options) error{OutOfMemory}!*Session {
    const gpa = core.gpa;
    const self = try initChild(core, options);
    errdefer {
        self.deinit();
        gpa.destroy(self);
    }
    self.lifetime = options.lifetime;
    try self.assignId();
    const status_guard = core.status.lock(core.io);
    defer status_guard.unlock(core.io);
    try create_tw.check(.append_session);
    try status_guard.value.sessions.append(gpa, self);
    return self;
}

/// Makes the session of a child agent from its file, without its history,
/// and adds it to `core.status`. It runs in the file's last working
/// directory. Takes ownership of `options.file`. `load` reads the history.
pub fn restore(core: *Core, options: RestoreOptions) error{OutOfMemory}!*Session {
    const gpa = core.gpa;
    const self = try initChild(core, options);
    errdefer {
        self.deinit();
        gpa.destroy(self);
    }
    self.number = options.number;
    self.history_state.inner.loaded = false;
    self.history_state.inner.has_nested = options.loaded.has_nested;
    self.last_active_ms = options.loaded.last_time_ms;
    self.used = try meter.cloneUsed(gpa, options.loaded.used);
    self.agent_used = try meter.cloneUsed(gpa, options.loaded.used);
    if (options.loaded.last_request) |last| {
        const window = window: {
            const status_guard = core.status.lock(core.io);
            defer status_guard.unlock(core.io);
            const index = models.indexOf(status_guard.value.models, last.model) orelse break :window 0;
            break :window status_guard.value.models[index].context_window;
        };
        self.keepLast(last.model, last.usage, .{ .tokens = last.usage.total(), .window = window });
    }
    try self.vars.seedFromJson(options.loaded.agent_vars);
    self.id = try self.memory.allocator().print("{s}/{d}", .{ self.core.id, self.number });
    const saved_cwd = options.loaded.cwd orelse if (options.loaded.header_cwd.len > 0)
        options.loaded.header_cwd
    else
        null;
    if (saved_cwd) |cwd| {
        // ziglint-ignore: Z026
        self.moveTo(cwd) catch {};
        self.setJournaledCwd(self.place.cwd);
    }
    const status_guard = core.status.lock(core.io);
    defer status_guard.unlock(core.io);
    try status_guard.value.sessions.ensureUnusedCapacity(gpa, 1);
    self.useFile(options.file);
    status_guard.value.sessions.appendAssumeCapacity(self);
    return self;
}

/// Whether the session holds its history. Callable from any task.
pub fn isLoaded(self: *Session) bool {
    const history_guard = self.history_state.lock(self.core.io);
    defer history_guard.unlock(self.core.io);
    return history_guard.value.loaded;
}

/// Whether a history query runs. Callable from any task.
pub fn readingHistory(self: *const Session) bool {
    const status_guard = self.core.status.lock(self.core.io);
    defer status_guard.unlock(self.core.io);
    return self.history_readers > 0;
}

/// Returns true when a history query runs and marks the session so
/// `endHistoryRead` posts `history_released` once the last query finishes.
pub fn deferIfReadingHistory(self: *Session) bool {
    const status_guard = self.core.status.lock(self.core.io);
    defer status_guard.unlock(self.core.io);
    if (self.history_readers == 0) return false;
    self.unload_deferred = true;
    return true;
}

/// Removes `self` from the core's sessions when no history query runs.
/// When a query runs, marks the session so `endHistoryRead` posts
/// `history_released` once it finishes and returns false.
pub fn tryDetach(self: *Session) bool {
    const core = self.core;
    const status_guard = core.status.lock(core.io);
    defer status_guard.unlock(core.io);
    if (self.history_readers > 0) {
        self.unload_deferred = true;
        return false;
    }
    if (std.mem.findScalar(*Session, status_guard.value.sessions.items, self)) |index| {
        _ = status_guard.value.sessions.orderedRemove(index);
    }
    return true;
}

/// Frees a session already detached by `tryDetach` without blocking.
pub fn destroyDetached(self: *Session) void {
    const core = self.core;
    {
        const status_guard = core.status.lock(core.io);
        defer status_guard.unlock(core.io);
        assert(self.history_readers == 0);
        assert(std.mem.findScalar(*Session, status_guard.value.sessions.items, self) == null);
    }
    self.deinit();
    core.gpa.destroy(self);
}

/// Whether `unload` can free the history: the session of a child agent
/// whose file holds its history.
pub fn canUnload(self: *const Session) bool {
    const journal = self.journal orelse return false;
    return self.history_state.inner.loaded and self.number > 0 and !self.unrecorded.load(.acquire) and
        journal.hasFile() and self.core.session_dir != null;
}

/// Frees the history and closes the file. `load` reads them again. While
/// history queries run, it keeps both, and the loop receives
/// `history_released` when the last query ends.
pub fn unload(self: *Session) void {
    assert(self.canUnload());
    assert(self.turn_context == null);
    assert(self.batch == null);
    const io = self.core.io;
    const status_guard = self.core.status.lock(io);
    defer status_guard.unlock(io);
    if (self.history_readers > 0) {
        self.unload_deferred = true;
        return;
    }
    const history_guard = self.history_state.lock(io);
    defer history_guard.unlock(io);
    Journal.deinitHistory(self.core.gpa, &history_guard.value.history);
    history_guard.value.history = .empty;
    for (history_guard.value.nested.items) |snap| Journal.deinitSnapshot(self.core.gpa, snap);
    history_guard.value.nested.clearRetainingCapacity();
    history_guard.value.has_nested = false;
    Journal.freePostItems(self.core.gpa, self.posts.items);
    self.posts.clearRetainingCapacity();
    {
        const index_guard = self.history_index.lock(io);
        defer index_guard.unlock(io);
        index_guard.value.release(self.core.gpa);
    }
    self.journal.?.close();
    history_guard.value.loaded = false;
}

/// Opens the file again and reads the history from it.
pub fn load(self: *Session) !void {
    assert(!self.history_state.inner.loaded);
    const core = self.core;
    const journal = self.journal.?;
    {
        const status_guard = core.status.lock(core.io);
        defer status_guard.unlock(core.io);
        var loaded = try journal.openAgent(core.gpa, core.io, core.session_dir.?, core.id, self.number, null);
        errdefer journal.close();
        defer loaded.deinit(core.gpa);
        var cloned: std.ArrayList(Journal.Post) = .empty;
        errdefer {
            Journal.freePostItems(core.gpa, cloned.items);
            cloned.deinit(core.gpa);
        }
        try cloned.ensureTotalCapacity(core.gpa, loaded.posts.len);
        for (loaded.posts) |post| cloned.appendAssumeCapacity(try Journal.dupePost(core.gpa, post));
        const history_guard = self.history_state.lock(core.io);
        defer history_guard.unlock(core.io);
        Journal.freePostItems(core.gpa, self.posts.items);
        self.posts.deinit(core.gpa);
        self.posts = cloned;
        history_guard.value.history = loaded.history.toMultiArrayList();
        loaded.history = .empty;
        for (history_guard.value.nested.items) |snap| Journal.deinitSnapshot(core.gpa, snap);
        history_guard.value.nested.clearRetainingCapacity();
        history_guard.value.has_nested = loaded.has_nested;
        history_guard.value.next_id = nextId(history_guard.value.history.slice(), journal);
        history_guard.value.loaded = true;
    }
    self.flushTitle();
    self.flushVars();
}

/// Takes a session that `create` started out of the core's sessions, waits
/// for its running history queries, and frees it.
pub fn destroy(self: *Session) void {
    const core = self.core;
    {
        const status_guard = core.status.lock(core.io);
        defer status_guard.unlock(core.io);
        const index = std.mem.findScalar(*Session, status_guard.value.sessions.items, self).?;
        _ = status_guard.value.sessions.orderedRemove(index);
        while (self.history_readers > 0) status_guard.waitUncancelable(core.io);
    }
    self.deinit();
    core.gpa.destroy(self);
}

pub fn deinit(self: *Session) void {
    const gpa = self.core.gpa;
    self.call_controls.clear(gpa, self.core.io, &self.abort);
    Journal.deinitHistory(gpa, &self.history_state.inner.history);
    for (self.history_state.inner.nested.items) |snap| Journal.deinitSnapshot(gpa, snap);
    self.history_state.inner.nested.deinit(gpa);
    deep.deinit(gpa, self.available);
    deep.deinit(gpa, self.running_calls);
    self.problem.deinit(gpa);
    meter.freeUsed(gpa, &self.used);
    meter.freeUsed(gpa, &self.agent_used);
    meter.freeUsed(gpa, &self.unsaved_used);
    if (self.last) |last| gpa.free(last.model);
    if (self.journaled_cwd) |cwd| gpa.free(cwd);
    gpa.free(self.title);
    Journal.freePostItems(gpa, self.posts.items);
    self.posts.deinit(gpa);
    self.useFile(null);
    self.history_index.inner.deinit(gpa);
    self.last_prompt.deinit();
    self.vars.deinit();
    self.memory.deinit();
    self.core.leave(self.place);
    for (self.left.items) |place| self.core.leave(place);
    self.left.deinit(self.core.gpa);
    self.* = undefined;
}

/// Writes any pending title change to `journal`. Called only by the task that
/// currently owns this session.
pub fn flushTitle(self: *Session) void {
    if (!self.history_state.inner.loaded) return;
    const gpa = self.core.gpa;
    const text = blk: {
        const status_guard = self.core.status.lock(self.core.io);
        defer status_guard.unlock(self.core.io);
        if (!self.title_dirty) return;
        self.title_dirty = false;
        break :blk gpa.dupe(u8, self.title) catch return;
    };
    defer gpa.free(text);
    const file = self.journal orelse return;
    if (self.unrecorded.load(.acquire)) return;
    self.keep(file.setTitle(text));
}

/// Writes pending persisted variables, and the root's chosen transcription
/// model, to `journal`. Called only by the task that currently owns this
/// session.
pub fn flushVars(self: *Session) void {
    if (self.isRoot()) {
        if (self.core.currentVars()) |vars| self.recordVars(.session, vars);
        self.recordTranscriptionModel();
    }
    self.recordVars(.agent, &self.vars);
}

fn recordTranscriptionModel(self: *Session) void {
    if (!self.history_state.inner.loaded) return;
    const file = self.recorder() orelse return;
    const gpa = self.core.gpa;
    const chosen = (self.core.takeTranscriptionChoice(gpa) catch return) orelse return;
    defer gpa.free(chosen);
    self.keep(file.setTranscriptionModel(chosen));
}

fn recordVars(self: *Session, scope: Journal.Var.Scope, vars: *Vars) void {
    if (!self.history_state.inner.loaded) return;
    const file = self.recorder() orelse return;
    const gpa = self.core.gpa;
    const pending = vars.persistedChanges(gpa) catch return;
    defer Vars.PersistedChange.deinitSlice(gpa, pending);
    for (pending) |item| {
        file.setVar(scope, item.name, item.json) catch |err| {
            self.keep(err);
            break;
        };
    }
}

/// First unused entry id for a session initialized with `history` and `journal`.
pub fn nextId(history: Journal.History.Slice, journal: ?*const Journal) u32 {
    var next: u32 = if (journal) |file| file.next_id else 0;
    for (history.items(.id)) |id| next = @max(next, id + 1);
    return next;
}

/// Records the session in `file` from here on, and takes ownership of it.
/// Closes the file that it had before.
pub fn useFile(self: *Session, file: ?*Journal) void {
    if (self.journal) |old| if (old != file) {
        old.close();
        self.core.gpa.destroy(old);
    };
    self.journal = file;
    if (file) |opened| {
        const history_guard = self.history_state.lock(self.core.io);
        defer history_guard.unlock(self.core.io);
        history_guard.value.next_id = @max(history_guard.value.next_id, opened.next_id);
    }
    self.unrecorded.store(false, .release);
}

fn assignId(self: *Session) error{OutOfMemory}!void {
    self.number = self.record();
    self.id = try self.memory.allocator().print("{s}/{d}", .{ self.core.id, self.number });
}

/// Takes the next agent id and records the session in a file under it when
/// the session is recorded. Returns the id.
fn record(self: *Session) u32 {
    const core = self.core;
    var id = core.next_agent.fetchAdd(1, .monotonic);
    const dir = core.session_dir orelse return id;
    const failed = "cannot write the session file of a child agent; its turn is not recorded";
    const file = core.gpa.create(Journal) catch {
        core.sendNotice(.err, failed);
        return id;
    };
    if (self.lifetime != .session) {
        file.createMemory(core.gpa, core.io, self.place.cwd) catch {
            core.gpa.destroy(file);
            return id;
        };
        self.useFile(file);
        return id;
    }
    const meta: Journal.AgentMeta = .{
        .parent = self.caller.?,
        .agent = if (self.agent) |def| def.name else null,
        .title = self.title,
        .depth = self.depth,
        .call = self.call_id,
        .limits = if (self.agent) |def|
            if (def.limits.steps != null or def.limits.time != null or def.limits.cost != null)
                .{ .steps = def.limits.steps, .time = def.limits.time, .cost = def.limits.cost }
            else
                null
        else
            null,
        .hidden = if (self.hidden) true else null,
    };
    for (0..max_taken_ids) |_| {
        file.createAgent(core.io, dir, core.id, id, self.place.cwd, meta) catch |err| switch (err) {
            error.PathAlreadyExists => {
                id = core.next_agent.fetchAdd(1, .monotonic);
                continue;
            },
            else => break,
        };
        self.useFile(file);
        return id;
    }
    core.gpa.destroy(file);
    core.sendNotice(.err, failed);
    return id;
}

const max_taken_ids = 1000;

/// The file that the session writes to. Null when it writes to none.
fn recorder(self: *const Session) ?*Journal {
    return if (self.unrecorded.load(.acquire)) null else self.journal;
}

/// Whether the session's agent is the root of its tree.
pub fn isRoot(self: *const Session) bool {
    return self.depth == 0;
}

/// The protocol id of the session's agent.
pub fn agentId(self: *const Session) []const u8 {
    return self.id;
}

/// The id of the agent that started this one. Null for the root.
pub fn parentId(self: *const Session) ?[]const u8 {
    return self.caller;
}

/// The metadata of the session's hooks and calls, with the model it uses now.
pub fn metadata(self: *Session) tools.Context.Metadata {
    return self.metadataIn(self.place);
}

/// Like `metadata`, using a caller-pinned `place` instead of reading `self.place`.
pub fn metadataIn(self: *Session, place: *const Place) tools.Context.Metadata {
    const now = self.core.chosen(self) orelse return self.metadataAt(place, null);
    return self.metadataAt(place, .{ .entry = now.entry, .name = now.name, .level = now.selection.level });
}

/// The metadata of the session's hooks and calls with `model`.
pub fn metadataWith(self: *const Session, model: ?Core.Writer) tools.Context.Metadata {
    return self.metadataAt(self.place, model);
}

fn metadataAt(self: *const Session, place: *const Place, model: ?Core.Writer) tools.Context.Metadata {
    var run: tools.Context.Metadata = .{
        .session = if (self.core.recorded()) self.core.id else null,
        .cwd = place.cwd,
        .agent = self.agentDefinition(),
        .agent_id = self.agentId(),
        .parent = self.parentId(),
    };
    const used = model orelse return run;
    run.model = used.name;
    run.thinking = if (models.reasons(used.entry)) @tagName(used.level) else null;
    return run;
}

/// Sends `message` toward clients and takes ownership of it.
pub fn send(self: *const Session, message: protocol.Message) void {
    const out = self.out.?;
    if (!out.send(message)) message.deinit(self.core.gpa);
}

/// Takes lines for the user from the agent's hooks and tools, on any task.
pub fn notifier(self: *const Session) tools.Notify {
    return .{ .ctx = @constCast(self), .send = postNotice, .send_bundle = postNoticeBundle };
}

fn postNotice(ctx: *anyopaque, level: tools.Notify.Level, text: []const u8) void {
    const self: *Session = @ptrCast(@alignCast(ctx));
    self.core.postNotice(self.id, noticeKind(level), text);
}

fn postNoticeBundle(
    ctx: *anyopaque,
    level: tools.Notify.Level,
    content_bundle: tools.content.Bundle,
    alert: ?tools.Notify.Alert,
) void {
    const self: *Session = @ptrCast(@alignCast(ctx));
    self.core.postNoticeBundle(self.id, noticeKind(level), content_bundle, alert);
}

fn noticeKind(level: tools.Notify.Level) Notice.Kind {
    return switch (level) {
        .info => .info,
        .warning => .warning,
        .err => .err,
    };
}

/// Takes the live output of the agent's calls, on any task.
pub fn outputSender(self: *const Session) tools.Output {
    return .{ .ctx = @constCast(self), .send = postOutput };
}

fn postOutput(ctx: *anyopaque, call_id: []const u8, text: []const u8) void {
    const self: *Session = @ptrCast(@alignCast(ctx));
    self.core.postOutput(self.id, call_id, text);
}

pub fn progressSender(self: *const Session) tools.Progress {
    return .{ .ctx = @constCast(self), .set = postProgress };
}

fn postProgress(
    ctx: *anyopaque,
    call_id: []const u8,
    tool: []const u8,
    summary: []const u8,
    text: []const u8,
) void {
    const self: *Session = @ptrCast(@alignCast(ctx));
    self.core.postProgress(self.id, null, 0, call_id, tool, summary, text);
}

/// The current time in Unix milliseconds.
fn clock(self: *const Session) i64 {
    return std.Io.Clock.real.now(self.core.io).toMilliseconds();
}

fn sendNotice(self: *const Session, kind: Notice.Kind, text: []const u8) void {
    const notice = Notice.initPlain(self.core.gpa, kind, text) catch return;
    self.send(.{ .notice = notice });
}

pub fn notify(self: *Session, kind: Notice.Kind, text: []const u8) void {
    self.sendNotice(kind, text);
    if (self.isRoot() or kind != .err) return;
    self.problem.clearRetainingCapacity();
    // ziglint-ignore: Z026
    self.problem.appendSlice(self.core.gpa, text) catch {};
}

/// Takes the result of a write to the journal. After a write failed, the
/// file would have a hole, so the session stops writing to it.
pub fn keep(self: *Session, written: Journal.Error!void) void {
    written catch {
        self.unrecorded.store(true, .release);
        self.sendNotice(.err, "cannot write the session file; the session is not recorded from here on");
    };
}

/// Returns the journal record id when `written` succeeded, or assigns the next
/// monotonic fallback id when the session is unrecorded or the write failed.
fn recordEntry(self: *Session, written: ?Journal.Error!u32) u32 {
    if (written) |result| {
        if (result) |id| {
            const history_guard = self.history_state.lock(self.core.io);
            defer history_guard.unlock(self.core.io);
            history_guard.value.next_id = @max(history_guard.value.next_id, id + 1);
            return id;
        } else |_| {
            self.unrecorded.store(true, .release);
            self.sendNotice(.err, "cannot write the session file; the session is not recorded from here on");
        }
    }
    const journal_next: u32 = if (self.journal) |journal| journal.publishedNextId() else 0;
    const history_guard = self.history_state.lock(self.core.io);
    defer history_guard.unlock(self.core.io);
    history_guard.value.next_id = @max(history_guard.value.next_id, journal_next);
    const id = history_guard.value.next_id;
    history_guard.value.next_id += 1;
    return id;
}

/// The id that clients get for the entry `id`, which was just recorded. Null
/// when the journal does not hold the entry.
fn sharedId(self: *const Session, id: u32) ?u32 {
    return if (self.recorder() == null) null else id;
}

/// Adds a posted entry to the conversation. The entry is kept in `posts` and,
/// when visible to the model, projected into the model history. `recorded` is
/// the entry that already holds it. Returns the post's id for clients.
pub fn addPost(self: *Session, post: Core.Post, time: i64, recorded: ?u32) !?u32 {
    const gpa = self.core.gpa;
    const model_visible = post.visibility != .user and post.text.len > 0;
    var message: ?Message = null;
    errdefer if (message) |made| made.deinit(gpa);
    if (model_visible) {
        const posted: provider.Posted = .{ .name = post.name, .from = post.from, .text = post.text };
        message = .{ .post = try posted.dupe(gpa) };
    }
    const entry: Journal.Post = .{
        .id = 0,
        .parent = null,
        .time = time,
        .name = post.name,
        .text = post.text,
        .data = post.data,
        .visibility = post.visibility,
        .origin = post.origin,
        .from = post.from,
    };
    var stored = try Journal.dupePost(gpa, entry);
    errdefer Journal.freePost(gpa, stored);
    {
        const history_guard = self.history_state.lock(self.core.io);
        defer history_guard.unlock(self.core.io);
        if (message != null) try history_guard.value.history.ensureUnusedCapacity(gpa, 1);
        try self.posts.ensureUnusedCapacity(gpa, 1);
    }
    const id = recorded orelse
        self.recordEntry(if (self.recorder()) |journal| journal.appendPost(entry, time) else null);
    stored.id = id;
    const history_guard = self.history_state.lock(self.core.io);
    defer history_guard.unlock(self.core.io);
    var at = self.posts.items.len;
    while (at > 0 and self.posts.items[at - 1].id > id) at -= 1;
    self.posts.insertAssumeCapacity(at, stored);
    if (message) |made| history_guard.value.history.appendAssumeCapacity(.{
        .id = id,
        .time = time,
        .message = made,
    });
    return self.sharedId(id);
}

/// Records a persistent surface update on the single-writer session owner.
pub fn recordSurface(
    self: *Session,
    surface_id: []const u8,
    agent: []const u8,
    title: []const u8,
    parts: []const Journal.Display.Part,
    data: []const u8,
    data_file: []const u8,
    surface_actions: []const []const u8,
    time: i64,
) void {
    _ = self.recordEntry(if (self.recorder()) |journal|
        journal.surface(surface_id, agent, title, parts, data, data_file, surface_actions, time)
    else
        null);
}

/// Records a persisted surface removal on the single-writer session owner.
pub fn recordSurfaceRemove(self: *Session, surface_id: []const u8, time: i64) void {
    _ = self.recordEntry(if (self.recorder()) |journal|
        journal.surfaceRemove(surface_id, time)
    else
        null);
}

/// Whether the history holds a model reply or a compaction summary.
pub fn hasReply(self: *const Session) bool {
    assert(self.history_state.inner.loaded);
    for (self.history_state.inner.history.items(.message)) |message| switch (message) {
        .assistant, .summary => return true,
        .user, .tool_result, .post => {},
    };
    return false;
}

fn hasCompacted(history: *const Journal.History) bool {
    return history.len > 0 and history.items(.message)[0] == .summary;
}

fn artifactSource(self: *const Session) ?Journal.ArtifactSource {
    const dir = self.core.session_dir orelse return null;
    return .{ .io = self.core.io, .dir = dir, .session_id = self.core.id };
}

fn postBody(arena: std.mem.Allocator, post: Journal.Post) !Journal.Snapshot.Body {
    return .{ .post = .{
        .name = if (post.name.len > 0) try arena.dupe(u8, post.name) else "",
        .text = if (post.text.len > 0) try arena.dupe(u8, post.text) else "",
        .data = if (post.data) |data| try arena.dupe(u8, data) else null,
        .origin = post.origin,
        .from = if (post.from.len > 0) try arena.dupe(u8, post.from) else "",
        .visibility = post.visibility,
    } };
}

fn mergeHistoryAndPosts(
    arena: std.mem.Allocator,
    out: *std.ArrayList(Journal.Snapshot),
    ids: []const u32,
    times: []const i64,
    errors: []const bool,
    details: []const []const u8,
    messages: []const Message,
    posts: []const Journal.Post,
    at: ?u32,
    context: bool,
) !bool {
    var hi: usize = 0;
    var pi: usize = 0;
    while (hi < ids.len or pi < posts.len) {
        const next_history: u32 = if (hi < ids.len) ids[hi] else std.math.maxInt(u32);
        const next_post: u32 = if (pi < posts.len) posts[pi].id else std.math.maxInt(u32);
        const id = @min(next_history, next_post);
        if (next_post == id) {
            const post = posts[pi];
            pi += 1;
            if (next_history == id) hi += 1;
            if (context and (post.visibility == .user or post.text.len == 0)) continue;
            try out.append(arena, .{ .id = id, .time = post.time, .body = try postBody(arena, post) });
        } else {
            try out.append(arena, try Journal.Snapshot.fromEntry(arena, .{
                .id = id,
                .time = times[hi],
                .is_error = errors[hi],
                .details = details[hi],
                .message = messages[hi],
            }));
            hi += 1;
        }
        if (at) |target| if (id == target) return true;
    }
    return at == null;
}

/// Records that the loop wrote journal record `id` so fallback ids stay above it.
/// Safe on the loop while a worker holds the session.
pub fn noteRecordedId(self: *Session, id: u32) void {
    const history_guard = self.history_state.lock(self.core.io);
    defer history_guard.unlock(self.core.io);
    history_guard.value.next_id = @max(history_guard.value.next_id, id + 1);
}

/// Records a nested `tool_call` in memory when no journal records it.
/// Safe on the loop while a worker holds the session.
pub fn recordNestedCall(
    self: *Session,
    call_id: []const u8,
    parent_call_id: ?[]const u8,
    name: []const u8,
    args: []const u8,
    time: i64,
    recorded_id: ?u32,
) void {
    const gpa = self.core.gpa;
    const journal_next: u32 = if (recorded_id == null)
        if (self.journal) |journal| journal.publishedNextId() else 0
    else
        0;
    const history_guard = self.history_state.lock(self.core.io);
    defer history_guard.unlock(self.core.io);
    history_guard.value.has_nested = true;
    if (recorded_id) |rid| {
        history_guard.value.next_id = @max(history_guard.value.next_id, rid + 1);
        return;
    }
    history_guard.value.next_id = @max(history_guard.value.next_id, journal_next);
    const id = history_guard.value.next_id;
    history_guard.value.next_id += 1;
    const snap = Journal.dupeSnapshot(gpa, .{
        .id = id,
        .time = time,
        .body = .{ .tool_call = .{
            .call_id = call_id,
            .parent_call_id = parent_call_id orelse "",
            .name = name,
            .args_json = args,
        } },
    }) catch return;
    history_guard.value.nested.append(gpa, snap) catch Journal.deinitSnapshot(gpa, snap);
}

/// Records a nested `tool_result` in memory when no journal records it.
/// Safe on the loop while a worker holds the session.
pub fn recordNestedResult(
    self: *Session,
    call_id: []const u8,
    parent_call_id: ?[]const u8,
    is_error: bool,
    body: tools.content.Body,
    details: []const u8,
    time: i64,
    recorded_id: ?u32,
) void {
    if (recorded_id) |rid| {
        const history_guard = self.history_state.lock(self.core.io);
        defer history_guard.unlock(self.core.io);
        history_guard.value.has_nested = true;
        history_guard.value.next_id = @max(history_guard.value.next_id, rid + 1);
        return;
    }
    const gpa = self.core.gpa;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const model = tools.content.projectForModel(arena, body) catch return;
    const images = arena.alloc(Journal.Snapshot.Image, model.images.len) catch return;
    for (images, model.images) |*dst, src| dst.* = .{
        .media_type = src.media_type,
        .bytes = std.base64.standard.Decoder.calcSizeForSlice(src.data) catch src.data.len,
    };
    const journal_next: u32 = if (self.journal) |journal| journal.publishedNextId() else 0;
    const history_guard = self.history_state.lock(self.core.io);
    defer history_guard.unlock(self.core.io);
    history_guard.value.has_nested = true;
    history_guard.value.next_id = @max(history_guard.value.next_id, journal_next);
    const id = history_guard.value.next_id;
    history_guard.value.next_id += 1;
    const snap = Journal.dupeSnapshot(gpa, .{
        .id = id,
        .time = time,
        .body = .{ .tool_result = .{
            .call_id = call_id,
            .parent_call_id = parent_call_id,
            .is_error = is_error,
            .text = model.text,
            .details = details,
            .images = images,
        } },
    }) catch return;
    history_guard.value.nested.append(gpa, snap) catch Journal.deinitSnapshot(gpa, snap);
}

/// Where the session's memory holds an entry of the conversation.
const MemoryEntry = struct {
    id: u32,
    source: union(enum) { message: usize, post: usize, nested: usize },
};

/// The entries on the branch ending at `at` (or the current position when
/// null). Empty when `at` is not on the branch.
fn memoryBranch(
    self: *const Session,
    history: *const Journal.History,
    nested: []const Journal.Snapshot,
    scratch: std.mem.Allocator,
    at: ?u32,
    context: bool,
) ![]const MemoryEntry {
    const ids = history.items(.id);
    const posts = self.posts.items;
    var post_indexes: std.AutoHashMapUnmanaged(u32, usize) = .empty;
    try post_indexes.ensureTotalCapacity(scratch, @intCast(posts.len));
    for (posts, 0..) |post, index| post_indexes.putAssumeCapacity(post.id, index);

    const extra = if (context) 0 else nested.len;
    var entries: std.ArrayList(MemoryEntry) = try .initCapacity(scratch, ids.len + posts.len + extra);
    for (ids, 0..) |id, index| {
        if (post_indexes.get(id)) |post| {
            if (context) entries.appendAssumeCapacity(.{ .id = id, .source = .{ .post = post } });
        } else {
            entries.appendAssumeCapacity(.{ .id = id, .source = .{ .message = index } });
        }
    }
    if (!context) {
        for (posts, 0..) |post, index| {
            entries.appendAssumeCapacity(.{ .id = post.id, .source = .{ .post = index } });
        }
        for (nested, 0..) |snap, index| {
            entries.appendAssumeCapacity(.{ .id = snap.id, .source = .{ .nested = index } });
        }
        std.mem.sort(MemoryEntry, entries.items, {}, struct {
            fn less(_: void, a: MemoryEntry, b: MemoryEntry) bool {
                return a.id < b.id;
            }
        }.less);
        var index: usize = 0;
        for (entries.items) |*entry| if (entry.source == .message) {
            while (post_indexes.contains(ids[index])) index += 1;
            entry.* = .{ .id = ids[index], .source = .{ .message = index } };
            index += 1;
        };
    }
    const target = at orelse return entries.items;
    var kept: usize = 0;
    var found = false;
    for (entries.items) |entry| {
        found = found or entry.id == target;
        if (entry.id > target) continue;
        entries.items[kept] = entry;
        kept += 1;
    }
    return if (found) entries.items[0..kept] else &.{};
}

/// Answers `query` from the history in memory, copying only the entries that
/// it returns into `arena`.
fn queryMemory(
    self: *const Session,
    history: *const Journal.History,
    nested: []const Journal.Snapshot,
    arena: std.mem.Allocator,
    query: Journal.HistoryQuery,
) !Journal.HistoryPage {
    var scratch_state: std.heap.ArenaAllocator = .init(self.core.gpa);
    defer scratch_state.deinit();
    const scratch = scratch_state.allocator();
    const messages = history.items(.message);
    const times = history.items(.time);
    const errors = history.items(.is_error);
    const details = history.items(.details);
    const posts = self.posts.items;

    const branch = try self.memoryBranch(history, nested, scratch, query.at, query.context);
    const has_text = if (query.text) |needle| needle.len > 0 else false;
    var selection: Journal.HistorySelection = try .init(scratch, query, branch.len);
    for (branch) |entry| {
        const fields: Journal.HistorySelection.Fields = switch (entry.source) {
            .post => |index| .{ .post = posts[index].name },
            .nested => |index| switch (nested[index].body) {
                .tool_call => |call| .{ .tool_call = .{ .call_id = call.call_id, .name = call.name } },
                .tool_result => |result| .{ .tool_result = result.call_id },
                else => unreachable,
            },
            .message => |index| switch (messages[index]) {
                .user => .user,
                .assistant => |reply| .{ .assistant = reply.tool_calls },
                .tool_result => |result| .{ .tool_result = result.call_id },
                .summary => .summary,
                .post => |post| .{ .post = post.name },
            },
        };
        const extra_ok = blk: {
            if (query.script_visible) switch (entry.source) {
                .post => |index| {
                    const post = posts[index];
                    if (post.visibility == .user or post.text.len == 0) break :blk false;
                },
                .message => |index| switch (messages[index]) {
                    .post => |post| if (post.text.len == 0) break :blk false,
                    else => {},
                },
                .nested => {},
            };
            const entry_time: i64 = switch (entry.source) {
                .post => |index| posts[index].time,
                .nested => |index| nested[index].time,
                .message => |index| times[index],
            };
            if (!Journal.matchesHistoryTime(entry_time, query)) break :blk false;
            if (!has_text) break :blk true;
            const snap: Journal.Snapshot = switch (entry.source) {
                .post => |index| .{
                    .id = entry.id,
                    .time = entry_time,
                    .body = try postBody(scratch, posts[index]),
                },
                .nested => |index| nested[index],
                .message => |index| msg_blk: {
                    var body = try Journal.Snapshot.fromMessage(scratch, messages[index]);
                    if (body == .tool_result) {
                        body.tool_result.is_error = errors[index];
                        body.tool_result.details = details[index];
                    }
                    break :msg_blk .{ .id = entry.id, .time = entry_time, .body = body };
                },
            };
            break :blk Journal.matchesSnapshotExtras(snap, query);
        };
        try selection.addFiltered(entry.id, fields, extra_ok);
    }
    const selected = selection.selected();
    const entries = try arena.alloc(Journal.Snapshot, selected.len);
    const agent = try arena.dupe(u8, self.agentId());
    for (entries, selected) |*snap, position| {
        const entry = branch[position];
        const raw: Journal.Snapshot = switch (entry.source) {
            .post => |index| .{
                .id = entry.id,
                .agent = agent,
                .time = posts[index].time,
                .body = try postBody(arena, posts[index]),
            },
            .nested => |index| blk: {
                var copy = try Journal.dupeSnapshot(arena, nested[index]);
                copy.agent = agent;
                break :blk copy;
            },
            .message => |index| blk: {
                var body = try Journal.Snapshot.fromMessage(arena, messages[index]);
                if (body == .tool_result) {
                    body.tool_result.is_error = errors[index];
                    body.tool_result.details = if (details[index].len > 0)
                        try arena.dupe(u8, details[index])
                    else
                        "";
                }
                break :blk .{
                    .id = entry.id,
                    .agent = agent,
                    .time = times[index],
                    .body = body,
                };
            },
        };
        snap.* = Journal.sanitizeHistorySnapshot(raw, query.script_visible);
    }
    return .{ .entries = entries, .total = selection.total() };
}

/// Conversation entries on the branch ending at `at` (or the current position)
fn readUnrecorded(
    self: *const Session,
    history: *const Journal.History,
    nested: []const Journal.Snapshot,
    scratch: std.mem.Allocator,
    journal: *Journal,
    at: ?u32,
    context: bool,
) ![]const Journal.Snapshot {
    const text = try journal.snapshot(scratch);
    const file = try Journal.read(scratch, text);
    const src = self.artifactSource();
    if (at) |target| if (file.leaf) |leaf| if (target <= leaf) {
        return Journal.branchSnapshots(scratch, text, target, context, src);
    };
    const base = try Journal.branchSnapshots(scratch, text, null, context, src);
    const cutoff: i64 = if (file.leaf) |leaf| leaf else -1;
    var out: std.ArrayList(Journal.Snapshot) = .empty;
    try out.appendSlice(scratch, base);
    const posts = self.posts.items;
    var ids: std.ArrayList(u32) = try .initCapacity(scratch, history.len);
    var times_list: std.ArrayList(i64) = try .initCapacity(scratch, history.len);
    var errors_list: std.ArrayList(bool) = try .initCapacity(scratch, history.len);
    var details_list: std.ArrayList([]const u8) = try .initCapacity(scratch, history.len);
    var messages: std.ArrayList(Message) = try .initCapacity(scratch, history.len);
    for (
        history.items(.id),
        history.items(.time),
        history.items(.is_error),
        history.items(.details),
        history.items(.message),
    ) |id, time, is_error, detail, message| if (id > cutoff) {
        ids.appendAssumeCapacity(id);
        times_list.appendAssumeCapacity(time);
        errors_list.appendAssumeCapacity(is_error);
        details_list.appendAssumeCapacity(detail);
        messages.appendAssumeCapacity(message);
    };
    var pi: usize = 0;
    while (pi < posts.len and @as(i64, posts[pi].id) <= cutoff) pi += 1;
    const found = try mergeHistoryAndPosts(
        scratch,
        &out,
        ids.items,
        times_list.items,
        errors_list.items,
        details_list.items,
        messages.items,
        posts[pi..],
        at,
        context,
    );
    if (!found) return &.{};
    if (!context) {
        for (nested) |snap| {
            if (@as(i64, snap.id) > cutoff) {
                if (at) |target| if (snap.id > target) continue;
                try out.append(scratch, try Journal.dupeSnapshot(scratch, snap));
            }
        }
        std.mem.sort(Journal.Snapshot, out.items, {}, struct {
            fn less(_: void, a: Journal.Snapshot, b: Journal.Snapshot) bool {
                return a.id < b.id;
            }
        }.less);
    }
    try Journal.orderSnapshots(scratch, out.items);
    return out.items;
}

/// Copies conversation entries on the branch ending at `at` (or the current
/// position when null) into `arena` without raw image bytes. Safe from any task
/// while the caller keeps `self` loaded and allocated.
pub fn snapshotHistory(
    self: *Session,
    arena: std.mem.Allocator,
    at: ?u32,
    context: bool,
) ![]const Journal.Snapshot {
    const page = try self.snapshotHistoryQuery(arena, .{ .at = at, .context = context });
    return page.entries;
}

/// Queries conversation entries on the branch described by `query` into `arena`
/// without raw image bytes. Safe from any task while the caller keeps `self`
/// loaded and allocated.
pub fn snapshotHistoryQuery(
    self: *Session,
    arena: std.mem.Allocator,
    query: Journal.HistoryQuery,
) !Journal.HistoryPage {
    const span = trace.begin("history.query");
    defer span.end();
    var loaded = true;
    {
        const history_guard = self.history_state.lock(self.core.io);
        defer history_guard.unlock(self.core.io);
        loaded = history_guard.value.loaded;
        const history = &history_guard.value.history;
        const use_memory = loaded and
            ((query.context and query.at == null) or
                (!hasCompacted(history) and (!history_guard.value.has_nested or self.journal == null)) or
                self.journal == null);
        if (use_memory) {
            return self.queryMemory(history, history_guard.value.nested.items, arena, query);
        }
    }
    const agent = try arena.dupe(u8, self.agentId());
    if (loaded and !self.unrecorded.load(.acquire)) {
        if (self.journal) |journal| {
            const index_guard = self.history_index.lock(self.core.io);
            defer index_guard.unlock(self.core.io);
            const page = try journal.querySnapshots(
                self.core.gpa,
                arena,
                index_guard.value,
                query,
                self.artifactSource(),
            );
            const entries = try arena.alloc(Journal.Snapshot, page.entries.len);
            for (entries, page.entries) |*dst, snap| {
                dst.* = snap;
                dst.agent = agent;
            }
            return .{ .entries = entries, .total = page.total };
        }
    }
    var scratch: std.heap.ArenaAllocator = .init(self.core.gpa);
    defer scratch.deinit();
    const raw = if (loaded)
        try self.snapshotJournalEntries(scratch.allocator(), query.at, query.context)
    else
        try self.snapshotUnloadedEntries(scratch.allocator(), query.at, query.context);
    const filtered = try Journal.filterAndSliceSnapshots(scratch.allocator(), raw, query);
    const out = try arena.alloc(Journal.Snapshot, filtered.entries.len);
    for (out, filtered.entries) |*dst, snap| {
        dst.* = try Journal.dupeSnapshot(arena, snap);
        dst.agent = agent;
    }
    return .{ .entries = out, .total = filtered.total };
}

fn snapshotUnloadedEntries(
    self: *Session,
    scratch: std.mem.Allocator,
    at: ?u32,
    context: bool,
) ![]const Journal.Snapshot {
    const text = try self.readUnloadedFile(scratch) orelse return &.{};
    return Journal.branchSnapshots(scratch, text, at, context, self.artifactSource());
}

/// The text of the unloaded session's file, plain or compressed. Null when
/// neither can be opened. `load` can replace the compressed file with a plain
/// one during the call, so it looks for both files twice.
fn readUnloadedFile(self: *const Session, scratch: std.mem.Allocator) !?[]const u8 {
    const io = self.core.io;
    const dir = self.core.session_dir orelse return null;
    var path_buf: [Journal.id_len + 36]u8 = undefined;
    var gz_buf: [Journal.id_len + 36]u8 = undefined;
    const path = std.mem.print(&path_buf, "{s}/agents/{d}.jsonl", .{ self.core.id, self.number }) catch return null;
    const gz_path = std.mem.print(&gz_buf, "{s}.gz", .{path}) catch return null;
    for (0..2) |_| {
        if (dir.openFile(io, path, .{ .mode = .read_only })) |file| {
            defer file.close(io);
            return try Journal.readFileSnapshot(scratch, io, file, 1 << 30);
        } else |err| if (err != error.FileNotFound) return null;
        if (dir.openFile(io, gz_path, .{ .mode = .read_only })) |file| {
            defer file.close(io);
            return Journal.readGzipFile(scratch, io, file) catch null;
        } else |err| if (err != error.FileNotFound) return null;
    }
    return null;
}

fn snapshotJournalEntries(
    self: *Session,
    scratch: std.mem.Allocator,
    at: ?u32,
    context: bool,
) ![]const Journal.Snapshot {
    const journal = self.journal.?;
    if (!self.unrecorded.load(.acquire)) {
        const text = try journal.snapshot(scratch);
        return Journal.branchSnapshots(scratch, text, at, context, self.artifactSource());
    }
    const history_guard = self.history_state.lock(self.core.io);
    defer history_guard.unlock(self.core.io);
    return self.readUnrecorded(
        &history_guard.value.history,
        history_guard.value.nested.items,
        scratch,
        journal,
        at,
        context,
    );
}

/// Adds a prompt of the user and takes ownership of it. `time` is in Unix
/// milliseconds. Returns the prompt's id for clients.
pub fn addPrompt(self: *Session, prompt: provider.Prompt, time: i64) !?u32 {
    {
        const history_guard = self.history_state.lock(self.core.io);
        defer history_guard.unlock(self.core.io);
        history_guard.value.history.ensureUnusedCapacity(self.core.gpa, 1) catch |err| {
            prompt.deinit(self.core.gpa);
            return err;
        };
    }
    const id = self.recordEntry(if (self.recorder()) |journal| blk: {
        if (prompt.imageCount() == 0) break :blk journal.user(prompt, time);
        var arena_state: std.heap.ArenaAllocator = .init(self.core.gpa);
        defer arena_state.deinit();
        const ext = self.core.externalizePromptPayloads(arena_state.allocator(), prompt.payloads) catch
            break :blk journal.user(prompt, time);
        break :blk journal.userWithPayloadArtifacts(prompt, ext.payloads, ext.artifacts, time);
    } else null);
    const history_guard = self.history_state.lock(self.core.io);
    defer history_guard.unlock(self.core.io);
    history_guard.value.history.appendAssumeCapacity(.{
        .id = id,
        .time = time,
        .message = .{ .user = prompt },
    });
    return self.sharedId(id);
}

pub fn agentDefinition(self: *const Session) *const agents.Definition {
    if (self.agent) |agent| return agent;
    const set = self.place.agents orelse return &agents.default;
    return set.root();
}

fn mayUse(self: *const Session, name: []const u8) bool {
    const limits = self.core.currentLimits();
    if (std.mem.eql(u8, name, tools.agent.tool_name)) {
        if (limits.depth) |limit| if (self.depth >= limit) return false;
    }
    if (std.mem.startsWith(u8, name, "agent__") and limits.depth == 0) return false;
    return self.agentDefinition().mayUse(name);
}

fn toolPolicy(
    self: *const Session,
    arena: std.mem.Allocator,
    extra_deny: []const []const u8,
) std.mem.Allocator.Error!tools.Policy {
    return self.toolPolicyWith(arena, self.core.currentLimits(), extra_deny);
}

pub fn toolPolicyWith(
    self: *const Session,
    arena: std.mem.Allocator,
    limits: agents.Limits,
    extra_deny: []const []const u8,
) std.mem.Allocator.Error!tools.Policy {
    const agent = self.agentDefinition();
    const deny_spawn = if (limits.depth) |limit| self.depth >= limit else false;
    const deny_agent_prefix = limits.depth == 0;

    var deny: std.ArrayList([]const u8) = .empty;
    const extra_count = (if (agent.tools == null) agent.without.len else 0) +
        @intFromBool(deny_spawn) + extra_deny.len;
    if (extra_count > 0) {
        try deny.ensureTotalCapacity(arena, extra_count);
        if (agent.tools == null) {
            for (agent.without) |name| deny.appendAssumeCapacity(try arena.dupe(u8, name));
        }
        if (deny_spawn) deny.appendAssumeCapacity(tools.agent.tool_name);
        for (extra_deny) |name| deny.appendAssumeCapacity(try arena.dupe(u8, name));
    }

    const allow: ?[]const []const u8 = if (agent.tools) |names| blk: {
        const copy = try arena.alloc([]const u8, names.len);
        for (names, copy) |name, *slot| slot.* = try arena.dupe(u8, name);
        break :blk copy;
    } else null;

    return .{
        .allow = allow,
        .deny = deny.items,
        .deny_prefixes = if (deny_agent_prefix) &.{"agent__"} else &.{},
    };
}

/// The set of tools that the turn can use now, in `arena`.
fn toolSet(self: *const Session, arena: std.mem.Allocator) !tools.Set {
    const all = try self.core.currentRegistry().definitions(arena);
    const agent = self.agentDefinition();
    const unlimited = agent.tools == null and agent.without.len == 0;
    if (unlimited and self.mayUse(tools.agent.tool_name) and self.core.currentLimits().depth != 0) return all;
    var kept: tools.Set = .empty;
    try kept.ensureTotalCapacity(arena, all.count());
    for (all.keys(), all.values()) |name, definition| {
        if (self.mayUse(name)) kept.putAssumeCapacity(name, definition);
    }
    return kept;
}

/// The prompt of a request about `run`. When `run_hooks` is true, applies
/// `step_start` hooks. In `arena`.
fn buildPrompt(self: *const Session, arena: std.mem.Allocator, run: tools.Context.Metadata, run_hooks: bool) !Prompt {
    const span = trace.begin("agent.build_prompt");
    defer span.end();
    const core = self.core;
    const own = self.agentDefinition().prompt;
    const base = if (own.len > 0) own else core.base_prompt;
    const sections = if (self.place.prompt) |source|
        try source.sections(arena, base, .{
            .agents = self.mayUse(tools.agent.tool_name),
            .skills = self.mayUse(tools.skill.definition.name),
        })
    else
        try arena.dupe(
            system_prompt.Section,
            &.{.{ .name = "jig", .lines = try arena.dupe([]const u8, &.{base}) }},
        );
    const initial: HookPrompt = .{
        .sections = sections,
        .tools = try self.toolSet(arena),
        .run = run,
        .step = self.step,
        .cost = self.work_cost,
        .abort = &self.abort,
    };
    const initial_names: []const []const u8 = if (run_hooks)
        try arena.dupe([]const u8, initial.tools.keys())
    else
        &.{};
    const reg = core.currentRegistry();
    const shown = if (run_hooks) blk: {
        const hooks = trace.begin("agent.step_start");
        defer hooks.end();
        break :blk reg.stepStart(arena, initial, self.notifier());
    } else initial;
    var removed: std.ArrayList([]const u8) = .empty;
    for (initial_names) |name| {
        if (!shown.tools.contains(name)) try removed.append(arena, name);
    }
    const policy = try self.toolPolicy(arena, removed.items);
    var direct: tools.Set = .empty;
    try direct.ensureTotalCapacity(arena, shown.tools.count());
    for (shown.tools.keys(), shown.tools.values()) |name, definition| {
        if (definition.visibility.inDirect()) direct.putAssumeCapacity(name, definition);
    }
    const has_lua = direct.contains(tools.lua.definition.name);
    if (direct.getPtr(tools.lua.definition.name)) |lua_def| {
        if (std.mem.eql(u8, lua_def.description, tools.lua.definition.description)) {
            lua_def.description = try tools.lua.describe(arena, shown.tools, core.currentLua());
        }
    }
    var prompted: tools.Set = .empty;
    try prompted.ensureTotalCapacity(arena, shown.tools.count());
    for (shown.tools.keys(), shown.tools.values()) |name, definition| {
        if (definition.visibility.inDirect() or (has_lua and definition.visibility.inLua())) {
            var entry = definition;
            if (reg.find(name)) |tool| {
                if (tool.prompt_for) |build| {
                    entry.prompt = try build(tool, arena, entry.prompt, shown.tools);
                }
            }
            prompted.putAssumeCapacity(name, entry);
        }
    }
    const rendered = try system_prompt.renderSplit(arena, try system_prompt.withTools(arena, shown.sections, prompted));
    return .{
        .system = rendered.text,
        .system_static_len = rendered.static_len,
        .tools = direct,
        .policy = policy,
        .messages = shown.messages,
    };
}

/// One run's model check, prompt, reply and compaction. `execute` reads and
/// changes them for each command.
pub const TurnContext = struct {
    /// The prompt's model while its catalog is pending. Only the first
    /// request checks it.
    waited: ?[]const u8,
    /// The unavailable model's name, for the notice.
    unavailable: []const u8 = "",
    now: Core.ReadyModel = undefined,
    /// Holds `prompt` until the next `prepare`.
    prompt_arena: std.heap.ArenaAllocator,
    prompt: Prompt = .{},
    /// The current request's reply. Null before the first request.
    stream: ?Stream = null,
    request_usage: ?provider.Usage = null,
    /// The user's instructions for a summary. Owned.
    instructions: []const u8 = "",
    /// From `compact` until `record_summary`.
    summary: ?Summarized = null,
    /// Transient retry state is active for the root session.
    retrying: bool = false,
};

/// The system prompt, tools, and ephemeral events of a request.
pub const Prompt = struct {
    system: []const u8 = "",
    system_static_len: usize = 0,
    /// Direct tools sent to the model provider (`visibility.inDirect()`).
    tools: tools.Set = .empty,
    /// Access policy for nested tool lookups during this step.
    policy: tools.Policy = .{},
    /// Messages appended at the tail of this request only.
    messages: []const provider.Posted = &.{},
};

pub const Summarized = struct {
    writer: Core.Writer,
    usage: ?provider.Usage,
    /// Null when no summary came. Owned.
    text: ?[]const u8 = null,
    /// The number of oldest messages to replace.
    at: u32,
    /// Duration of the compaction call in milliseconds.
    elapsed_ms: u64 = 0,
};

/// Clears cached prompt snapshot and prefix size so stale prompts are not warmed.
pub fn clearLastPrompt(self: *Session) void {
    self.last_prompt.clear();
    self.last_prefix_tokens = 0;
}

/// Frees the data of the turn in progress.
pub fn release(self: *Session) void {
    const gpa = self.core.gpa;
    const ctx = &self.turn_context.?;
    endStream(ctx);
    if (self.isRoot() and ctx.prompt.system.len > 0) {
        self.last_prompt.save(gpa, ctx.prompt.system, ctx.prompt.system_static_len, ctx.prompt.tools);
    }
    ctx.prompt_arena.deinit();
    gpa.free(ctx.instructions);
    if (ctx.summary) |summary| if (summary.text) |text| gpa.free(text);
    self.turn_context = null;
}

fn endStream(ctx: *TurnContext) void {
    if (ctx.stream) |*stream| stream.deinit();
    ctx.stream = null;
}

/// Runs one `Turn.Command`. Returns the turn's next event when the command
/// has an answer. The loop runs `check`, `call`, `change`, `add_prompts`,
/// `add_events` and `end` itself.
pub fn execute(self: *Session, command: Turn.Command) !?Turn.Event {
    const ctx = &self.turn_context.?;
    switch (command) {
        .check_model => return .{ .model = self.checkModel() },
        .record_selection => {
            self.recordSelection(ctx.now);
            self.recordCwd();
        },
        .compact => |why| {
            const ok = try self.summarize(ctx, why);
            return .{ .compacted = if (ok) .ok else .failed };
        },
        .record_summary => self.keepSummary(ctx),
        .wait_tools => {
            self.waitTools();
            return .tools_ready;
        },
        .prepare => {
            try self.prepare(ctx);
            return .prepared;
        },
        .end_step => {
            self.endStep(ctx);
            return .step_ended;
        },
        .stream => return .{ .streamed = try self.streamReply(ctx) },
        .record_usage => if (ctx.stream.?.usage) |usage| {
            self.recordUsage(ctx.now.entry, ctx.now.name, usage);
        },
        .drop_shown => if (ctx.stream) |*stream| self.dropShown(stream),
        .discard_stream => if (ctx.stream) |*stream| self.discardStream(stream),
        .wait_retry => |attempt| {
            self.waitRetry(ctx, attempt);
            return .retried;
        },
        .keep_reply => try self.keepReply(ctx),
        .keep_text => try self.keepText(ctx),
        .answer_calls => |why| {
            const stream = &ctx.stream.?;
            const text = switch (why) {
                .ended_early => "not run: the reply ended early",
                .truncated => "the output was truncated; re-issue the call",
            };
            for (stream.kept_calls) |call| try self.recordPlain(stream, call.id, text);
        },
        .skip_calls => |index| try self.skipRemaining(&ctx.stream.?, index),
        .record_interrupted => try self.recordInterrupted(
            if (self.restart_interrupted.load(.acquire)) restart_aborted else null,
        ),
        .notice => |problem| self.showProblem(ctx, problem),
        .reset_abort, .check, .call, .change, .add_prompts, .add_events, .end => unreachable,
    }
    return null;
}

/// The selected model, or `pending` while its catalog has not come.
pub fn checkModel(self: *Session) Turn.Model {
    const ctx = &self.turn_context.?;
    const core = self.core;
    const now = core.chosen(self) orelse {
        ctx.unavailable = ctx.waited orelse "";
        ctx.waited = null;
        return .unavailable;
    };
    if (ctx.waited == null and now.entry.pending) ctx.waited = now.name;
    if (ctx.waited) |wanted| {
        if (now.entry.pending) return .pending;
        ctx.waited = null;
        if (!std.mem.eql(u8, now.name, wanted)) {
            ctx.unavailable = wanted;
            return .unavailable;
        }
    }
    const prov = now.provider orelse {
        ctx.unavailable = now.name;
        return .unavailable;
    };
    ctx.now = .{
        .entry = now.entry,
        .name = now.name,
        .selection = now.selection,
        .provider = prov,
    };
    const comp = core.currentCompaction();
    const over_limit = comp.auto and compaction.overLimit(comp, now.entry, self.context_tokens);
    return .{ .ready = .{ .over_limit = over_limit } };
}

fn recordSelection(self: *Session, now: Core.ReadyModel) void {
    const journal = self.recorder() orelse return;
    if (self.journaled) |last| {
        if (std.mem.eql(u8, now.name, last.model) and now.selection.wanted == last.wanted) return;
    }
    self.journaled = .{ .model = now.name, .wanted = now.selection.wanted };
    self.keep(journal.selection(now.name, now.selection.wanted));
}

fn setJournaledCwd(self: *Session, cwd: []const u8) void {
    const gpa = self.core.gpa;
    const copy = gpa.dupe(u8, cwd) catch return;
    if (self.journaled_cwd) |prev| gpa.free(prev);
    self.journaled_cwd = copy;
}

fn recordCwd(self: *Session) void {
    const cwd = self.place.cwd;
    const last = self.journaled_cwd orelse {
        self.setJournaledCwd(cwd);
        return;
    };
    if (std.mem.eql(u8, last, cwd)) return;
    const journal = self.recorder() orelse return;
    self.setJournaledCwd(cwd);
    self.keep(journal.changeDir(cwd));
}

/// Waits for the tools of servers that still connect. After one wait times
/// out, later requests of the core do not wait.
fn waitTools(self: *Session) void {
    const span = trace.begin("agent.wait_tools");
    defer span.end();
    const core = self.core;
    if (core.tools_wait_over.load(.acquire)) return;
    const registry = core.currentRegistry();
    if (registry.settle(&self.abort, .zero) == .ready or self.abort.isSet()) return;
    core.setActivity(self.id, "Connecting to MCP servers");
    defer core.setActivity(self.id, "");
    const settled = registry.settle(&self.abort, tools_wait);
    if (settled == .pending and !self.abort.isSet()) core.tools_wait_over.store(true, .release);
}

fn prepare(self: *Session, ctx: *TurnContext) !void {
    const now = ctx.now;
    ctx.request_usage = null;
    ctx.prompt = .{};
    _ = ctx.prompt_arena.reset(.{ .retain_with_limit = 64 * 1024 });
    const run = self.metadataWith(.{ .entry = now.entry, .name = now.name, .level = now.selection.level });
    ctx.prompt = try self.buildPrompt(ctx.prompt_arena.allocator(), run, true);
}

fn endStep(self: *Session, ctx: *TurnContext) void {
    const core = self.core;
    const hooks = trace.begin("agent.step_end");
    defer hooks.end();
    const now = ctx.now;
    const run = self.metadataWith(.{ .entry = now.entry, .name = now.name, .level = now.selection.level });
    var about = run;
    about.request_usage = ctx.request_usage;
    core.currentRegistry().stepEnd(about, self.notifier());
}

fn streamReply(self: *Session, ctx: *TurnContext) !Turn.Streamed {
    const core = self.core;
    const now = ctx.now;
    endStream(ctx);
    ctx.stream = .{
        .session = self,
        .model = now.name,
        .arena = .init(core.gpa),
        .clear_retry = ctx.retrying,
    };
    const stream = &ctx.stream.?;
    defer ctx.request_usage = stream.usage;
    const history_messages = self.history_state.inner.history.items(.message);
    const messages = if (ctx.prompt.messages.len == 0)
        history_messages
    else blk: {
        const joined = try stream.arena.allocator().alloc(Message, history_messages.len + ctx.prompt.messages.len);
        @memcpy(joined[0..history_messages.len], history_messages);
        for (joined[history_messages.len..], ctx.prompt.messages) |*dst, posted| dst.* = .{ .post = posted };
        break :blk joined;
    };
    const span = trace.begin("agent.reply");
    const reply = now.provider.stream(
        .{
            .system = ctx.prompt.system,
            .system_static_len = ctx.prompt.system_static_len,
            .messages = messages,
            .tools = ctx.prompt.tools,
            .model = now.entry,
            .level = now.selection.level,
            .session_id = self.core.id,
        },
        stream.sink(),
        &self.abort,
        &stream.diagnostics,
    );
    span.end();
    const interrupted = self.abort.isSet();
    const finish = reply catch |err| {
        if (err == error.OutOfMemory and !interrupted) {
            self.clearRetry(ctx);
            return .out_of_memory;
        }
        const too_long = if (stream.diagnostics.retry_after_ms) |ms| ms > core.retry.max_retry_after_ms else false;
        const retryable = stream.diagnostics.retryable and !too_long;
        if (!retryable or interrupted) self.clearRetry(ctx);
        if (!interrupted) {
            log.warn("stream_error model={s} err={s} overflow={} retryable={} reason={s}", .{
                now.name,
                @errorName(err),
                err == error.ContextOverflow,
                retryable,
                firstLine(stream.diagnostics.message(), 120),
            });
        }
        return .{ .failed = .{
            .overflow = err == error.ContextOverflow,
            .retryable = retryable,
        } };
    };
    self.clearRetry(ctx);
    if (stream.out_of_memory and !interrupted) return .out_of_memory;
    // The loop holds the events, so it sets `events_pending`.
    return .{ .finished = .{ .reason = finish, .calls = @intCast(stream.calls.items.len), .events_pending = false } };
}

fn keepReply(self: *Session, ctx: *TurnContext) !void {
    const gpa = self.core.gpa;
    const stream = &ctx.stream.?;
    {
        const history_guard = self.history_state.lock(self.core.io);
        defer history_guard.unlock(self.core.io);
        try history_guard.value.history.ensureUnusedCapacity(gpa, 1);
    }
    const hidden = try hiddenCalls(stream.arena.allocator(), stream.calls.items, stream.shown.items);
    const text = try stream.text.toOwnedSlice(gpa);
    errdefer gpa.free(text);
    const thinking = try stream.thinking.toOwnedSlice(gpa);
    errdefer gpa.free(thinking);
    const calls = try stream.calls.toOwnedSlice(gpa);
    const answer: provider.Assistant = .{
        .text = text,
        .thinking = thinking,
        .tool_calls = calls,
        .state = stream.state,
    };
    stream.state = null;
    const reply_time = stream.time orelse self.clock();
    const id = self.recordEntry(if (self.recorder()) |journal|
        journal.assistant(ctx.now.name, answer, stream.shown.items, reply_time)
    else
        null);
    {
        const history_guard = self.history_state.lock(self.core.io);
        defer history_guard.unlock(self.core.io);
        history_guard.value.history.appendAssumeCapacity(.{
            .id = id,
            .time = reply_time,
            .message = .{ .assistant = answer },
        });
    }
    stream.id = self.sharedId(id);
    stream.kept_calls = calls;
    stream.hidden = hidden;
}

/// The kept reply's id for clients. Null when the reply was not kept or
/// recorded.
pub fn keptReply(self: *const Session) ?u32 {
    const ctx = if (self.turn_context) |*context| context else return null;
    return if (ctx.stream) |*stream| stream.id else null;
}

/// The thinking of an interrupted reply has no signature, and its calls did
/// not run, so only its text goes back to the model.
fn keepText(self: *Session, ctx: *TurnContext) !void {
    const gpa = self.core.gpa;
    const stream = &ctx.stream.?;
    // Providers reject a text block that holds only whitespace.
    if (std.mem.trim(u8, stream.text.items, &std.ascii.whitespace).len == 0) return;
    {
        const history_guard = self.history_state.lock(self.core.io);
        defer history_guard.unlock(self.core.io);
        try history_guard.value.history.ensureUnusedCapacity(gpa, 1);
    }
    const answer: provider.Assistant = .{ .text = try stream.text.toOwnedSlice(gpa), .tool_calls = &.{} };
    const reply_time = stream.time orelse self.clock();
    const id = self.recordEntry(if (self.recorder()) |journal|
        journal.assistant(ctx.now.name, answer, &.{}, reply_time)
    else
        null);
    stream.id = self.sharedId(id);
    const history_guard = self.history_state.lock(self.core.io);
    defer history_guard.unlock(self.core.io);
    history_guard.value.history.appendAssumeCapacity(.{
        .id = id,
        .time = reply_time,
        .message = .{ .assistant = answer },
    });
}

pub fn recordInterrupted(self: *Session, reason: ?[]const u8) !void {
    const label = if (reason) |given| if (given.len > 0) given else "interrupted" else "interrupted";
    const post: Core.Post = .{ .name = "interrupt", .text = label, .origin = .jig, .visibility = .agent };
    _ = try self.addPost(post, self.clock(), null);
}

fn clearRetry(self: *Session, ctx: *TurnContext) void {
    const needs_clear = if (ctx.stream) |*stream| blk: {
        const active = stream.clear_retry;
        stream.clear_retry = false;
        break :blk active;
    } else ctx.retrying;
    ctx.retrying = false;
    if (needs_clear) self.core.setRetry(self.id, null);
}

fn cleanRetryReason(buffer: []u8, raw: []const u8, strip_retry_after: bool) []const u8 {
    const reason = firstLine(raw, 160);
    var writer: std.Io.Writer = .fixed(buffer);
    if (strip_retry_after) {
        const marker = " (retry after ";
        if (std.mem.find(u8, reason, marker)) |start| {
            const after = reason[start + marker.len ..];
            if (std.mem.findScalar(u8, after, ')')) |close| {
                writer.print("{f}{f}", .{
                    std.unicode.fmtUtf8(reason[0..start]),
                    std.unicode.fmtUtf8(after[close + 1 ..]),
                }) catch {}; // ziglint-ignore: Z026
                return writer.buffered();
            }
        }
    }
    writer.print("{f}", .{std.unicode.fmtUtf8(reason)}) catch {}; // ziglint-ignore: Z026
    return writer.buffered();
}

fn waitRetry(self: *Session, ctx: *TurnContext, attempt: u8) void {
    const diag = if (ctx.stream) |*stream| &stream.diagnostics else null;
    _ = self.waitRetryAttempt(ctx.now.name, attempt, diag, false, &ctx.retrying, false);
}

fn waitRetryAttempt(
    self: *Session,
    model_name: []const u8,
    attempt: u8,
    diag: ?*const provider.Diagnostics,
    compaction_retry: bool,
    retrying: *bool,
    require_delay: bool,
) bool {
    const core = self.core;
    const retry_after_ms = if (diag) |d| d.retry_after_ms else null;
    const raw_delay = core.retry.delayMs(attempt, retry_after_ms, core.io) orelse {
        if (require_delay) return false;
        return self.finishRetryWait(model_name, attempt, diag, compaction_retry, retrying, 0);
    };
    return self.finishRetryWait(
        model_name,
        attempt,
        diag,
        compaction_retry,
        retrying,
        @min(raw_delay, std.math.maxInt(i64) - 500),
    );
}

fn finishRetryWait(
    self: *Session,
    model_name: []const u8,
    attempt: u8,
    diag: ?*const provider.Diagnostics,
    compaction_retry: bool,
    retrying: *bool,
    delay_ms: u64,
) bool {
    const core = self.core;
    var reason_buf: [256]u8 = undefined;
    const reason = cleanRetryReason(&reason_buf, if (diag) |d| d.message() else "", delay_ms > 0);
    log.warn("{s} model={s} attempt={d}/{d} delay_ms={d} reason={s}", .{
        if (compaction_retry) "retry_compaction" else "retry",
        model_name,
        attempt,
        core.retry.max_retries,
        delay_ms,
        reason,
    });
    retrying.* = true;
    core.setRetry(self.id, .{
        .attempt = attempt,
        .max_attempts = core.retry.max_retries,
        .next_attempt_ms = if (delay_ms > 0) self.clock() +| @as(i64, @intCast(delay_ms)) else null,
        .reason = reason,
        .compaction = compaction_retry,
    });
    if (delay_ms > 0) {
        if (self.abort.wait(
            core.io,
            .{ .duration = .{ .raw = .fromMilliseconds(@intCast(delay_ms)), .clock = .awake } },
        )) {
            retrying.* = false;
            core.setRetry(self.id, null);
            return false;
        }
        core.setRetry(self.id, .{
            .attempt = attempt,
            .max_attempts = core.retry.max_retries,
            .next_attempt_ms = null,
            .reason = reason,
            .compaction = compaction_retry,
        });
    } else if (self.abort.isSet()) {
        retrying.* = false;
        core.setRetry(self.id, null);
        return false;
    }
    return true;
}

fn setActivity(ctx: *anyopaque, text: []const u8) void {
    const self: *Session = @ptrCast(@alignCast(ctx));
    self.core.setActivity(self.id, text);
}

fn firstLine(raw: []const u8, max_bytes: usize) []const u8 {
    const line = std.mem.trimEnd(u8, std.mem.sliceTo(raw, '\n'), "\r");
    return line[0..tools.content.cut(line, max_bytes)];
}

fn showProblem(self: *Session, ctx: *TurnContext, problem: Turn.Problem) void {
    self.clearRetry(ctx);
    const detail = if (ctx.stream) |*stream| stream.diagnostics.message() else "";
    switch (problem) {
        .interrupted => self.notify(.warning, "Interrupted"),
        .model_unavailable => {
            const fallback = "The prompt did not run: its model is not available";
            if (ctx.unavailable.len == 0) return self.notify(.err, fallback);
            var buffer: [256]u8 = undefined;
            const text = "The prompt did not run: the model {s} is not available";
            self.notify(.err, std.mem.print(&buffer, text, .{ctx.unavailable}) catch fallback);
        },
        .provider_error => self.notify(.err, if (detail.len == 0) "Provider error" else detail),
        .filtered => self.notify(.err, "The provider's content filter stopped the reply"),
        .ended_early => {
            if (detail.len == 0) return self.notify(.err, "The reply ended early");
            const prefix = "The reply ended early: ";
            var buffer: [prefix.len + @sizeOf(@FieldType(provider.Diagnostics, "buffer"))]u8 = undefined;
            self.notify(.err, std.mem.print(&buffer, prefix ++ "{s}", .{detail}) catch unreachable);
        },
        .token_limit => self.notify(.err, "The reply reached the token limit"),
    }
}

fn hiddenCalls(
    arena: std.mem.Allocator,
    calls: []const ToolCall,
    shown: []const ?Journal.Assistant.Shown,
) ![]const []const u8 {
    var hidden: std.ArrayList([]const u8) = .empty;
    for (calls, 0..) |call, index| if (showsNothing(shown, index)) try hidden.append(arena, call.id);
    return hidden.items;
}

fn showsNothing(shown: []const ?Journal.Assistant.Shown, index: usize) bool {
    if (index >= shown.len) return false;
    const known = shown[index] orelse return false;
    return known == .nothing;
}

fn hides(self: *const Session, stream: *const Stream, call_id: []const u8) bool {
    if (self.quiet) return true;
    for (stream.hidden) |id| if (std.mem.eql(u8, id, call_id)) return true;
    return false;
}

fn callSummary(stream: *const Stream, call_id: []const u8) []const u8 {
    for (stream.kept_calls, 0..) |kept, index| {
        if (!std.mem.eql(u8, kept.id, call_id)) continue;
        if (index >= stream.shown.items.len) return "";
        const shown = stream.shown.items[index] orelse return "";
        return switch (shown) {
            .nothing => "",
            .view => |view| trimJobSummary(view.summary.text),
        };
    }
    return "";
}

fn trimJobSummary(raw: []const u8) []const u8 {
    var text = std.mem.trim(u8, std.mem.sliceTo(raw, '\n'), " \t\r");
    const suffix = "  in the background";
    if (std.mem.endsWith(u8, text, suffix)) {
        text = std.mem.trimEnd(u8, text[0 .. text.len - suffix.len], " \t");
    }
    return text;
}

/// Upper bound on tool calls executed at the same time in one batch.
pub const max_concurrent_calls: usize = 16;

fn callContext(
    self: *Session,
    batch: *const Batch,
    arena: std.mem.Allocator,
    call: ToolCall,
) !tools.Context {
    const core = self.core;
    const run = self.metadata();
    const hidden = self.hides(batch.stream, call.id);
    const scoped_id = if (self.isRoot()) call.id else try arena.print("{s}/{s}", .{ self.id, call.id });
    return .{
        .env = self.toolEnv(run),
        .call = .{
            .abort = &self.abort,
            .call_id = scoped_id,
            .call_summary = callSummary(batch.stream, call.id),
            .hidden = hidden,
            .output = if (hidden) null else self.outputSender(),
            .progress = if (hidden) null else self.progressSender(),
            .nested = self.nestedReporter(),
        },
        .runtime = if (core.runtime(self.id)) |rt| rt.withTools(.{
            .registry = core.currentRegistry(),
            .policy = batch.policy,
        }) else null,
        .turn = .{
            .cd = .{ .ctx = self, .change = changeDir },
            .activity = .{ .ctx = self, .set = setActivity },
        },
    };
}

/// A snapshotted context in `arena` for a job of this agent that resumes
/// outside a step. Pair a returned context with `release`.
pub fn resumeContext(
    self: *Session,
    arena: std.mem.Allocator,
    call_id: []const u8,
) std.mem.Allocator.Error!tools.Context {
    const core = self.core;
    const registry = core.currentRegistry();
    const policy = try self.toolPolicy(arena, &.{});
    const raw: tools.Context = .{
        .env = self.toolEnv(self.metadata()),
        .call = .{ .abort = &self.abort, .call_id = call_id },
        .runtime = if (core.runtime(self.id)) |rt| rt.withTools(.{
            .registry = registry,
            .policy = policy,
        }) else null,
    };
    return raw.snapshot(arena);
}

fn toolEnv(self: *const Session, run: tools.Context.Metadata) tools.Env {
    return self.toolEnvWith(run, self.core.currentLua());
}

pub fn toolEnvWith(self: *const Session, run: tools.Context.Metadata, limits: tools.lua.Limits) tools.Env {
    const core = self.core;
    return .{
        .io = core.io,
        .gpa = core.gpa,
        .environ = core.environ,
        .sandbox = self.place.sandbox,
        .skills = if (self.place.prompt) |src| .{ .dirs = src.skills, .cache = src.skill_cache } else null,
        .spill = core.spill,
        .lua = limits,
        .depth = self.depth,
        .resumable = self.lifetime == .session,
        .metadata = run,
    };
}

/// Returns a self-contained copy of this session's tool environment for async
/// attachment completion and resolution.
pub fn attachmentEnv(self: *Session, arena: std.mem.Allocator) std.mem.Allocator.Error!tools.Env {
    return self.toolEnv(self.metadata()).dupe(arena);
}

/// Emits a display or surface update on behalf of `agent_id`.
pub fn emitDisplayFor(core: *Core, agent_id: []const u8, item: tools.Display.Item) anyerror!void {
    if (!core.loop_running.load(.acquire)) return error.Unavailable;
    const gpa = core.gpa;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    if (item.surface) |surface| return emitSurface(core, arena, surface, agent_id, item);

    const num = core.next_artifact.fetchAdd(1, .monotonic);
    const file_name = try arena.print("a{d}{s}", .{ num, Journal.artifactExt(item.mime) });
    if (core.session_dir) |dir| try Journal.writeArtifact(core.io, dir, core.id, file_name, item.data);
    const recorded: Journal.Display.Part = .{
        .title = if (item.title) |text| try tools.content.titleOf(arena, text) else null,
        .caption = item.caption,
        .file = item.file,
        .artifacts = &.{.{
            .mime = item.mime,
            .file = file_name,
            .bytes = item.data.len,
            .image_size = if (std.mem.startsWith(u8, item.mime, "image/")) image_size.read(item.data) else null,
        }},
    };
    const body = try DeferredContent.partsOf(arena, core.id, &.{recorded});
    try core.deferred.put(&DeferredContent.artifactId(core.id, file_name), .{
        .agent = agent_id,
        .mime = item.mime,
        .body = if (core.session_dir != null) .{ .artifact = file_name } else .{ .bytes = item.data },
    });

    const time = std.Io.Timestamp.now(core.io, .real).toMilliseconds();
    const message: protocol.Message = .{ .display = .{ .parts = try tools.content.dupeBody(gpa, body), .time = time } };
    const event: Core.DisplayEvent = event: {
        errdefer message.deinit(gpa);
        const agent = try gpa.dupe(u8, agent_id);
        errdefer gpa.free(agent);
        break :event .{ .agent = agent, .parts = try Journal.dupeDisplayParts(gpa, &.{recorded}), .message = message };
    };
    if (!core.postDisplay(event)) return error.Unavailable;
}

fn emitSurface(
    core: *Core,
    arena: std.mem.Allocator,
    surface: []const u8,
    agent_id: []const u8,
    item: tools.Display.Item,
) anyerror!void {
    var entries: std.ArrayList(tools.content.Bundle.Entry) = .empty;
    const text = if (Journal.isBinaryArtifactMime(item.mime)) binary: {
        const encoded = try arena.alloc(u8, std.base64.standard.Encoder.calcSize(item.data.len));
        break :binary std.base64.standard.Encoder.encode(encoded, item.data);
    } else item.data;
    try entries.append(arena, .{ .mime = item.mime, .value = .{ .text = text } });
    const caption = item.caption orelse "";
    if (caption.len > 0 and !std.mem.eql(u8, item.mime, tools.content.mime_plain)) {
        try entries.append(arena, .{ .mime = tools.content.mime_plain, .value = .{ .text = caption } });
    }
    return core.setSurface(.{
        .id = surface,
        .agent = agent_id,
        .title = item.title orelse "",
        .parts = &.{.{
            .title = if (item.title) |title| try tools.content.titleOf(arena, title) else null,
            .file = item.file,
            .bundle = .{ .entries = entries.items },
        }},
        .persist = true,
        .open = true,
    });
}

fn changeDir(ctx: *anyopaque, cwd: []const u8) anyerror!void {
    const self: *Session = @ptrCast(@alignCast(ctx));
    var real_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const real = realPathOf(self.core.io, cwd, &real_buf) catch cwd;
    if (!try self.mayEnter(real)) return error.NotAllowed;
    const old = self.place.cwd;
    try self.moveTo(real);
    if (self.core.gpa.dupe(u8, self.id)) |id| {
        self.core.events.putUncancelable(self.core.io, .{ .moved = id }) catch unreachable;
    } else |_| {}
    const core = self.core;
    const change: DirectoryChange = .{ .old = old, .new = self.place.cwd };
    core.currentRegistry().changeDirectory(self.metadata(), change, &self.abort, self.notifier());
}

fn realPathOf(io: std.Io, path: []const u8, buf: *[std.Io.Dir.max_path_bytes]u8) ![]const u8 {
    const dir = try std.Io.Dir.cwd().openDir(io, path, .{});
    defer dir.close(io);
    return buf[0..try dir.realPath(io, buf)];
}

/// Puts the session in `cwd`, its last directory in the journal that it
/// resumes. When `cwd` is not a directory, the session stays and the next
/// request records where it is.
pub fn restoreCwd(self: *Session, cwd: []const u8) !void {
    if (std.mem.eql(u8, cwd, self.place.cwd)) return;
    const dir = std.Io.Dir.cwd().openDir(self.core.io, cwd, .{}) catch |err| {
        self.setJournaledCwd(cwd);
        return err;
    };
    dir.close(self.core.io);
    try self.moveTo(cwd);
    self.setJournaledCwd(self.place.cwd);
}

/// Moves the session to `cwd` while it does not run. A session with no file
/// yet keeps the new directory in its header.
pub fn enter(self: *Session, cwd: []const u8) !void {
    const before = self.core.gpa.dupe(u8, self.place.cwd) catch null;
    defer if (before) |b| self.core.gpa.free(b);
    try self.moveTo(cwd);
    const journal = self.journal orelse return;
    if (journal.isPending()) {
        try journal.changeDir(self.place.cwd);
        self.setJournaledCwd(self.place.cwd);
    } else if (self.journaled_cwd == null) {
        if (before) |b| self.setJournaledCwd(b);
    }
}

const left_places_max = 64;

/// Moves the session to the place of the directory `cwd`. It keeps a bounded
/// history of recently left places until the session ends.
pub fn moveTo(self: *Session, cwd: []const u8) !void {
    if (!self.place.isStale() and std.mem.eql(u8, self.place.cwd, cwd)) return;
    try self.swapPlace(cwd);
}

/// Replaces `self.place` with a fresh place for its current working directory,
/// retaining the previous place in `self.left` for any active background jobs.
pub fn refreshPlace(self: *Session) !void {
    try self.swapPlace(self.place.cwd);
}

/// Releases and removes stale places retained in `self.left`. Call only when
/// no runs or background jobs can still reference them.
pub fn pruneStaleLeft(self: *Session) void {
    const core = self.core;
    var dropped: [left_places_max]*Place = undefined;
    var count: usize = 0;
    {
        const status_guard = core.status.lock(core.io);
        defer status_guard.unlock(core.io);
        var i: usize = 0;
        while (i < self.left.items.len) {
            if (self.left.items[i].isStale()) {
                dropped[count] = self.left.orderedRemove(i);
                count += 1;
            } else {
                i += 1;
            }
        }
    }
    for (dropped[0..count]) |place| core.leave(place);
}

fn swapPlace(self: *Session, cwd: []const u8) !void {
    const core = self.core;
    try self.left.ensureUnusedCapacity(core.gpa, 1);
    const place = try core.placeFor(cwd);
    var to_leave: ?*Place = null;
    {
        const status_guard = core.status.lock(core.io);
        defer status_guard.unlock(core.io);
        if (place == self.place) {
            to_leave = place;
        } else {
            const old = self.place;
            self.place = place;
            const already_kept = for (self.left.items) |kept| {
                if (kept == old) break true;
            } else false;
            if (already_kept) {
                to_leave = old;
            } else {
                if (self.left.items.len >= left_places_max) {
                    to_leave = self.left.orderedRemove(0);
                }
                self.left.appendAssumeCapacity(old);
            }
        }
    }
    if (to_leave) |dropped| core.leave(dropped);
}

/// Whether the agent may cd to `cwd`. A directory where it may not write,
/// outside its working directory, asks the user.
fn mayEnter(self: *Session, cwd: []const u8) !bool {
    var scratch: std.heap.ArenaAllocator = .init(self.core.gpa);
    defer scratch.deinit();
    return self.core.mayEnterFrom(scratch.allocator(), self.id, self.place, cwd, &.{&self.abort});
}

fn nestedReporter(self: *Session) tools.Nested {
    return .{
        .ctx = self,
        .on_call = nestedOnCall,
        .on_start = nestedOnStart,
        .on_result = nestedOnResult,
    };
}

fn nestedOnCall(raw: *anyopaque, call: tools.CallEvent) void {
    const self: *const Session = @ptrCast(@alignCast(raw));
    self.core.emitToolCall(self.id, call);
}

fn nestedOnStart(
    raw: *anyopaque,
    call_id: []const u8,
    started_ms: i64,
    call_actions: []const tools.Action,
) void {
    const self: *const Session = @ptrCast(@alignCast(raw));
    const message = buildNestedStart(self.core.gpa, call_id, started_ms, call_actions) catch return;
    self.send(message);
}

pub fn buildNestedStart(
    gpa: std.mem.Allocator,
    call_id: []const u8,
    started_ms: i64,
    call_actions: []const tools.Action,
) std.mem.Allocator.Error!protocol.Message {
    return deep.dupe(gpa, protocol.Message{
        .tool_started = .{ .call_id = call_id, .started_ms = started_ms, .actions = call_actions },
    });
}

fn nestedOnResult(raw: *anyopaque, result: tools.ResultEvent) void {
    const self: *const Session = @ptrCast(@alignCast(raw));
    self.core.emitToolResult(self.id, result);
}

/// Concurrent tool calls from one reply and their results. A worker runs
/// each step for every call. The loop records each result when its call finishes.
pub const Batch = struct {
    session: *Session,
    tools: tools.Set,
    policy: tools.Policy,
    stream: *const Stream,
    calls: []const ToolCall,
    results: []Outcome,
    step: Step = .check,

    pub const Step = enum {
        /// Runs the `tool_call` hooks.
        check,
        /// Runs the calls that the hooks allow.
        run,
        /// Runs the `tool_result` hooks on the results of the calls that ran.
        change,
    };

    pub const Outcome = struct {
        arena: std.heap.ArenaAllocator,
        state: State = .unchecked,
        elapsed_ms: ?u64 = null,
        settled: ?Settled = null,
    };

    /// A result that the loop recorded and sent. `id` is null when the journal
    /// does not hold it.
    pub const Settled = struct { id: ?u32, time: i64 = 0 };

    /// The call at `index` in `batch` has its result.
    pub const Finished = struct { batch: *Batch, index: u32 };

    pub const State = union(enum) {
        unchecked,
        allowed,
        ran: tools.Result,
        done: tools.Result,
        out_of_memory,
    };

    /// The next calls from `index` on in the current reply that run together,
    /// up to `max_concurrent_calls`.
    pub fn init(session: *Session, index: u32) !Batch {
        const gpa = session.core.gpa;
        const ctx = &session.turn_context.?;
        const stream = &ctx.stream.?;
        const rest = stream.kept_calls[index..];
        const calls = rest[0..@min(rest.len, max_concurrent_calls)];
        const results = try gpa.alloc(Outcome, calls.len);
        for (results) |*outcome| outcome.* = .{ .arena = .init(gpa) };
        return .{
            .session = session,
            .tools = ctx.prompt.tools,
            .policy = ctx.prompt.policy,
            .stream = stream,
            .calls = calls,
            .results = results,
        };
    }

    pub fn deinit(self: *Batch) void {
        self.session.call_controls.clear(self.session.core.gpa, self.session.core.io, &self.session.abort);
        for (self.results) |*outcome| outcome.arena.deinit();
        self.session.core.gpa.free(self.results);
        self.* = undefined;
    }

    /// Whether the current step has work for some call.
    pub fn busy(self: *const Batch) bool {
        for (self.results) |outcome| switch (outcome.state) {
            .unchecked => return true,
            .allowed => if (self.step == .run) return true,
            .ran => if (self.step == .change) return true,
            .done, .out_of_memory => {},
        };
        return false;
    }

    /// The result of an allowed call that an interrupt kept from running.
    pub const aborted = "not run: aborted by user";

    pub fn answer(self: *Batch, text: []const u8) void {
        for (self.results) |*outcome| switch (outcome.state) {
            .unchecked, .allowed, .ran => {
                outcome.state = .{ .done = tools.plainResult(outcome.arena.allocator(), text, true) };
            },
            .done, .out_of_memory => {},
        };
    }
};

pub const restart_aborted = "interrupted by restart";

pub fn abortMessage(self: *const Session) []const u8 {
    return if (self.restart_interrupted.load(.acquire)) restart_aborted else Batch.aborted;
}

/// Runs `batch`'s current step for each call.
pub fn runStep(self: *Session, batch: *Batch) void {
    const core = self.core;
    if (batch.calls.len == 1) {
        self.stepCall(batch, 0);
    } else {
        var group: std.Io.Group = .init;
        defer group.cancel(core.io);
        for (0..batch.calls.len) |index| {
            const args = .{ self, batch, @as(u32, @intCast(index)) };
            group.concurrent(core.io, stepCall, args) catch @call(.auto, stepCall, args);
        }
        group.await(core.io) catch |err| switch (err) {
            error.Canceled => core.io.recancel(),
        };
    }
    if (batch.step != .change) return;
    batch.answer(self.abortMessage());
}

pub fn recordBatch(self: *Session, batch: *const Batch) !void {
    for (batch.calls, batch.results) |call, outcome| switch (outcome.state) {
        .done => |result| try self.recordResult(
            batch.stream,
            call.id,
            result,
            outcome.elapsed_ms,
            outcome.settled,
        ),
        .out_of_memory => return error.OutOfMemory,
        .unchecked, .allowed, .ran => unreachable,
    };
}

fn stepCall(self: *Session, batch: *Batch, index: u32) void {
    const outcome = &batch.results[index];
    const call = batch.calls[index];
    const arena = outcome.arena.allocator();
    switch (batch.step) {
        .check => switch (outcome.state) {
            .unchecked => outcome.state = self.checkCall(batch, arena, call) catch .out_of_memory,
            else => return,
        },
        .run => switch (outcome.state) {
            .allowed => {
                const ran = self.runCall(batch, outcome, arena, call) catch {
                    outcome.state = .out_of_memory;
                    return;
                };
                const next: Batch.State = switch (ran) {
                    .ran => |result| self.changeResult(batch, arena, call, result) catch .out_of_memory,
                    else => ran,
                };
                outcome.state = next;
                if (next == .done) self.finishCall(batch, index);
            },
            .done => self.finishCall(batch, index),
            else => return,
        },
        .change => switch (outcome.state) {
            .ran => |result| outcome.state = self.changeResult(batch, arena, call, result) catch .out_of_memory,
            else => return,
        },
    }
}

/// Passes the result to the loop, which records and sends it.
fn finishCall(self: *const Session, batch: *Batch, index: u32) void {
    const core = self.core;
    const finished: Batch.Finished = .{ .batch = batch, .index = index };
    core.events.putUncancelable(core.io, .{ .call_finished = finished }) catch unreachable;
}

fn checkCall(self: *Session, batch: *const Batch, arena: std.mem.Allocator, call: ToolCall) !Batch.State {
    if (!self.mayUse(call.name)) {
        return .{ .done = tools.plainResult(arena, "not run: this agent cannot use the tool", true) };
    }
    if (!batch.tools.contains(call.name)) {
        return .{ .done = tools.plainResult(arena, "not run: the request did not offer the tool", true) };
    }
    const ctx = try self.callContext(batch, arena, call);
    const made: HookCall = .{
        .id = call.id,
        .origin = .model,
        .name = call.name,
        .args_json = call.args_json,
        .run = ctx.env.metadata,
        .abort = ctx.call.abort,
    };
    const notice_sink: ?tools.Notify = if (ctx.runtime) |*rt| rt.asNotify() else null;
    const hooks = trace.begin("agent.tool_call");
    defer hooks.end();
    if (self.core.currentRegistry().checkCall(notice_sink, arena, made)) |blocked| return .{ .done = blocked };
    return .allowed;
}

pub const CallControl = struct {
    wire_id: []u8,
    can_background: bool,
    abort: Latch = .{},
    stopped: Latch = .{},
    detach: Latch = .{},
    parent_listener: Latch.Listener = .{},
    listening: bool = false,
    done: std.atomic.Value(bool) = .init(false),
};

pub const CallControls = struct {
    items: Locked([]CallControl) = .init(&.{}),

    pub fn prepare(self: *CallControls, session: *Session, batch: *const Batch) std.mem.Allocator.Error!void {
        const core = session.core;
        const gpa = core.gpa;
        self.clear(gpa, core.io, &session.abort);
        const list = try gpa.alloc(CallControl, batch.calls.len);
        var built: usize = 0;
        errdefer {
            for (list[0..built]) |*item| {
                if (item.listening) session.abort.unlisten(core.io, &item.parent_listener);
                gpa.free(item.wire_id);
            }
            gpa.free(list);
        }
        for (batch.calls, batch.results, list) |call, outcome, *item| {
            const wire_id = try session.wireId(call.id);
            const tool = core.currentRegistry().find(call.name);
            const can_bg = if (tool) |found| found.background else false;
            item.* = .{
                .wire_id = wire_id,
                .can_background = can_bg,
                .done = .init(outcome.state != .allowed),
            };
            built += 1;
        }
        for (list) |*item| {
            if (item.done.load(.acquire)) continue;
            item.parent_listener = .{ .latch = &item.abort };
            session.abort.listen(core.io, &item.parent_listener);
            item.listening = true;
        }
        _ = self.items.swap(core.io, list);
    }

    pub fn clear(self: *CallControls, gpa: std.mem.Allocator, io: std.Io, session_abort: *const Latch) void {
        const old = self.items.swap(io, &.{});
        if (old.len == 0) return;
        for (old) |*item| {
            if (item.listening) session_abort.unlisten(io, &item.parent_listener);
            gpa.free(item.wire_id);
        }
        gpa.free(old);
    }

    pub fn stop(self: *CallControls, io: std.Io, target_wire_id: ?[]const u8) bool {
        const guard = self.items.lock(io);
        defer guard.unlock(io);
        const target = findIn(guard.value.*, target_wire_id) orelse return false;
        target.stopped.set(io);
        target.abort.set(io);
        return true;
    }

    pub fn background(self: *CallControls, io: std.Io, target_wire_id: ?[]const u8) bool {
        const guard = self.items.lock(io);
        defer guard.unlock(io);
        const target = findIn(guard.value.*, target_wire_id) orelse return false;
        if (!target.can_background) return false;
        target.detach.set(io);
        return true;
    }

    fn findIn(items: []CallControl, target_wire_id: ?[]const u8) ?*CallControl {
        if (target_wire_id) |wanted| {
            for (items) |*item| {
                if (!item.done.load(.acquire) and std.mem.eql(u8, item.wire_id, wanted)) return item;
            }
            return null;
        }
        var idx = items.len;
        while (idx > 0) {
            idx -= 1;
            if (!items[idx].done.load(.acquire)) return &items[idx];
        }
        return null;
    }
};

fn runCall(
    self: *Session,
    batch: *const Batch,
    outcome: *Batch.Outcome,
    arena: std.mem.Allocator,
    call: ToolCall,
) !Batch.State {
    const span = trace.begin("agent.tool");
    defer span.end();
    const core = self.core;
    var ctx = try self.callContext(batch, arena, call);
    const index: usize = @divExact(@intFromPtr(outcome) - @intFromPtr(batch.results.ptr), @sizeOf(Batch.Outcome));
    const controls = self.call_controls.items.inner;
    const control: ?*CallControl = if (index < controls.len) &controls[index] else null;
    defer if (control) |ctrl| ctrl.done.store(true, .release);
    if (control) |ctrl| {
        ctx.call.abort = &ctrl.abort;
        ctx.call.stopped = &ctrl.stopped;
        if (ctrl.can_background) {
            if (ctx.turn) |*turn| turn.detach = &ctrl.detach;
        }
    }
    if (self.abort.isSet()) return .allowed;
    if (control) |ctrl| if (ctrl.stopped.isSet()) {
        return .{ .ran = tools.plainResult(arena, "[stopped by user]", true) };
    };
    const found = core.currentRegistry().find(call.name);
    const started: std.Io.Timestamp = .now(core.io, .awake);
    const result = Registry.execute(ctx, arena, call.name, found, call.args_json);
    outcome.elapsed_ms = @intCast(@max(0, started.untilNow(core.io, .awake).toMilliseconds()));
    if (result.is_error and self.restart_interrupted.load(.acquire)) {
        return .{ .done = tools.plainResult(arena, restart_aborted, true) };
    }
    return .{ .ran = result };
}

fn changeResult(
    self: *Session,
    batch: *const Batch,
    arena: std.mem.Allocator,
    call: ToolCall,
    result: tools.Result,
) !Batch.State {
    const ctx = try self.callContext(batch, arena, call);
    const made: HookCall = .{
        .id = call.id,
        .origin = .model,
        .name = call.name,
        .args_json = call.args_json,
        .run = ctx.env.metadata,
        .abort = ctx.call.abort,
    };
    const notice_sink: ?tools.Notify = if (ctx.runtime) |*rt| rt.asNotify() else null;
    const hooks = trace.begin("agent.tool_result");
    defer hooks.end();
    return .{ .done = self.core.currentRegistry().changeResult(notice_sink, arena, made, result) };
}

/// The id of a call in the messages to clients. A child agent's call ids have
/// the agent's id as prefix, so that two sessions cannot produce the same id.
pub fn wireId(self: *const Session, call_id: []const u8) ![]u8 {
    const gpa = self.core.gpa;
    if (self.isRoot()) return gpa.dupe(u8, call_id);
    return gpa.print("{s}/{s}", .{ self.id, call_id });
}

pub fn sendStart(self: *Session, stream: *const Stream, call: ToolCall) !void {
    if (self.hides(stream, call.id)) return;
    const core = self.core;
    const gpa = core.gpa;
    const tool = core.currentRegistry().find(call.name);
    const can_bg = if (tool) |found| found.background else false;
    const offered = [_]tools.Action{
        .{ .name = actions.tool_stop.name, .label = actions.tool_stop.label },
        .{ .name = actions.tool_background.name, .label = actions.tool_background.label },
    };
    const id = try self.wireId(call.id);
    defer gpa.free(id);
    const now = std.Io.Clock.real.now(core.io);
    const started_ms: i64 = @intCast(@divTrunc(now.nanoseconds, std.time.ns_per_ms));
    self.send(try buildNestedStart(gpa, id, started_ms, offered[0..if (can_bg) 2 else 1]));
}

fn recordUsage(self: *Session, model: *const models.Entry, name: []const u8, usage: provider.Usage) void {
    self.last_prefix_tokens = usage.input + usage.cache_read + usage.cache_write;
    self.context_tokens = usage.total();
    self.reportUsage(model, name, usage, self.context_tokens, true);
}

/// Records usage from an idle cache-warming ping without changing `context_tokens`.
pub fn recordWarmUsage(self: *Session, name: []const u8, context_window: u32, usage: provider.Usage) void {
    if (self.recorder()) |journal| self.keep(journal.usage(name, usage));
    const context: Core.ContextSize = .{ .tokens = self.context_tokens, .window = context_window };
    if (self.core.addUsage(self.id, name, usage, context)) |found| self.send(.{ .usage = found });
}

/// Records the usage of a model request made outside a step.
pub fn recordAuxiliaryUsage(self: *Session, used: Core.AuxiliaryUsage) void {
    if (self.recorder()) |journal| self.keep(journal.auxiliaryUsage(used.model, used.usage, used.cost_usd, used.time));
}

/// Keeps the last request. The caller holds `core.status` or owns an unpublished session.
pub fn keepLast(self: *Session, model: []const u8, request: provider.Usage, context: ?Core.ContextSize) void {
    const gpa = self.core.gpa;
    const name = gpa.dupe(u8, model) catch return;
    const kept: Core.ContextSize = context orelse if (self.last) |old|
        .{ .tokens = old.context_tokens, .window = old.context_window }
    else
        .{ .tokens = 0, .window = 0 };
    if (self.last) |old| gpa.free(old.model);
    self.last = .{
        .model = name,
        .request = request,
        .context_tokens = kept.tokens,
        .context_window = kept.window,
    };
}

/// Adds the usage of one request to the session and to the sessions above it.
fn reportUsage(
    self: *Session,
    model: *const models.Entry,
    name: []const u8,
    usage: provider.Usage,
    context_tokens: u64,
    step: bool,
) void {
    if (self.recorder()) |journal| {
        const usd = if (model.cost) |prices| meter.cost(prices, usage) else null;
        self.keep(journal.writeUsage(name, usage, step, usd));
    }
    const context: Core.ContextSize = .{ .tokens = context_tokens, .window = model.context_window };
    if (self.core.addUsage(self.id, name, usage, context)) |found| self.send(.{ .usage = found });
}

/// Summarizes the older history and keeps the summary in `context` for
/// `keepSummary`. Returns whether a summary came.
fn summarize(self: *Session, ctx: *TurnContext, why: Turn.Compaction) !bool {
    const core = self.core;
    const gpa = core.gpa;
    assert(ctx.summary == null);
    const now = ctx.now;
    const comp = core.currentCompaction();
    const limits = compaction.limits(comp, now.entry);
    const at = compaction.cut(self.history_state.inner.history.items(.message), limits.keep_recent) orelse {
        const text = "Nothing to compact: the conversation is not longer than what compaction keeps";
        switch (why) {
            .auto => {},
            .overflow => self.notify(.err, text),
            .manual => self.notify(.info, text),
        }
        return false;
    };
    const writer = switch (core.summaryWriter(now)) {
        .ready => |w| w,
        .unavailable => |model| {
            var buffer: [256]u8 = undefined;
            self.notify(.err, std.mem.print(&buffer, "Cannot compact: the model {s} is not available", .{model}) catch
                "Cannot compact: its model is not available");
            return false;
        },
    };

    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const prompt = try self.buildPrompt(
        arena,
        self.metadataWith(.{ .entry = writer.entry, .name = writer.name, .level = writer.level }),
        false,
    );
    const messages = try arena.alloc(Message, at + 1);
    @memcpy(messages[0..at], self.history_state.inner.history.items(.message)[0..at]);
    messages[at] = .{ .user = .{ .text = try compaction.request(arena, comp, ctx.instructions) } };

    core.setCompacting(self.id, true);
    defer core.setCompacting(self.id, false);
    const started: std.Io.Timestamp = .now(core.io, .awake);
    var summary: Summary = .{ .gpa = gpa };
    defer summary.deinit();
    var total_usage: ?provider.Usage = null;
    var diagnostics: provider.Diagnostics = .{};
    var reply: provider.StreamError!provider.Finish = undefined;
    var retrying = false;
    defer if (retrying) core.setRetry(self.id, null);
    for (0..@as(usize, core.retry.max_retries) + 1) |attempt| {
        summary.text.clearRetainingCapacity();
        summary.usage = null;
        summary.calls = 0;
        summary.out_of_memory = false;
        diagnostics = .{};
        reply = writer.provider.stream(
            .{
                .system = prompt.system,
                .system_static_len = prompt.system_static_len,
                .messages = messages,
                .tools = prompt.tools,
                .model = writer.entry,
                .level = writer.level,
                .session_id = self.core.id,
            },
            summary.sink(),
            &self.abort,
            &diagnostics,
        );
        if (summary.usage) |used| {
            if (total_usage) |*acc| acc.add(used) else total_usage = used;
        }
        if (reply) |_| break else |err| {
            if (self.abort.isSet() or err == error.OutOfMemory or !diagnostics.retryable) break;
            if (attempt >= core.retry.max_retries) break;
            if (!self.waitRetryAttempt(
                writer.entry.name,
                @intCast(attempt + 1),
                &diagnostics,
                true,
                &retrying,
                true,
            )) break;
        }
    }

    const elapsed = started.durationTo(std.Io.Timestamp.now(core.io, .awake)).toMilliseconds();
    const elapsed_ms: u64 = @intCast(@max(0, elapsed));
    const text = std.mem.trim(u8, summary.text.items, &std.ascii.whitespace);
    const ok = if (reply) |_| !summary.out_of_memory and text.len > 0 and !self.abort.isSet() else |_| false;
    ctx.summary = .{
        .writer = .{ .entry = writer.entry, .name = writer.name, .level = writer.level },
        .usage = total_usage,
        .at = @intCast(at),
        .elapsed_ms = elapsed_ms,
    };
    if (ok) {
        ctx.summary.?.text = try gpa.dupe(u8, text);
        return true;
    }
    if (self.abort.isSet()) return false;
    if (reply) |_| {} else |err| if (err == error.OutOfMemory) return error.OutOfMemory;
    if (summary.out_of_memory) return error.OutOfMemory;
    const detail = diagnostics.message();
    const failure = if (reply) |_|
        (if (summary.calls > 0)
            "the model called a tool instead of writing a summary"
        else
            "the model wrote no summary")
    else |_| if (detail.len == 0) "provider error" else detail;
    var buffer: [64 + diagnostics.buffer.len]u8 = undefined;
    self.notify(.err, std.mem.print(&buffer, "Compaction failed: {s}", .{failure}) catch "Compaction failed");
    return false;
}

/// Records the kept summary's usage. Replaces the older history with the
/// summary when one came.
fn keepSummary(self: *Session, ctx: *TurnContext) void {
    const gpa = self.core.gpa;
    const summarized = ctx.summary orelse return;
    ctx.summary = null;
    const messages = self.history_state.inner.history.items(.message);
    const before = if (self.context_tokens > 0) self.context_tokens else compaction.estimateAll(messages);
    const after = if (summarized.text) |text|
        before -| compaction.estimateAll(messages[0..summarized.at]) +
            compaction.estimate(.{ .summary = text }) + provider.summary_intro.len / 4
    else
        before;
    if (summarized.usage) |usage| {
        if (summarized.text != null) self.context_tokens = after;
        self.reportUsage(summarized.writer.entry, summarized.writer.name, usage, self.context_tokens, false);
    }
    const text = summarized.text orelse return;
    assert(summarized.at >= 1);
    const kept = self.history_state.inner.history.len - summarized.at;
    const summary_time = self.clock();
    const id = self.recordEntry(if (self.recorder()) |journal|
        journal.compaction(text, kept, before, after, summarized.writer.name, summarized.elapsed_ms)
    else
        null);
    {
        const history_guard = self.history_state.lock(self.core.io);
        defer history_guard.unlock(self.core.io);
        Journal.compactHistory(
            gpa,
            &history_guard.value.history,
            summarized.at,
            .{ .id = id, .time = summary_time, .message = .{ .summary = text } },
        ) catch unreachable;
        const kept_ids = history_guard.value.history.items(.id);
        var write: usize = 0;
        for (self.posts.items) |post| {
            const model = post.visibility != .user and post.text.len > 0;
            if (model and std.mem.findScalar(u32, kept_ids, post.id) == null) {
                Journal.freePost(gpa, post);
                continue;
            }
            self.posts.items[write] = post;
            write += 1;
        }
        self.posts.shrinkRetainingCapacity(write);
    }
    self.clearLastPrompt();
    self.context_tokens = after;
    self.send(.{ .compaction = .{
        .id = self.sharedId(id),
        .tokens_before = before,
        .tokens_after = after,
        .elapsed_ms = summarized.elapsed_ms,
    } });
}

fn skipRemaining(self: *Session, stream: *const Stream, index: u32) !void {
    const skip = self.abortMessage();
    for (stream.kept_calls[index..]) |call| try self.recordPlain(stream, call.id, skip);
}

/// Records a failed result that the core wrote itself.
fn recordPlain(self: *Session, stream: *const Stream, call_id: []const u8, text: []const u8) !void {
    var arena_state: std.heap.ArenaAllocator = .init(self.core.gpa);
    defer arena_state.deinit();
    try self.recordResult(stream, call_id, tools.plainResult(arena_state.allocator(), text, true), null, null);
}

/// Adds a result to the model history. Records and sends it first unless the
/// loop already settled it.
fn recordResult(
    self: *Session,
    stream: *const Stream,
    call_id: []const u8,
    result: tools.Result,
    elapsed_ms: ?u64,
    settled: ?Batch.Settled,
) !void {
    const gpa = self.core.gpa;
    {
        const history_guard = self.history_state.lock(self.core.io);
        defer history_guard.unlock(self.core.io);
        try history_guard.value.history.ensureUnusedCapacity(gpa, 1);
    }
    const id = try gpa.dupe(u8, call_id);
    errdefer gpa.free(id);
    const text = try validText(gpa, result.text);
    errdefer gpa.free(text);
    const images = try provider.dupeImages(gpa, result.images);
    const raw_details = result.journalDetails();
    const details_copy = if (raw_details.len > 0) try gpa.dupe(u8, raw_details) else "";
    errdefer if (details_copy.len > 0) gpa.free(details_copy);
    const result_time: i64 = if (settled) |known| known.time else self.clock();
    const entry_id = if (settled) |known|
        self.recordEntry(if (known.id) |recorded| recorded else null)
    else blk: {
        const recorded = self.recordEntry(if (self.recorder()) |journal|
            self.writeResult(journal, call_id, result, elapsed_ms, result_time)
        else
            null);
        const shared = self.sharedId(recorded);
        const message = self.resultMessage(stream, call_id, result, elapsed_ms, result_time, shared) catch null;
        if (message) |made| self.send(made);
        break :blk recorded;
    };
    const history_guard = self.history_state.lock(self.core.io);
    defer history_guard.unlock(self.core.io);
    history_guard.value.history.appendAssumeCapacity(.{
        .id = entry_id,
        .time = result_time,
        .is_error = result.is_error,
        .details = details_copy,
        .message = .{
            .tool_result = .{
                .call_id = id,
                .text = text,
                .images = images,
            },
        },
    });
}

/// A copy of `text` in valid UTF-8, which the request JSON needs.
fn validText(gpa: std.mem.Allocator, text: []const u8) ![]const u8 {
    if (std.unicode.utf8ValidateSlice(text)) return gpa.dupe(u8, text);
    return gpa.print("{f}", .{std.unicode.fmtUtf8(text)});
}

const ResultParts = struct { summary: Block = .{}, external: Core.ExternalizedParts };

fn resultParts(self: *const Session, arena: std.mem.Allocator, result: tools.Result) !ResultParts {
    const text = try validText(arena, result.text);
    const parts = try tools.content.splitForModel(arena, text, result.images, result.body);
    return .{
        .summary = try .init(arena, result.summary),
        .external = self.core.externalizeToolResultParts(arena, parts) catch .{ .parts = parts },
    };
}

/// Writes a result to `journal` and returns its id. Writes only the text when
/// memory runs out. Safe on the loop while a worker holds the session.
pub fn writeResult(
    self: *const Session,
    journal: *Journal,
    call_id: []const u8,
    result: tools.Result,
    elapsed_ms: ?u64,
    time: i64,
) Journal.Error!u32 {
    var arena_state: std.heap.ArenaAllocator = .init(self.core.gpa);
    defer arena_state.deinit();
    const text = if (std.unicode.utf8ValidateSlice(result.text)) result.text else "";
    const plain = [_]tools.content.Part{.{
        .bundle = .{ .entries = &.{.{ .mime = tools.content.mime_plain, .value = .{ .text = text } }} },
    }};
    const parts: ResultParts = self.resultParts(arena_state.allocator(), result) catch
        .{ .external = .{ .parts = &plain } };
    return journal.toolResultWithArtifacts(
        call_id,
        result.is_error,
        parts.summary,
        parts.external.parts,
        parts.external.artifacts,
        time,
        elapsed_ms,
        result.journalDetails(),
    );
}

/// The message that shows a result to clients. Null when they do not see the call.
pub fn resultMessage(
    self: *const Session,
    stream: *const Stream,
    call_id: []const u8,
    result: tools.Result,
    elapsed_ms: ?u64,
    time: i64,
    entry_id: ?u32,
) !?protocol.Message {
    if (self.hides(stream, call_id)) return null;
    const gpa = self.core.gpa;
    const id = try self.wireId(call_id);
    errdefer gpa.free(id);
    const summary: Block = try .init(gpa, result.summary);
    errdefer summary.deinit(gpa);
    return .{ .tool_result = .{
        .id = entry_id,
        .call_id = id,
        .is_error = result.is_error,
        .summary = summary,
        .body = try tools.content.dupeBody(gpa, result.body),
        .time = time,
        .elapsed_ms = elapsed_ms,
    } };
}

fn dropShown(self: *Session, stream: *const Stream) void {
    if (self.quiet) return;
    for (stream.calls.items, 0..) |call, index| {
        if (showsNothing(stream.shown.items, index)) continue;
        self.sendNotRun(call.id);
    }
    for (stream.streaming_calls.items) |entry| {
        if (!entry.shown or entry.completed) continue;
        self.sendNotRun(entry.id);
    }
}

fn sendNotRun(self: *Session, raw_id: []const u8) void {
    const gpa = self.core.gpa;
    const id = self.wireId(raw_id) catch return;
    const text = gpa.dupe(u8, "not run") catch {
        gpa.free(id);
        return;
    };
    self.send(.{ .tool_result = .{
        .call_id = id,
        .is_error = true,
        .summary = .{ .text = text },
        .body = &.{},
        .time = self.clock(),
    } });
}

fn discardStream(self: *Session, stream: *const Stream) void {
    const gpa = self.core.gpa;
    var discarded: std.ArrayList([]const u8) = .empty;
    if (!self.quiet) {
        for (stream.streaming_calls.items) |entry| {
            if (!entry.shown or entry.completed) continue;
            const id = self.wireId(entry.id) catch continue;
            discarded.append(gpa, id) catch gpa.free(id);
        }
        for (stream.calls.items, 0..) |call, index| {
            if (showsNothing(stream.shown.items, index)) continue;
            const id = self.wireId(call.id) catch continue;
            discarded.append(gpa, id) catch gpa.free(id);
        }
    }
    if (stream.text.items.len == 0 and stream.thinking.items.len == 0 and discarded.items.len == 0) {
        discarded.deinit(gpa);
        return;
    }
    const calls = discarded.toOwnedSlice(gpa) catch {
        for (discarded.items) |id| gpa.free(id);
        discarded.deinit(gpa);
        return;
    };
    self.send(.{ .stream_discarded = .{
        .text = stream.text.items.len,
        .thinking = stream.thinking.items.len,
        .calls = calls,
    } });
}

/// One request's reply. Collects the streamed answer and forwards every
/// delta toward clients. After the reply is kept, holds its calls until the
/// next request.
pub const Stream = struct {
    session: *Session,
    text: std.ArrayList(u8) = .empty,
    thinking: std.ArrayList(u8) = .empty,
    calls: std.ArrayList(ToolCall) = .empty,
    /// UI display metadata recorded for each call in `calls`. Allocated in `arena`.
    shown: std.ArrayList(?Journal.Assistant.Shown) = .empty,
    /// In-progress tool calls started during streaming before completion.
    streaming_calls: std.ArrayList(StreamingCall) = .empty,
    arena: std.heap.ArenaAllocator,
    usage: ?provider.Usage = null,
    /// When the reply started, in Unix milliseconds. Null until its first
    /// text, thinking or call.
    time: ?i64 = null,
    /// The full name of the model that is asked.
    model: []const u8,
    state: ?provider.State = null,
    /// Part of the reply was dropped.
    out_of_memory: bool = false,
    /// Clears transient retry state when the first reply event arrives.
    clear_retry: bool = false,
    diagnostics: provider.Diagnostics = .{},
    /// The kept reply's id for clients.
    id: ?u32 = null,
    /// The kept reply's calls. The history owns them.
    kept_calls: []const ToolCall = &.{},
    /// The ids of the kept calls hidden from clients. In `arena`.
    hidden: []const []const u8 = &.{},

    const streaming_delay_ms: i64 = 1500;
    const progress_min_bytes: usize = 1024;
    const progress_min_ms: i64 = 150;

    const StreamingCall = struct {
        id: []u8,
        name: []u8,
        partial: PartialObject,
        bytes: usize = 0,
        started_ms: i64 = 0,
        last_check_ms: ?i64 = null,
        last_progress_bytes: usize = 0,
        last_progress_ms: ?i64 = null,
        last_summary_hash: u64 = 0,
        shown: bool = false,
        completed: bool = false,
    };

    pub fn deinit(self: *Stream) void {
        const gpa = self.session.core.gpa;
        self.text.deinit(gpa);
        self.thinking.deinit(gpa);
        for (self.calls.items) |call| call.deinit(gpa);
        self.calls.deinit(gpa);
        for (self.streaming_calls.items) |*entry| {
            gpa.free(entry.id);
            gpa.free(entry.name);
            entry.partial.deinit();
        }
        self.streaming_calls.deinit(gpa);
        if (self.state) |state| state.deinit(gpa);
        self.arena.deinit();
        self.* = undefined;
    }

    pub fn sink(self: *Stream) provider.StreamSink {
        return .{
            .ctx = self,
            .text_delta = onText,
            .thinking_delta = onThinking,
            .tool_call_start = onCallStart,
            .tool_call_delta = onCallDelta,
            .tool_call = onCall,
            .usage = onUsage,
            .state = onState,
        };
    }

    fn onUsage(ctx: *anyopaque, usage: provider.Usage) void {
        const self: *Stream = @ptrCast(@alignCast(ctx));
        self.usage = usage;
    }

    fn onState(ctx: *anyopaque, state: provider.State) void {
        const self: *Stream = @ptrCast(@alignCast(ctx));
        const gpa = self.session.core.gpa;
        const kept = (provider.State{ .shape = state.shape, .model = self.model, .json = state.json }).dupe(gpa) catch
            return self.failOutOfMemory();
        if (self.state) |old| old.deinit(gpa);
        self.state = kept;
    }

    fn begin(self: *Stream) void {
        if (self.time != null) return;
        trace.mark("agent.first_token");
        if (self.clear_retry) {
            self.clear_retry = false;
            self.session.core.setRetry(self.session.id, null);
        }
        const time = self.session.clock();
        self.time = time;
        self.session.send(.{ .reply_started = .{ .time = time } });
    }

    fn onText(ctx: *anyopaque, delta: []const u8) void {
        const self: *Stream = @ptrCast(@alignCast(ctx));
        const gpa = self.session.core.gpa;
        self.begin();
        self.text.appendSlice(gpa, delta) catch return self.failOutOfMemory();
        const copy = gpa.dupe(u8, delta) catch return;
        self.session.send(.{ .text_delta = copy });
    }

    fn onThinking(ctx: *anyopaque, delta: []const u8) void {
        const self: *Stream = @ptrCast(@alignCast(ctx));
        const gpa = self.session.core.gpa;
        self.begin();
        self.thinking.appendSlice(gpa, delta) catch return self.failOutOfMemory();
        const copy = gpa.dupe(u8, delta) catch return;
        self.session.send(.{ .thinking_delta = copy });
    }

    fn findStreamingCall(self: *Stream, id: []const u8) ?*StreamingCall {
        for (self.streaming_calls.items) |*entry| {
            if (std.mem.eql(u8, entry.id, id)) return entry;
        }
        return null;
    }

    fn onCallStart(ctx: *anyopaque, id: []const u8, name: []const u8) void {
        const self: *Stream = @ptrCast(@alignCast(ctx));
        self.begin();
        if (self.session.quiet) return;
        self.startStreamingCall(id, name) catch self.failOutOfMemory();
    }

    fn startStreamingCall(self: *Stream, id: []const u8, name: []const u8) std.mem.Allocator.Error!void {
        if (self.findStreamingCall(id) != null) return;
        const gpa = self.session.core.gpa;
        const owned_id = try gpa.dupe(u8, id);
        errdefer gpa.free(owned_id);
        const owned_name = try gpa.dupe(u8, name);
        errdefer gpa.free(owned_name);
        try self.streaming_calls.append(gpa, .{
            .id = owned_id,
            .name = owned_name,
            .partial = .init(gpa),
            .started_ms = self.session.clock(),
        });
    }

    fn onCallDelta(ctx: *anyopaque, id: []const u8, delta: []const u8) void {
        const self: *Stream = @ptrCast(@alignCast(ctx));
        if (self.session.quiet or delta.len == 0) return;
        const entry = self.findStreamingCall(id) orelse return;
        if (entry.completed) return;
        entry.bytes += delta.len;
        entry.partial.feed(delta);
        const now_ms = self.session.clock();
        if (!entry.shown) {
            if (now_ms - entry.started_ms < streaming_delay_ms) return;
            if (entry.last_check_ms) |last| if (now_ms - last < progress_min_ms) return;
            entry.last_check_ms = now_ms;
            self.updateStreamingView(entry, now_ms);
            return;
        }
        const bytes_due = entry.bytes - entry.last_progress_bytes >= progress_min_bytes;
        const time_due = now_ms - (entry.last_progress_ms orelse entry.started_ms) >= progress_min_ms;
        if (!bytes_due and !time_due) return;
        self.updateStreamingView(entry, now_ms);
    }

    fn updateStreamingView(self: *Stream, entry: *StreamingCall, now_ms: i64) void {
        const gpa = self.session.core.gpa;
        var scratch_state: std.heap.ArenaAllocator = .init(gpa);
        defer scratch_state.deinit();
        const scratch = scratch_state.allocator();
        const snap = entry.partial.snapshot(scratch) catch return;
        const shown = renderCall(scratch, self.session, entry.name, snap, true) catch return;
        switch (shown) {
            .nothing => {
                if (entry.shown) {
                    entry.shown = false;
                    self.discardStreamingCall(entry.id);
                }
                return;
            },
            .view => |view| {
                const hash = streamingSummaryHash(view.name orelse entry.name, view.summary);
                if (!entry.shown or hash != entry.last_summary_hash) {
                    self.sendStreamingCall(entry.id, view.name orelse entry.name, view.icon, view.summary) catch return;
                    entry.shown = true;
                    entry.last_summary_hash = hash;
                }
            },
        }
        entry.last_progress_bytes = entry.bytes;
        entry.last_progress_ms = now_ms;
        self.sendStreamingProgress(entry.id, entry.bytes);
    }

    fn sendStreamingCall(
        self: *Stream,
        raw_id: []const u8,
        name: []const u8,
        raw_icon: ?[]const u8,
        summary: Block,
    ) !void {
        try self.sendCall(raw_id, .{
            .call_id = "",
            .name = name,
            .icon = raw_icon,
            .summary = summary,
            .body = &.{},
            .streaming = true,
        });
    }

    /// Sends a copy of `call` with the wire ID of `raw_id`.
    fn sendCall(self: *Stream, raw_id: []const u8, call: @FieldType(protocol.Message, "tool_call")) !void {
        const gpa = self.session.core.gpa;
        const id = try self.session.wireId(raw_id);
        defer gpa.free(id);
        var sent = call;
        sent.call_id = id;
        self.session.send(try deep.dupe(gpa, protocol.Message{ .tool_call = sent }));
    }

    fn streamingSummaryHash(name: []const u8, summary: Block) u64 {
        var hasher: std.hash.Wyhash = .init(0);
        hasher.update(name);
        hasher.update("\x00");
        hasher.update(summary.text);
        hasher.update(std.mem.sliceAsBytes(summary.runs));
        return hasher.final();
    }

    fn sendStreamingProgress(self: *Stream, raw_id: []const u8, bytes: usize) void {
        const gpa = self.session.core.gpa;
        var scratch_buf: [64]u8 = undefined;
        var fixed: std.heap.FixedBufferAllocator = .init(&scratch_buf);
        const size = tools.sizeText(fixed.allocator(), bytes) catch return;
        const wire_id = self.session.wireId(raw_id) catch return;
        const text = gpa.print("generating\u{2026} {s}", .{size}) catch {
            gpa.free(wire_id);
            return;
        };
        self.session.send(.{ .tool_progress = .{
            .call_id = wire_id,
            .text = text,
        } });
    }

    fn onCall(ctx: *anyopaque, call: ToolCall) void {
        const self: *Stream = @ptrCast(@alignCast(ctx));
        const gpa = self.session.core.gpa;
        self.begin();
        const owned = call.dupe(gpa) catch return self.failOutOfMemory();
        self.calls.append(gpa, owned) catch {
            owned.deinit(gpa);
            return self.failOutOfMemory();
        };
        const shown = renderCall(
            self.arena.allocator(),
            self.session,
            owned.name,
            owned.args_json,
            false,
        ) catch return self.failOutOfMemory();
        self.shown.append(self.arena.allocator(), shown) catch return self.failOutOfMemory();
        const was_streaming = if (self.findStreamingCall(owned.id)) |entry| blk: {
            entry.completed = true;
            break :blk entry.shown;
        } else false;
        if (self.session.quiet) return;
        switch (shown) {
            .view => |view| self.show(call, view) catch self.failOutOfMemory(),
            .nothing => if (was_streaming) self.discardStreamingCall(call.id),
        }
    }

    fn discardStreamingCall(self: *Stream, raw_id: []const u8) void {
        const gpa = self.session.core.gpa;
        const wire_id = self.session.wireId(raw_id) catch return;
        const ids = gpa.alloc([]const u8, 1) catch {
            gpa.free(wire_id);
            return;
        };
        ids[0] = wire_id;
        self.session.send(.{ .stream_discarded = .{ .calls = ids } });
    }

    fn failOutOfMemory(self: *Stream) void {
        self.out_of_memory = true;
    }

    fn show(self: *Stream, call: ToolCall, shown: Journal.Assistant.View) !void {
        try self.sendCall(call.id, .{
            .call_id = "",
            .name = shown.name orelse call.name,
            .icon = shown.icon,
            .summary = shown.summary,
            .body = shown.body,
        });
    }

    /// How a UI shows a call of the tool `name`.
    fn renderCall(
        arena: std.mem.Allocator,
        session: *const Session,
        name: []const u8,
        args_json: []const u8,
        partial: bool,
    ) !Journal.Assistant.Shown {
        const span = trace.begin("agent.render_call");
        defer span.end();
        const core = session.core;
        const ctx: tools.RenderContext = .{
            .cwd = session.place.cwd,
            .session = if (session.core.recorded()) session.core.id else null,
            .tools = .{
                .registry = core.currentRegistry(),
                .policy = try session.toolPolicy(arena, &.{}),
            },
            .partial = partial,
        };
        const rendered = try core.currentRegistry().renderCall(arena, ctx, name, args_json) orelse return .nothing;
        const renamed = if (rendered.name) |shown| !std.mem.eql(u8, shown, name) else false;
        return .{ .view = .{
            .name = if (renamed) rendered.name else null,
            .icon = rendered.icon,
            .summary = try .init(arena, rendered.summary),
            .body = rendered.body,
        } };
    }
};

/// Takes the reply that holds a summary. Nothing of it goes to clients.
const Summary = struct {
    gpa: std.mem.Allocator,
    text: std.ArrayList(u8) = .empty,
    calls: usize = 0,
    usage: ?provider.Usage = null,
    out_of_memory: bool = false,

    pub fn deinit(self: *Summary) void {
        self.text.deinit(self.gpa);
        self.* = undefined;
    }

    pub fn sink(self: *Summary) provider.StreamSink {
        return .{
            .ctx = self,
            .text_delta = textDelta,
            .thinking_delta = null,
            .tool_call = takeCall,
            .usage = takeUsage,
            .state = null,
        };
    }

    fn textDelta(ctx: *anyopaque, delta: []const u8) void {
        const self: *Summary = @ptrCast(@alignCast(ctx));
        self.text.appendSlice(self.gpa, delta) catch {
            self.out_of_memory = true;
        };
    }

    fn takeCall(ctx: *anyopaque, _: ToolCall) void {
        const self: *Summary = @ptrCast(@alignCast(ctx));
        self.calls += 1;
    }

    fn takeUsage(ctx: *anyopaque, used: provider.Usage) void {
        const self: *Summary = @ptrCast(@alignCast(ctx));
        self.usage = used;
    }
};

const testing = std.testing;

test "onState replaces an earlier state without leaking it" {
    var fake_agent: Core = undefined;
    fake_agent.gpa = testing.allocator;
    var session: Session = .{
        .core = &fake_agent,
        .id = "",
        .selection = undefined,
        .vars = undefined,
        .memory = undefined,
        .place = undefined,
    };
    var stream: Stream = .{
        .session = &session,
        .arena = .init(testing.allocator),
        .model = "fake/model",
    };
    defer stream.deinit();

    const s = stream.sink();
    s.state.?(s.ctx, .{ .shape = .anthropic_messages, .model = "", .json = "{\"id\":1}" });
    s.state.?(s.ctx, .{ .shape = .anthropic_messages, .model = "", .json = "{\"id\":2}" });
    try testing.expect(!stream.out_of_memory);
    try testing.expectEqualStrings("{\"id\":2}", stream.state.?.json);
    try testing.expectEqualStrings("fake/model", stream.state.?.model);
}

test "cleanRetryReason strips redundant retry-after parenthetical when delay is active" {
    var buffer: [256]u8 = undefined;
    try testing.expectEqualStrings(
        "HTTP 502: gateway | 502: Bad gateway",
        cleanRetryReason(&buffer, "HTTP 502 (retry after 60s): gateway | 502: Bad gateway\nextra", true),
    );
    try testing.expectEqualStrings(
        "HTTP 429 (retry after 5s): slow",
        cleanRetryReason(&buffer, "HTTP 429 (retry after 5s): slow", false),
    );
    try testing.expectEqualStrings(
        "SocketUnconnected",
        cleanRetryReason(&buffer, "SocketUnconnected", true),
    );
}
