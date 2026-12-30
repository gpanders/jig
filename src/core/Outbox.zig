//! Per-connection non-blocking message outbox with delta coalescing and
//! overflow recovery.
//!
//! The core queues messages with `put` without waiting while a dedicated
//! writer task drains them to the client's sink. Adjacent text, thinking, and
//! same-call tool output deltas coalesce in place. When queued bytes exceed
//! `limit_bytes`, the outbox discards droppable messages until the writer
//! catches up and reports the client stale. Responses, returned prompts,
//! dialog messages, surface removals, agent starts, UI options, restarts,
//! and UI actions are kept.
//! A `messages_dropped` message marks the client current again.
//! When everything queued exceeds `hard_factor` times `limit_bytes`, the outbox
//! frees it all and sets `gave_up`, so a client that never reads stays bounded.
//! A message that cannot be queued, or that `lose` reports lost, makes the
//! client stale when it is droppable. Otherwise it sets `gave_up` the same way.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;

const Locked = @import("../base/locked.zig").Locked;
const protocol = @import("../protocol/protocol.zig");
const Message = protocol.Message;

pub const ClientSink = protocol.Sink(protocol.Delivery, .blocking);
const assert = std.debug.assert;

const Outbox = @This();

pub const hard_factor = 32;

gpa: Allocator,
io: Io,
client: ClientSink,
limit_bytes: u32,
report: Report,
state: Locked(State) = .init(.{}),

const State = struct {
    entries: std.ArrayList(Entry) = .empty,
    bytes: u32 = 0,
    queued: u64 = 0,
    closed: bool = false,
    /// A `mark` waits for the messages queued before it.
    marked: bool = false,
    sync: Sync = .current,
    /// Set by `put` once the queue passed the hard limit. Later messages are freed.
    gave_up: bool = false,
};

/// Whether a message counts toward `limit_bytes`.
pub const Budget = enum {
    limited,
    /// State snapshots after an attach or dropped messages, and whole replies.
    /// The session and the output limit of the model already bound them.
    exempt,
};

pub const News = enum {
    /// Messages were dropped and the client has drained again. The client needs the current state.
    stale,
    /// The client's sink refused a message. Later messages are dropped.
    gone,
    /// The messages queued before a `mark` went to the client.
    marked,
    /// Queued messages passed the hard limit. Later messages are freed.
    gave_up,
};

/// Gets the news of the writer task, and `gave_up` from the task that puts.
/// Must not wait.
pub const Report = struct {
    ctx: *anyopaque,
    run: *const fn (ctx: *anyopaque, news: News) void,

    fn deliver(self: Report, news: News) void {
        self.run(self.ctx, news);
    }
};

const Entry = struct {
    message: Message,
    /// Owned.
    agent: ?[]const u8,
    budget: Budget,
    bytes: u32,
    size: u32,
    /// Coalesced delta text replacing `message`'s text slice when non-empty.
    joined: std.ArrayList(u8) = .empty,

    fn settle(self: *Entry, gpa: Allocator) Message {
        if (self.joined.capacity == 0) return self.message;
        const text = textOf(&self.message).?;
        text.* = self.joined.toOwnedSlice(gpa) catch shrunk: {
            self.joined.deinit(gpa);
            break :shrunk "";
        };
        return self.message;
    }

    fn deinit(self: *Entry, gpa: Allocator) void {
        self.settle(gpa).deinit(gpa);
        if (self.agent) |agent| gpa.free(agent);
        self.* = undefined;
    }
};

const Sync = enum {
    current,
    lost,
    asked,
};

/// Creates an outbox for `client`. Caller must start `write` on a separate task.
pub fn create(gpa: Allocator, io: Io, client: ClientSink, limit_bytes: u32, report: Report) Allocator.Error!*Outbox {
    assert(limit_bytes > 0);
    const self = try gpa.create(Outbox);
    self.* = .{ .gpa = gpa, .io = io, .client = client, .limit_bytes = limit_bytes, .report = report };
    return self;
}

/// Frees the outbox once its writer returned, or when it never started.
pub fn destroy(self: *Outbox) void {
    for (self.state.inner.entries.items) |*entry| entry.deinit(self.gpa);
    self.state.inner.entries.deinit(self.gpa);
    self.gpa.destroy(self);
}

