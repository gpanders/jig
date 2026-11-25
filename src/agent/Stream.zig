//! One request's reply. Collects the streamed answer and forwards every
//! delta toward the UI. After the reply is kept, holds its calls until the
//! next request.

const std = @import("std");

const provider = @import("../provider.zig");
const trace = @import("../trace.zig");
const tools = @import("../tools.zig");
const sessions = @import("../sessions.zig");

const ToolCall = provider.ToolCall;
const Session = @import("Session.zig");

const Stream = @This();

session: *Session,
text: std.ArrayList(u8) = .empty,
thinking: std.ArrayList(u8) = .empty,
calls: std.ArrayList(ToolCall) = .empty,
/// UI display metadata recorded for each call in `calls`. Allocated in `arena`.
shown: std.ArrayList(?sessions.Assistant.Shown) = .empty,
arena: std.heap.ArenaAllocator,
usage: ?provider.Usage = null,
/// The full name of the model that is asked.
model: []const u8,
state: ?provider.State = null,
/// Part of the reply was dropped.
out_of_memory: bool = false,
diagnostics: provider.Diagnostics = .{},
/// The kept reply's calls. The history owns them.
kept_calls: []const ToolCall = &.{},
/// The ids of the kept calls hidden from the UI. In `arena`.
hidden: []const []const u8 = &.{},

pub fn deinit(self: *Stream) void {
    const gpa = self.session.agent.gpa;
    self.text.deinit(gpa);
    self.thinking.deinit(gpa);
    for (self.calls.items) |call| call.deinit(gpa);
    self.calls.deinit(gpa);
    if (self.state) |state| state.deinit(gpa);
    self.arena.deinit();
    self.* = undefined;
}

pub fn sink(self: *Stream) provider.StreamSink {
    return .{
        .ctx = self,
        .text_delta = onText,
        .thinking_delta = onThinking,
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
    const gpa = self.session.agent.gpa;
    const kept = (provider.State{ .shape = state.shape, .model = self.model, .json = state.json }).dupe(gpa) catch
        return self.failOutOfMemory();
    if (self.state) |old| old.deinit(gpa);
    self.state = kept;
}

fn onText(ctx: *anyopaque, delta: []const u8) void {
    const self: *Stream = @ptrCast(@alignCast(ctx));
    const gpa = self.session.agent.gpa;
    if (self.text.items.len == 0 and self.thinking.items.len == 0) {
        trace.mark("agent.first_token");
    }
    self.text.appendSlice(gpa, delta) catch return self.failOutOfMemory();
    if (self.session.parent != null) return;
    const copy = gpa.dupe(u8, delta) catch return;
    self.session.send(.{ .text_delta = copy });
}

fn onThinking(ctx: *anyopaque, delta: []const u8) void {
    const self: *Stream = @ptrCast(@alignCast(ctx));
    const gpa = self.session.agent.gpa;
    if (self.text.items.len == 0 and self.thinking.items.len == 0) {
        trace.mark("agent.first_token");
    }
    self.thinking.appendSlice(gpa, delta) catch return self.failOutOfMemory();
    if (self.session.parent != null) return;
    const copy = gpa.dupe(u8, delta) catch return;
    self.session.send(.{ .thinking_delta = copy });
}

fn onCall(ctx: *anyopaque, call: ToolCall) void {
    const self: *Stream = @ptrCast(@alignCast(ctx));
    const gpa = self.session.agent.gpa;
    const owned = call.dupe(gpa) catch return self.failOutOfMemory();
    self.calls.append(gpa, owned) catch {
        owned.deinit(gpa);
        return self.failOutOfMemory();
    };
    const shown = renderCall(self.arena.allocator(), self.session, call.name, call.args_json) catch null;
    self.shown.append(self.arena.allocator(), shown) catch return self.failOutOfMemory();
    if (self.session.quiet) return;
    if (shown) |rendered| switch (rendered) {
        .view => |view| self.show(call, view) catch self.failOutOfMemory(),
        .nothing => {},
    };
}

fn failOutOfMemory(self: *Stream) void {
    self.out_of_memory = true;
}

fn show(self: *Stream, call: ToolCall, shown: sessions.Assistant.View) !void {
    const gpa = self.session.agent.gpa;
    const id = try self.session.uiId(call.id);
    errdefer gpa.free(id);
    const parent: ?[]const u8 = if (self.session.parent) |call_id| try gpa.dupe(u8, call_id) else null;
    errdefer if (parent) |owned| gpa.free(owned);
    const name = try gpa.dupe(u8, shown.name orelse call.name);
    errdefer gpa.free(name);
    const summary = try shown.summary.dupe(gpa);
    errdefer summary.deinit(gpa);
    const expanded = try shown.expanded.dupe(gpa);
    self.session.send(.{ .tool_call = .{
        .id = id,
        .parent = parent,
        .name = name,
        .summary = summary,
        .expanded = expanded,
    } });
}

/// How a UI shows a call of the tool `name`.
fn renderCall(
    arena: std.mem.Allocator,
    session: *const Session,
    name: []const u8,
    args_json: []const u8,
) !sessions.Assistant.Shown {
    const span = trace.begin("agent.render_call");
    defer span.end();
    const agent = session.agent;
    const ctx: tools.RenderContext = .{
        .cwd = agent.cwd,
        .tools = .{ .registry = agent.registry, .ctx = session, .allows = Session.allows },
    };
    const rendered = try agent.registry.renderCall(arena, ctx, name, args_json) orelse return .nothing;
    const renamed = if (rendered.name) |shown| !std.mem.eql(u8, shown, name) else false;
    return .{ .view = .{
        .name = if (renamed) rendered.name else null,
        .summary = try .init(arena, rendered.summary),
        .expanded = try .init(arena, rendered.expanded),
    } };
}

test "onState replaces an earlier state without leaking it" {
    const testing = std.testing;
    const Agent = @import("agent.zig").Agent;
    var fake_agent: Agent = undefined;
    fake_agent.gpa = testing.allocator;
    var session: Session = .{
        .agent = &fake_agent,
        .base_prompt = "",
        .seen = .init(testing.allocator, ""),
    };
    defer session.seen.deinit();
    var stream: Stream = .{
        .session = &session,
        .arena = .init(testing.allocator),
        .model = "fake/model",
    };
    defer stream.deinit();

    const s = stream.sink();
    s.state(s.ctx, .{ .shape = .anthropic_messages, .model = "", .json = "{\"id\":1}" });
    s.state(s.ctx, .{ .shape = .anthropic_messages, .model = "", .json = "{\"id\":2}" });
    try testing.expect(!stream.out_of_memory);
    try testing.expectEqualStrings("{\"id\":2}", stream.state.?.json);
    try testing.expectEqualStrings("fake/model", stream.state.?.model);
}