/// Takes ownership of `message` and queues it for the client without waiting
/// on the writer. `agent` names the subscription it belongs to. Null for a
/// response or a message about the whole session.
pub fn put(self: *Outbox, agent: ?[]const u8, message: Message, budget: Budget) void {
    var shown = message;
    protocol.showToolNames(self.gpa, &shown);
    if (self.queue(agent, shown, budget) == .gave_up) self.report.deliver(.gave_up);
}

/// Notes that a message of kind `tag` for the client was lost. The client
/// is then stale if it can miss such a message. Otherwise the outbox
/// abandons the client and reports `gave_up`.
pub fn lose(self: *Outbox, tag: std.meta.Tag(Message)) void {
    const gave_up = gave_up: {
        const guard = self.state.lock(self.io);
        defer guard.unlock(self.io);
        if (guard.value.gave_up or guard.value.closed) return;
        if (canDrop(tag)) {
            self.markMissed(guard);
            return;
        }
        self.abandon(guard.value);
        break :gave_up true;
    };
    if (gave_up) self.report.deliver(.gave_up);
}

/// Asks the writer for `marked` once the messages queued before now went to
/// the client. An outbox that gave up reports no mark.
pub fn mark(self: *Outbox) void {
    const guard = self.state.lock(self.io);
    defer guard.unlock(self.io);
    assert(!guard.value.closed);
    if (guard.value.gave_up) return;
    guard.value.marked = true;
    guard.signal(self.io);
}

const Queued = enum { queued, gave_up };

fn queue(self: *Outbox, agent: ?[]const u8, message: Message, budget: Budget) Queued {
    const full = sizeOf(message);
    const guard = self.state.lock(self.io);
    defer guard.unlock(self.io);
    const state = guard.value;
    assert(!state.closed);
    if (state.gave_up) {
        message.deinit(self.gpa);
        return .queued;
    }
    if (state.queued + full > @as(u64, self.limit_bytes) * hard_factor) {
        self.abandon(state);
        message.deinit(self.gpa);
        return .gave_up;
    }
    if (message == .messages_dropped) state.sync = .current;
    return self.enqueue(guard, agent, message, budget, full);
}

/// Frees the queued messages and every later one, and sets `gave_up`.
fn abandon(self: *Outbox, state: *State) void {
    for (state.entries.items) |*entry| entry.deinit(self.gpa);
    state.entries.clearRetainingCapacity();
    state.bytes = 0;
    state.queued = 0;
    state.marked = false;
    state.gave_up = true;
}

fn enqueue(
    self: *Outbox,
    guard: Locked(State).Guard,
    agent: ?[]const u8,
    message: Message,
    budget: Budget,
    full: u32,
) Queued {
    const state = guard.value;
    const droppable = budget == .limited and canDrop(message);
    if (droppable and state.sync != .current) {
        message.deinit(self.gpa);
        return .queued;
    }
    const size: u32 = if (budget == .limited) full else 0;
    if (self.limit_bytes -| state.bytes < size) {
        const dropped = self.dropAll(state);
        if (dropped > 0 or droppable) self.markMissed(guard);
        if (droppable) {
            message.deinit(self.gpa);
            return .queued;
        }
    }
    defer guard.signal(self.io);
    if (self.join(state, agent, message, budget, size, full)) return .queued;
    const owned = if (agent) |name| self.gpa.dupe(u8, name) catch {
        return self.lost(guard, message, droppable);
    } else null;
    state.entries.append(self.gpa, .{
        .message = message,
        .agent = owned,
        .budget = budget,
        .bytes = size,
        .size = full,
    }) catch {
        if (owned) |name| self.gpa.free(name);
        return self.lost(guard, message, droppable);
    };
    state.bytes +|= size;
    state.queued += full;
    return .queued;
}

/// Frees `message`, which could not be queued, and marks the client stale
/// or abandons it.
fn lost(self: *Outbox, guard: Locked(State).Guard, message: Message, droppable: bool) Queued {
    message.deinit(self.gpa);
    if (droppable) {
        self.markMissed(guard);
        return .queued;
    }
    self.abandon(guard.value);
    return .gave_up;
}

/// Closes the outbox so the writer drains remaining messages and returns.
pub fn close(self: *Outbox) void {
    const guard = self.state.lock(self.io);
    defer guard.unlock(self.io);
    assert(!guard.value.closed);
    guard.value.closed = true;
    guard.signal(self.io);
}

/// Drains queued messages to the client until closed and empty.
pub fn write(self: *Outbox) void {
    const gpa = self.gpa;
    var batch: std.ArrayList(Entry) = .empty;
    defer batch.deinit(gpa);
    var refused = false;
    while (true) switch (self.next(&batch)) {
        .batch => |marked| {
            for (batch.items) |*entry| {
                const message = entry.settle(gpa);
                defer if (entry.agent) |agent| gpa.free(agent);
                if (refused) {
                    message.deinit(gpa);
                } else if (!self.client.send(.{ .agent = entry.agent, .message = message })) {
                    message.deinit(gpa);
                    refused = true;
                    self.report.deliver(.gone);
                }
            }
            batch.clearRetainingCapacity();
            if (marked and !refused) self.report.deliver(.marked);
        },
        .stale => self.report.deliver(.stale),
        .end => return,
    };
}

const Next = union(enum) {
    /// Whether a `mark` follows the batch.
    batch: bool,
    stale,
    end,
};

fn next(self: *Outbox, batch: *std.ArrayList(Entry)) Next {
    assert(batch.items.len == 0);
    const guard = self.state.lock(self.io);
    defer guard.unlock(self.io);
    const state = guard.value;
    while (true) {
        if (state.entries.items.len > 0 or state.marked) {
            std.mem.swap(std.ArrayList(Entry), batch, &state.entries);
            state.bytes = 0;
            state.queued = 0;
            defer state.marked = false;
            return .{ .batch = state.marked };
        }
        if (state.closed) return .end;
        if (state.sync == .lost and !state.gave_up) {
            state.sync = .asked;
            return .stale;
        }
        guard.waitUncancelable(self.io);
    }
}

/// Returns how many limited messages it dropped.
fn dropAll(self: *Outbox, state: *State) u32 {
    var kept: u32 = 0;
    var dropped: u32 = 0;
    state.bytes = 0;
    state.queued = 0;
    for (state.entries.items) |*entry| {
        if (entry.budget == .limited and canDrop(entry.message)) {
            entry.deinit(self.gpa);
            dropped += 1;
            continue;
        }
        state.entries.items[kept] = entry.*;
        state.bytes += entry.bytes;
        state.queued += entry.size;
        kept += 1;
    }
    state.entries.shrinkRetainingCapacity(kept);
    return dropped;
}

/// Notes that the client misses messages. Once the writer reported `stale`,
/// the state that the loop sends covers them.
fn markMissed(self: *Outbox, guard: Locked(State).Guard) void {
    if (guard.value.sync == .current) {
        guard.value.sync = .lost;
        guard.signal(self.io);
    }
}

fn join(
    self: *Outbox,
    state: *State,
    agent: ?[]const u8,
    message: Message,
    budget: Budget,
    size: u32,
    full: u32,
) bool {
    if (state.entries.items.len == 0) return false;
    const last = &state.entries.items[state.entries.items.len - 1];
    if (last.budget != budget) return false;
    if ((last.agent == null) != (agent == null)) return false;
    if (last.agent) |before| if (!std.mem.eql(u8, before, agent.?)) return false;
    if (!joins(last.message, message)) return false;
    var copy = message;
    const text = textOf(&copy).?.*;
    if (last.joined.capacity == 0) {
        const before = textOf(&last.message).?;
        var list: std.ArrayList(u8) = .empty;
        list.ensureTotalCapacity(self.gpa, before.len + text.len) catch return false;
        list.appendSliceAssumeCapacity(before.*);
        self.gpa.free(before.*);
        before.* = "";
        last.joined = list;
    }
    last.joined.appendSlice(self.gpa, text) catch return false;
    message.deinit(self.gpa);
    last.bytes += size;
    last.size +|= full;
    state.bytes +|= size;
    state.queued += full;
    return true;
}

fn joins(before: Message, after: Message) bool {
    if (before == .tool_output and after == .tool_output) {
        return std.mem.eql(u8, before.tool_output.call_id, after.tool_output.call_id);
    }
    return (before == .text_delta and after == .text_delta) or
        (before == .thinking_delta and after == .thinking_delta);
}

fn textOf(message: *Message) ?*[]const u8 {
    return switch (message.*) {
        .text_delta => |*text| text,
        .thinking_delta => |*text| text,
        .tool_output => |*output| &output.text,
        else => null,
    };
}

/// The current state can replace only some messages.
fn canDrop(tag: std.meta.Tag(Message)) bool {
    return switch (tag) {
        .response,
        .prompts_returned,
        .dialog_opened,
        .dialog_closed,
        .surface_removed,
        .agent_started,
        .agent_removed,
        .ui_options,
        .restart_pending,
        .restarting,
        .action_run,
        => false,
        .attachment_providers,
        .replay_started,
        .replay_ended,
        .messages_dropped,
        .user_message,
        .reply_started,
        .text_delta,
        .thinking_delta,
        .stream_discarded,
        .reply,
        .reply_finished,
        .tool_call,
        .tool_started,
        .tool_output,
        .tool_progress,
        .tool_result,
        .notice,
        .compaction,
        .post,
        .display,
        .surface_updated,
        .session_updated,
        .selection,
        .models,
        .usage,
        .actions,
        .agent_updated,
        .job_started,
        .job_ended,
        .job_removed,
        .vars,
        .agent_vars,
        .action_cancel,
        => true,
    };
}

/// Estimates the wire size of `value` from its text length, plus a few bytes
/// for each other field. This is much cheaper than encoding it.
pub fn sizeOf(value: anytype) u32 {
    const T = @TypeOf(value);
    return switch (@typeInfo(T)) {
        .pointer => |pointer| if (pointer.size != .slice)
            8
        else if (pointer.child == u8)
            std.math.lossyCast(u32, value.len) +| 2
        else items: {
            var size: u32 = 2;
            for (value) |item| size +|= sizeOf(item);
            break :items size;
        },
        .@"struct" => |info| fields: {
            var size: u32 = 2;
            inline for (info.field_names) |name| size +|= sizeOf(@field(value, name));
            break :fields size;
        },
        .optional => if (value) |inner| sizeOf(inner) else 4,
        .@"union" => switch (value) {
            inline else => |payload| sizeOf(payload),
        },
        .void => 0,
        else => 8,
    };
}

const testing = std.testing;
const EventLog = @import("../protocol/testing.zig").EventLog(Message);

const Reports = struct {
    io: Io,
    news: Locked(std.ArrayList(News)) = .init(.empty),

    fn deinit(self: *Reports) void {
        self.news.inner.deinit(testing.allocator);
        self.* = undefined;
    }

    fn report(self: *Reports) Report {
        return .{ .ctx = self, .run = deliver };
    }

    fn deliver(ctx: *anyopaque, news: News) void {
        const self: *Reports = @ptrCast(@alignCast(ctx));
        const guard = self.news.lock(self.io);
        defer guard.unlock(self.io);
        guard.value.append(testing.allocator, news) catch unreachable;
        guard.broadcast(self.io);
    }

    fn waitNews(self: *Reports, timeout: Io.Duration) !void {
        const deadline = Io.Clock.awake.now(self.io).addDuration(timeout);
        const guard = self.news.lock(self.io);
        defer guard.unlock(self.io);
        while (guard.value.items.len == 0) {
            const remaining = Io.Clock.awake.now(self.io).durationTo(deadline);
            if (remaining.nanoseconds <= 0) return error.Timeout;
            try guard.waitTimeout(self.io, .{ .duration = .{ .raw = remaining, .clock = .awake } });
        }
    }

    fn clearNews(self: *Reports) void {
        const guard = self.news.lock(self.io);
        defer guard.unlock(self.io);
        guard.value.clearRetainingCapacity();
    }

    fn items(self: *const Reports) []const News {
        return self.news.inner.items;
    }
};

fn dupe(text: []const u8) []const u8 {
    return testing.allocator.dupe(u8, text) catch unreachable;
}

fn toolOutput(id: []const u8, text: []const u8) Message {
    return .{ .tool_output = .{ .call_id = dupe(id), .text = dupe(text) } };
}

test "deltas that wait join the delta of their kind before them" {
    var log: EventLog = .{ .io = testing.io };
    defer log.deinit();
    var reports: Reports = .{ .io = testing.io };
    defer reports.deinit();
    const outbox: *Outbox = try .create(testing.allocator, testing.io, log.deliveries(), 1 << 16, reports.report());
    outbox.put(null, .{ .text_delta = dupe("a") }, .limited);
    outbox.put(null, .{ .text_delta = dupe("b") }, .limited);
    outbox.put(null, .{ .thinking_delta = dupe("c") }, .limited);
    outbox.put(null, .{ .text_delta = dupe("d") }, .limited);
    outbox.put(null, toolOutput("1", "x"), .limited);
    outbox.put(null, toolOutput("1", "y"), .limited);
    outbox.put(null, toolOutput("2", "z"), .limited);
    outbox.close();
    outbox.write();
    outbox.destroy();

    log.collect();
    const events = log.events.items;
    try testing.expectEqual(5, events.len);
    try testing.expectEqualStrings("ab", events[0].text_delta);
    try testing.expectEqualStrings("c", events[1].thinking_delta);
    try testing.expectEqualStrings("d", events[2].text_delta);
    try testing.expectEqualStrings("xy", events[3].tool_output.text);
    try testing.expectEqualStrings("z", events[4].tool_output.text);
    try testing.expectEqual(0, reports.items().len);
}

test "deltas of different agents stay apart and each keeps its agent" {
    var log: EventLog = .{ .io = testing.io };
    defer log.deinit();
    var reports: Reports = .{ .io = testing.io };
    defer reports.deinit();
    const outbox: *Outbox = try .create(testing.allocator, testing.io, log.deliveries(), 1 << 16, reports.report());
    outbox.put("s", .{ .text_delta = dupe("a") }, .limited);
    outbox.put("s/1", .{ .text_delta = dupe("b") }, .limited);
    outbox.put("s/1", .{ .text_delta = dupe("c") }, .limited);
    outbox.put(null, .{ .text_delta = dupe("d") }, .limited);
    outbox.close();
    outbox.write();
    outbox.destroy();

    log.collect();
    try testing.expectEqual(3, log.events.items.len);
    try testing.expectEqualStrings("a", log.events.items[0].text_delta);
    try testing.expectEqualStrings("s", log.agents.items[0].?);
    try testing.expectEqualStrings("bc", log.events.items[1].text_delta);
    try testing.expectEqualStrings("s/1", log.agents.items[1].?);
    try testing.expectEqualStrings("d", log.events.items[2].text_delta);
    try testing.expectEqual(null, log.agents.items[2]);
}

test "an outbox over its limit keeps undroppable messages and reports stale once the client reads" {
    var log: EventLog = .{ .io = testing.io };
    defer log.deinit();
    var reports: Reports = .{ .io = testing.io };
    defer reports.deinit();
    const outbox: *Outbox = try .create(testing.allocator, testing.io, log.deliveries(), 64, reports.report());
    defer outbox.destroy();
    outbox.put(null, .{ .response = .{ .id = 1, .outcome = .{ .result = .prompt_send } } }, .limited);
    outbox.put(null, .{ .notice = try protocol.Notice.initPlain(testing.allocator, .info, "dropped") }, .limited);
    outbox.put(null, .{ .prompts_returned = .{ .text = dupe("hi") } }, .limited);
    outbox.put(null, .{ .text_delta = dupe("a") }, .limited);
    outbox.put(null, .{ .text_delta = dupe(&@as([64]u8, @splat('b'))) }, .limited);
    outbox.put(null, .{ .dialog_closed = 3 }, .limited);
    outbox.put(null, .{ .job_removed = dupe("dropped-job") }, .limited);
    outbox.put(null, .{ .surface_removed = dupe("gone") }, .limited);
    outbox.put(null, .{ .agent_removed = dupe("s/1") }, .limited);
    outbox.put(null, .{ .restart_pending = .{ .waiting = dupe("busy") } }, .limited);
    outbox.put(null, .{ .text_delta = dupe("after") }, .limited);
    var writer = try testing.io.concurrent(write, .{outbox});
    var joined = false;
    defer if (!joined) {
        outbox.close();
        writer.await(testing.io);
    };
    try reports.waitNews(.fromSeconds(10));

    outbox.put(null, .messages_dropped, .exempt);
    outbox.put(null, .{ .text_delta = dupe(&@as([128]u8, @splat('c'))) }, .exempt);
    outbox.close();
    writer.await(testing.io);
    joined = true;

    log.collect();
    const events = log.events.items;
    try testing.expectEqual(8, events.len);
    try testing.expect(events[0] == .response);
    try testing.expectEqualStrings("hi", events[1].prompts_returned.text);
    try testing.expectEqual(3, events[2].dialog_closed);
    try testing.expectEqualStrings("gone", events[3].surface_removed);
    try testing.expectEqualStrings("s/1", events[4].agent_removed);
    try testing.expectEqualStrings("busy", events[5].restart_pending.waiting);
    try testing.expect(events[6] == .messages_dropped);
    try testing.expectEqual(128, events[7].text_delta.len);
    try testing.expectEqualSlices(News, &.{.stale}, reports.items());
}

test "an outbox over its limit keeps the client's state and reports stale only when it drops messages" {
    var log: EventLog = .{ .io = testing.io };
    defer log.deinit();
    var reports: Reports = .{ .io = testing.io };
    defer reports.deinit();
    const outbox: *Outbox = try .create(testing.allocator, testing.io, log.deliveries(), 16, reports.report());
    outbox.put(null, .messages_dropped, .exempt);
    outbox.put(null, .{ .user_message = .{ .text = dupe("state"), .time = 0 } }, .exempt);
    const failure: protocol.Response.Error = .{ .code = .detached, .message = dupe(&@as([32]u8, @splat('e'))) };
    outbox.put(null, .{ .response = .{ .id = 1, .outcome = .{ .err = failure } } }, .limited);
    outbox.close();
    outbox.write();
    outbox.destroy();

    log.collect();
    const events = log.events.items;
    try testing.expectEqual(3, events.len);
    try testing.expect(events[0] == .messages_dropped);
    try testing.expectEqualStrings("state", events[1].user_message.text.?);
    try testing.expect(events[2] == .response);
    try testing.expectEqual(0, reports.items().len);
}

fn refuse(_: *anyopaque, _: protocol.Delivery) bool {
    return false;
}

test "a client that refuses a message is reported gone once" {
    var reports: Reports = .{ .io = testing.io };
    defer reports.deinit();
    const nowhere: ClientSink = .{ .ctx = undefined, .sendFn = refuse };
    const outbox: *Outbox = try .create(testing.allocator, testing.io, nowhere, 1 << 16, reports.report());
    outbox.put(null, .{ .response = .{ .id = 1, .outcome = .{ .result = .prompt_send } } }, .limited);
    outbox.put(null, .{ .replay_ended = .{} }, .limited);
    outbox.put(null, .{ .notice = try protocol.Notice.initPlain(testing.allocator, .info, "lost") }, .limited);
    outbox.close();
    outbox.write();
    outbox.destroy();
    try testing.expectEqualSlices(News, &.{.gone}, reports.items());
}

/// Creates an outbox whose allocations fail from now on.
fn createFailing(failing: *testing.FailingAllocator, log: *EventLog, reports: *Reports) !*Outbox {
    failing.* = .init(testing.allocator, .{});
    const outbox: *Outbox = try .create(failing.allocator(), reports.io, log.deliveries(), 1 << 16, reports.report());
    failing.fail_index = failing.alloc_index;
    return outbox;
}

test "a message that the client can miss and that cannot be queued makes the client stale" {
    var log: EventLog = .{ .io = testing.io };
    defer log.deinit();
    var reports: Reports = .{ .io = testing.io };
    defer reports.deinit();
    var failing: testing.FailingAllocator = undefined;
    const outbox = try createFailing(&failing, &log, &reports);
    defer outbox.destroy();
    var writer = try testing.io.concurrent(write, .{outbox});
    defer {
        outbox.close();
        writer.await(testing.io);
    }
    outbox.put(null, .{ .text_delta = dupe("a") }, .limited);
    try reports.waitNews(.fromSeconds(10));

    try testing.expect(failing.has_induced_failure);
    try testing.expectEqualSlices(News, &.{.stale}, reports.items());
}

test "a message that the client needs and that cannot be queued abandons the client" {
    var log: EventLog = .{ .io = testing.io };
    defer log.deinit();
    var reports: Reports = .{ .io = testing.io };
    defer reports.deinit();
    var failing: testing.FailingAllocator = undefined;
    const outbox = try createFailing(&failing, &log, &reports);
    outbox.put(null, .{ .response = .{ .id = 1, .outcome = .{ .result = .prompt_send } } }, .limited);
    outbox.put(null, .{ .replay_ended = .{} }, .limited);
    outbox.close();
    outbox.write();
    outbox.destroy();

    try testing.expect(failing.has_induced_failure);
    log.collect();
    try testing.expectEqual(0, log.events.items.len);
    try testing.expectEqualSlices(News, &.{.gave_up}, reports.items());
}

test "a lost message makes the client stale when it can miss it and abandons it otherwise" {
    var log: EventLog = .{ .io = testing.io };
    defer log.deinit();
    var reports: Reports = .{ .io = testing.io };
    defer reports.deinit();
    const outbox: *Outbox = try .create(testing.allocator, testing.io, log.deliveries(), 1 << 16, reports.report());
    defer outbox.destroy();
    var writer = try testing.io.concurrent(write, .{outbox});
    var joined = false;
    defer if (!joined) {
        outbox.close();
        writer.await(testing.io);
    };
    outbox.lose(.reply);
    try reports.waitNews(.fromSeconds(10));
    outbox.lose(.text_delta);
    outbox.lose(.response);
    outbox.lose(.text_delta);
    outbox.put(null, .{ .replay_ended = .{} }, .limited);
    outbox.close();
    writer.await(testing.io);
    joined = true;

    try testing.expectEqualSlices(News, &.{ .stale, .gave_up }, reports.items());
    log.collect();
    try testing.expectEqual(0, log.events.items.len);
}

test "a mark is reported once the messages before it went to the client" {
    var log: EventLog = .{ .io = testing.io };
    defer log.deinit();
    var reports: Reports = .{ .io = testing.io };
    defer reports.deinit();
    const outbox: *Outbox = try .create(testing.allocator, testing.io, log.deliveries(), 1 << 16, reports.report());
    defer outbox.destroy();
    outbox.put(null, .{ .response = .{ .id = 1, .outcome = .{ .result = .{ .restart = .restarting } } } }, .limited);
    outbox.mark();
    var writer = try testing.io.concurrent(write, .{outbox});
    defer {
        outbox.close();
        writer.await(testing.io);
    }
    try reports.waitNews(.fromSeconds(10));
    log.collect();
    try testing.expectEqual(1, log.events.items.len);
    try testing.expectEqualSlices(News, &.{.marked}, reports.items());
}

test "an outbox gives up on a client once what it cannot drop passes a hard limit" {
    var log: EventLog = .{ .io = testing.io };
    defer log.deinit();
    var reports: Reports = .{ .io = testing.io };
    defer reports.deinit();
    const outbox: *Outbox = try .create(testing.allocator, testing.io, log.deliveries(), 64, reports.report());
    defer outbox.destroy();
    var sent: u32 = 0;
    while (!outbox.state.inner.gave_up and sent < 2_000) : (sent += 1) {
        outbox.put(null, .{ .response = .{ .id = sent, .outcome = .{ .result = .prompt_send } } }, .limited);
        outbox.put(null, .{ .user_message = .{ .text = dupe("a prompt from the replay"), .time = 0 } }, .exempt);
    }
    try testing.expect(outbox.state.inner.gave_up);
    try testing.expectEqual(0, outbox.state.inner.entries.items.len);
    outbox.put(null, .{ .user_message = .{ .text = dupe("after"), .time = 0 } }, .exempt);
    try testing.expectEqual(0, outbox.state.inner.entries.items.len);
    outbox.mark();
    var writer = try testing.io.concurrent(write, .{outbox});
    outbox.close();
    writer.await(testing.io);
    try testing.expectEqualSlices(News, &.{.gave_up}, reports.items());
}

test "an oversized droppable message wakes a waiting writer and reports stale" {
    var log: EventLog = .{ .io = testing.io };
    defer log.deinit();
    var reports: Reports = .{ .io = testing.io };
    defer reports.deinit();
    const outbox: *Outbox = try .create(testing.allocator, testing.io, log.deliveries(), 64, reports.report());
    defer outbox.destroy();
    var writer = try testing.io.concurrent(write, .{outbox});
    var joined = false;
    defer if (!joined) {
        outbox.close();
        writer.await(testing.io);
    };

    // Wait for the writer to run and park on `changed`.
    outbox.mark();
    try reports.waitNews(.fromSeconds(5));
    reports.clearNews();
    try testing.io.sleep(.fromMilliseconds(10), .awake);

    outbox.put(null, .{ .text_delta = dupe(&@as([128]u8, @splat('x'))) }, .limited);
    outbox.put(null, .{ .text_delta = dupe("after") }, .limited);
    try reports.waitNews(.fromSeconds(2));
    outbox.close();
    writer.await(testing.io);
    joined = true;
    try testing.expectEqualSlices(News, &.{.stale}, reports.items());
}

test "fuzz outbox order and limits between reads" {
    const seed = @import("../testing.zig").fuzzSlice;
    const full = @as([hard_factor]u8, @splat('!'));
    try testing.fuzz(testing.io, fuzzOutbox, .{ .corpus = &.{
        seed("ab|xx!yy|"),
        seed("123456789|!!!|z"),
        seed(full ++ "!"),
        seed(full ++ "z"),
    } });
}

fn fuzzOutbox(io: Io, smith: *testing.Smith) !void {
    var log: EventLog = .{ .io = io };
    defer log.deinit();
    var reports: Reports = .{ .io = io };
    defer reports.deinit();
    const box = try create(testing.allocator, io, log.deliveries(), 8, reports.report());
    defer box.destroy();
    var input: [64]u8 = undefined;
    var batches = std.mem.splitScalar(u8, input[0..smith.slice(&input)], '|');
    while (batches.next()) |pending| {
        var dialogs: usize = 0;
        for (pending, 1..) |byte, id| {
            const message: Message = if (byte == '!')
                .{ .dialog_closed = @intCast(id) }
            else
                .{ .text_delta = dupe(&.{byte}) };
            box.put(null, message, .limited);
            try testing.expect(box.state.inner.queued <= box.limit_bytes * hard_factor);
            if (dialogs == hard_factor) {
                try testing.expectEqualSlices(News, &.{.gave_up}, reports.items());
                try testing.expectEqual(0, box.state.inner.entries.items.len);
                return;
            }
            try testing.expect(!box.state.inner.gave_up);
            if (byte == '!') dialogs += 1;
        }
        try checkBatch(box, pending, dialogs);
    }
    box.close();
}

fn checkBatch(box: *Outbox, pending: []const u8, dialogs: usize) !void {
    const stale = pending.len > dialogs and (dialogs > 0 or pending.len > 2);
    var batch: std.ArrayList(Entry) = .empty;
    defer batch.deinit(testing.allocator);
    defer for (batch.items) |*entry| entry.deinit(testing.allocator);
    box.mark();
    try testing.expectEqual(Next{ .batch = true }, box.next(&batch));
    if (stale or dialogs > 0) {
        try testing.expectEqual(dialogs, batch.items.len);
        var index: usize = 0;
        for (pending, 1..) |byte, id| {
            if (byte != '!') continue;
            try testing.expectEqual(id, batch.items[index].message.dialog_closed);
            index += 1;
        }
    } else if (pending.len > 0) {
        try testing.expectEqual(1, batch.items.len);
        const delta = batch.items[0].settle(testing.allocator);
        try testing.expectEqualStrings(pending, delta.text_delta);
    } else {
        try testing.expectEqual(0, batch.items.len);
    }
    try testing.expectEqual(if (stale) Sync.lost else Sync.current, box.state.inner.sync);
    if (!stale) return;
    var reset: std.ArrayList(Entry) = .empty;
    defer reset.deinit(testing.allocator);
    defer for (reset.items) |*entry| entry.deinit(testing.allocator);
    try testing.expectEqual(.stale, box.next(&reset));
    box.put(null, .messages_dropped, .exempt);
    try testing.expectEqual(Next{ .batch = false }, box.next(&reset));
    try testing.expectEqual(1, reset.items.len);
    try testing.expect(reset.items[0].message == .messages_dropped);
}
