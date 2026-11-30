//! Runs a short Lua script in a fresh sandboxed VM per call.

const std = @import("std");
const lua = @import("../lua.zig");
const tools = @import("../tools.zig");
const schema = @import("schema.zig");
const content = @import("../ui/content.zig");

const Allocator = std.mem.Allocator;

pub const default_memory_limit: usize = 64 * 1024 * 1024;
pub const default_hook_instructions: c_int = 1_000;
pub const default_timeout_ms: i64 = 120 * std.time.ms_per_s;
const max_table_depth: usize = 4;
const max_nesting: u8 = 4;
const max_concurrent_calls: usize = 16;

pub const definition = .{
    .name = "lua",
    .description = "Run a Lua script in a fresh sandboxed VM. Print what you want returned.",
    .prompt = &.{
        "Use lua to run a short script when combining or filtering several steps in one turn.",
        "Print the output you want returned.",
    },
    .visibility = .direct,
    .Args = Args,
    .execute = execute,
};

pub const Args = struct {
    script: schema.String(.{ .description = "Lua script to run.", .min_length = 1 }),
};

pub const Output = struct {
    text: []const u8,
    is_error: bool = false,
    nested: []const tools.NestedCall = &.{},
};

pub const Data = struct {};

pub fn resultData(_: Allocator, _: Output) Allocator.Error!Data {
    return .{};
}

pub fn renderCall(arena: Allocator, _: tools.RenderContext, args: Args) Allocator.Error!tools.RenderedCall {
    const first = firstLine(args.script.value);
    return .{
        .summary = try content.text(arena, first),
        .expanded = try content.text(arena, args.script.value),
    };
}

pub fn renderResult(arena: Allocator, text: []const u8, _: Data) Allocator.Error!tools.RenderedResult {
    return .{
        .expanded = try content.text(arena, text),
    };
}

fn firstLine(script: []const u8) []const u8 {
    var lines = std.mem.splitScalar(u8, script, '\n');
    while (lines.next()) |line| {
        const trimmed = std.mem.trim(u8, line, " \t\r");
        if (trimmed.len > 0) return trimmed;
    }
    return "";
}

var tool_call_tag: u8 = 0;
var batch_call_tag: u8 = 0;

const PendingCall = struct {
    name: []const u8,
    args_json: []const u8,
};

const ConcurrentSlot = struct {
    call_id: []const u8,
    name: []const u8,
    args_json: []const u8,
    arena: std.heap.ArenaAllocator,
    result: tools.Result = .{ .text = "" },
    nested: ?tools.NestedCall = null,
    oom: bool = false,
};

const Runner = struct {
    ctx: tools.Context,
    arena: Allocator,
    output: std.ArrayList(u8) = .empty,
    nested: std.ArrayList(tools.NestedCall) = .empty,
    tool_names: []const []const u8 = &.{},
    call_seq: u32 = 0,

    fn install(self: *Runner, vm: *lua.Vm) lua.Error!void {
        try vm.protect(Runner, installProtected, self);
    }

    fn installProtected(vm: *lua.Vm, self: *Runner) void {
        const state = vm.state;
        lua.c.lua_pushlightuserdata(state, self);
        lua.c.lua_pushcclosure(state, luaPrint, 1);
        lua.c.lua_setglobal(state, "print");

        lua.c.lua_createtable(state, 0, 1);
        lua.c.lua_pushlightuserdata(state, self);
        lua.c.lua_pushcclosure(state, luaIoWrite, 1);
        lua.c.lua_setfield(state, -2, "write");
        lua.c.lua_setglobal(state, "io");

        lua.c.lua_createtable(state, 0, @intCast(self.tool_names.len));
        for (self.tool_names) |name| {
            lua.pushString(state, name);
            lua.c.lua_pushlightuserdata(state, self);
            lua.pushString(state, name);
            lua.c.lua_pushcclosure(state, luaToolCall, 2);
            lua.c.lua_rawset(state, -3);
        }
        lua.c.lua_setglobal(state, "tools");

        const parallel_src =
            \\local tool_tag, batch_tag, run_batch = ...
            \\local select, type, error, tostring = select, type, error, tostring
            \\local unpack = table.unpack
            \\local create, resume, status = coroutine.create, coroutine.resume, coroutine.status
            \\function parallel(...)
            \\  local n = select("#", ...)
            \\  local results, errors = {}, {}
            \\  if n == 0 then return results, errors end
            \\  local coros = {}
            \\  local pending = {}
            \\  for i = 1, n do
            \\    local fn = select(i, ...)
            \\    if type(fn) ~= "function" then
            \\      error("parallel expects function arguments", 2)
            \\    end
            \\    coros[i] = create(fn)
            \\    pending[i] = { args = {}, n = 0 }
            \\  end
            \\  while true do
            \\    local batch = {}
            \\    local batch_idx = {}
            \\    for i = 1, n do
            \\      local item = pending[i]
            \\      if item then
            \\        pending[i] = nil
            \\        local ok, a, b, c = resume(coros[i], unpack(item.args, 1, item.n))
            \\        if not ok then
            \\          errors[i] = tostring(a)
            \\        elseif status(coros[i]) == "dead" then
            \\          results[i] = a
            \\        elseif a == tool_tag then
            \\          local k = #batch + 1
            \\          batch[k] = { b, c }
            \\          batch_idx[k] = i
            \\        elseif a == batch_tag then
            \\          errors[i] = "parallel() cannot be nested"
            \\        else
            \\          errors[i] = "cannot yield inside parallel"
            \\        end
            \\      end
            \\    end
            \\    if #batch == 0 then break end
            \\    local replies = run_batch(batch)
            \\    for k = 1, #batch do
            \\      local reply = replies[k]
            \\      pending[batch_idx[k]] = { args = { reply[1], reply[2], reply[3] }, n = 3 }
            \\    end
            \\  end
            \\  return results, errors
            \\end
        ;
        if (lua.c.luaL_loadbufferx(state, parallel_src, parallel_src.len, "=jig", "t") != lua.c.LUA_OK) {
            _ = lua.c.lua_error(state);
        }
        lua.c.lua_pushlightuserdata(state, &tool_call_tag);
        lua.c.lua_pushlightuserdata(state, &batch_call_tag);
        lua.c.lua_pushcclosure(state, luaBatchCall, 0);
        lua.c.lua_callk(state, 3, 0, 0, null);
    }

    fn luaBatchCall(raw: ?lua.State) callconv(.c) c_int {
        const state = raw.?;
        if (lua.c.lua_isyieldable(state) == 0) {
            return lua.raise(state, "tool calls cannot run inside a C callback such as table.sort", .{});
        }
        lua.c.luaL_checktype(state, 1, lua.c.LUA_TTABLE);
        lua.c.lua_settop(state, 1);
        lua.c.lua_pushlightuserdata(state, &batch_call_tag);
        lua.c.lua_insert(state, 1);
        return lua.c.lua_yieldk(state, 2, 0, afterBatchYield);
    }

    fn afterBatchYield(raw: ?lua.State, _: c_int, _: lua.c.lua_KContext) callconv(.c) c_int {
        return lua.c.lua_gettop(raw.?);
    }

    fn fromUpvalue(state: lua.State) *Runner {
        return @ptrCast(@alignCast(lua.c.lua_touserdata(state, lua.c.lua_upvalueindex(1)).?));
    }

    fn luaToolCall(raw: ?lua.State) callconv(.c) c_int {
        const state = raw.?;
        if (lua.c.lua_isyieldable(state) == 0) {
            return lua.raise(state, "tool calls cannot run inside a C callback such as table.sort", .{});
        }
        const self = fromUpvalue(state);
        const name = lua.string(state, lua.c.lua_upvalueindex(2)) orelse "";
        const args_json = encodeArgs(state, self.arena);
        lua.c.lua_settop(state, 0);
        lua.c.lua_pushlightuserdata(state, &tool_call_tag);
        lua.pushString(state, name);
        lua.pushString(state, args_json);
        return lua.c.lua_yieldk(state, 3, 0, afterToolYield);
    }

    fn afterToolYield(raw: ?lua.State, _: c_int, _: lua.c.lua_KContext) callconv(.c) c_int {
        return lua.c.lua_gettop(raw.?);
    }

    fn encodeArgs(state: lua.State, arena: Allocator) []const u8 {
        if (lua.c.lua_gettop(state) < 1 or lua.c.lua_type(state, 1) == lua.c.LUA_TNIL) return "{}";
        var buffer: std.Io.Writer.Allocating = .init(arena);
        var encoder: lua.Encoder = .init(&buffer.writer);
        encoder.write(state, 1) catch |err| switch (err) {
            error.WriteFailed => lua.raise(state, "out of memory", .{}),
            error.Unsupported => lua.raise(state, "{s}", .{encoder.problem}),
        };
        return buffer.written();
    }

    fn nextChildId(self: *Runner) Allocator.Error![]const u8 {
        self.call_seq += 1;
        return if (self.ctx.call_id.len > 0)
            self.arena.print("{s}/{d}", .{ self.ctx.call_id, self.call_seq })
        else
            self.arena.print("{d}", .{self.call_seq});
    }

    fn runToolCall(self: *Runner, name: []const u8, args_json: []const u8) Allocator.Error!tools.Result {
        const child_id = try self.nextChildId();
        const outcome = try executeNestedCall(self.ctx, self.arena, child_id, name, args_json);
        if (outcome.nested) |nested| try self.nested.append(self.arena, nested);
        return outcome.result;
    }

    fn runBatch(self: *Runner, pending: []const PendingCall) Allocator.Error![]const tools.Result {
        const out = try self.arena.alloc(tools.Result, pending.len);
        var offset: usize = 0;
        while (offset < pending.len) {
            if (self.ctx.abort.isSet()) {
                for (out[offset..]) |*slot| slot.* = tools.plainResult(self.arena, "interrupted", true);
                break;
            }
            const count = if (self.ctx.tools) |available| batchTogether(available, pending[offset..]) else 1;
            if (count == 1 or self.ctx.gpa == null) {
                out[offset] = try self.runToolCall(pending[offset].name, pending[offset].args_json);
                offset += 1;
                continue;
            }
            const gpa = self.ctx.gpa.?;
            const slots = try self.arena.alloc(ConcurrentSlot, count);
            for (slots, pending[offset .. offset + count]) |*slot, call| {
                slot.* = .{
                    .call_id = try self.nextChildId(),
                    .name = call.name,
                    .args_json = call.args_json,
                    .arena = .init(gpa),
                };
            }
            defer for (slots) |*slot| slot.arena.deinit();

            var group: std.Io.Group = .init;
            defer group.cancel(self.ctx.io);
            for (slots) |*slot| {
                const task_args = .{ self.ctx, slot };
                group.concurrent(self.ctx.io, executeSlot, task_args) catch @call(.auto, executeSlot, task_args);
            }
            group.await(self.ctx.io) catch |err| switch (err) {
                error.Canceled => self.ctx.io.recancel(),
            };

            for (slots, 0..) |*slot, index| {
                if (slot.oom) return error.OutOfMemory;
                out[offset + index] = try cloneResult(self.arena, slot.result);
                if (slot.nested) |nested| {
                    try self.nested.append(self.arena, try cloneNestedCall(self.arena, nested));
                }
            }
            offset += count;
        }
        return out;
    }

    fn luaPrint(raw: ?lua.State) callconv(.c) c_int {
        const state = raw.?;
        const self = fromUpvalue(state);
        const count = lua.c.lua_gettop(state);
        var index: c_int = 1;
        while (index <= count) : (index += 1) {
            if (index > 1) self.append(state, "\t");
            var len: usize = 0;
            const ptr = lua.c.luaL_tolstring(state, index, &len);
            self.append(state, ptr[0..len]);
            lua.c.lua_settop(state, -2);
        }
        self.append(state, "\n");
        return 0;
    }

    fn luaIoWrite(raw: ?lua.State) callconv(.c) c_int {
        const state = raw.?;
        const self = fromUpvalue(state);
        const count = lua.c.lua_gettop(state);
        var index: c_int = 1;
        while (index <= count) : (index += 1) {
            var len: usize = 0;
            const ptr = lua.c.luaL_checklstring(state, index, &len);
            self.append(state, ptr[0..len]);
        }
        lua.c.lua_pushboolean(state, 1);
        return 1;
    }

    fn append(self: *Runner, state: lua.State, bytes: []const u8) void {
        self.output.appendSlice(self.arena, bytes) catch {
            _ = lua.c.lua_pushstring(state, "out of memory");
            _ = lua.c.lua_error(state);
        };
    }
};

const NestedOutcome = struct {
    result: tools.Result,
    nested: ?tools.NestedCall = null,
};

fn executeNestedCall(
    ctx: tools.Context,
    arena: Allocator,
    child_id: []const u8,
    name: []const u8,
    args_json: []const u8,
) Allocator.Error!NestedOutcome {
    const available = ctx.tools orelse return .{
        .result = tools.plainResult(arena, "tool calls are not available here", true),
    };
    if (available.depth >= max_nesting) {
        return .{ .result = tools.plainResult(arena, "not run: tool call nesting limit reached", true) };
    }
    const registered = available.registry.find(name);
    if (registered) |tool| {
        if (!tool.visibility.inCodeMode()) {
            return .{ .result = tools.plainResult(arena, "not run: tool is not available in lua", true) };
        }
    }
    const found = available.find(name);
    const render_ctx: tools.RenderContext = .{
        .cwd = ctx.metadata.cwd orelse "",
        .session = ctx.metadata.session,
        .tools = available,
    };
    const rendered = try available.registry.renderCall(arena, render_ctx, name, args_json);
    const hidden = ctx.hidden or rendered == null;
    if (!hidden) {
        if (ctx.nested) |nested| {
            nested.on_call(nested.ctx, child_id, ctx.call_id, name, rendered.?);
            const started_ms = std.Io.Clock.real.now(ctx.io).toMilliseconds();
            nested.on_start(nested.ctx, child_id, started_ms, &.{});
        }
    }

    var child_ctx = ctx;
    child_ctx.call_id = child_id;
    child_ctx.hidden = hidden;
    child_ctx.actions = null;
    child_ctx.tools = .{
        .registry = available.registry,
        .ctx = available.ctx,
        .allows = available.allows,
        .depth = available.depth +| 1,
    };

    const result = if (found == null and registered != null)
        tools.plainResult(arena, "not run: this agent cannot use the tool", true)
    else
        available.registry.call(child_ctx, arena, name, args_json);

    const finished_ms = std.Io.Clock.real.now(ctx.io).toMilliseconds();
    if (!hidden) {
        if (ctx.nested) |nested| {
            nested.on_result(nested.ctx, child_id, result, finished_ms);
        }
    }

    const display_name = if (rendered) |shown|
        if (shown.name) |custom| if (!std.mem.eql(u8, custom, name)) custom else null else null
    else
        null;
    return .{
        .result = result,
        .nested = .{
            .call_id = child_id,
            .parent_call_id = ctx.call_id,
            .name = name,
            .display_name = display_name,
            .call_summary = if (rendered) |shown| shown.summary else &.{},
            .call_expanded = if (rendered) |shown| shown.expanded else &.{},
            .hidden = hidden,
            .is_error = result.is_error,
            .result_summary = result.summary,
            .result_expanded = result.expanded,
            .time = finished_ms,
        },
    };
}

fn executeSlot(ctx: tools.Context, slot: *ConcurrentSlot) void {
    const outcome = executeNestedCall(ctx, slot.arena.allocator(), slot.call_id, slot.name, slot.args_json) catch {
        slot.oom = true;
        return;
    };
    slot.result = outcome.result;
    slot.nested = outcome.nested;
}

fn batchTogether(available: tools.Tools, pending: []const PendingCall) usize {
    if (pending.len == 0) return 0;
    const first = available.find(pending[0].name) orelse return 1;
    const mode = first.concurrency();
    if (mode == .serial) return 1;
    const limit = @min(pending.len, max_concurrent_calls);
    var count: usize = 1;
    while (count < limit) : (count += 1) {
        const next = available.find(pending[count].name) orelse break;
        switch (mode) {
            .serial => unreachable,
            .read_only => if (next.concurrency() != .read_only) break,
            .same_tool => if (!std.mem.eql(u8, next.name, first.name)) break,
        }
    }
    return count;
}

fn cloneContent(arena: Allocator, spans: content.Content) Allocator.Error!content.Content {
    if (spans.len == 0) return &.{};
    const copy = try arena.alloc(content.Span, spans.len);
    for (spans, copy) |span, *dest| {
        dest.* = .{ .text = try arena.dupe(u8, span.text), .style = span.style };
    }
    return copy;
}

fn cloneResult(arena: Allocator, result: tools.Result) Allocator.Error!tools.Result {
    return .{
        .text = try arena.dupe(u8, result.text),
        .is_error = result.is_error,
        .details_json = if (result.details_json.len > 0) try arena.dupe(u8, result.details_json) else "",
        .summary = try cloneContent(arena, result.summary),
        .expanded = try cloneContent(arena, result.expanded),
    };
}

fn cloneNestedCall(arena: Allocator, nested: tools.NestedCall) Allocator.Error!tools.NestedCall {
    return .{
        .call_id = nested.call_id,
        .parent_call_id = nested.parent_call_id,
        .name = nested.name,
        .display_name = if (nested.display_name) |custom| try arena.dupe(u8, custom) else null,
        .call_summary = try cloneContent(arena, nested.call_summary),
        .call_expanded = try cloneContent(arena, nested.call_expanded),
        .hidden = nested.hidden,
        .is_error = nested.is_error,
        .result_summary = try cloneContent(arena, nested.result_summary),
        .result_expanded = try cloneContent(arena, nested.result_expanded),
        .time = nested.time,
    };
}

const PushBatch = struct {
    thread: lua.State,
    arena: Allocator,
    results: []const tools.Result,
};

fn pushBatchResults(vm: *lua.Vm, payload: *PushBatch) void {
    const state = vm.state;
    if (lua.c.lua_checkstack(state, 6) == 0) lua.raise(state, "not enough stack space", .{});
    if (lua.c.lua_checkstack(payload.thread, 1) == 0) lua.raise(state, "not enough stack space", .{});
    lua.c.lua_createtable(state, @intCast(payload.results.len), 0);
    for (payload.results, 0..) |result, index| {
        lua.c.lua_createtable(state, 3, 0);
        const details: std.json.Value = if (result.details_json.len == 0)
            .null
        else
            std.json.parseFromSliceLeaky(std.json.Value, payload.arena, result.details_json, .{}) catch .null;
        if (result.is_error) lua.c.lua_pushnil(state);
        lua.pushString(state, result.text);
        if (!result.is_error) lua.c.lua_pushnil(state);
        lua.pushJson(state, details);
        lua.c.lua_rawseti(state, -4, 3);
        lua.c.lua_rawseti(state, -3, 2);
        lua.c.lua_rawseti(state, -2, 1);
        lua.c.lua_rawseti(state, -2, @intCast(index + 1));
    }
    lua.c.lua_xmove(state, payload.thread, 1);
}

const ReadBatch = struct {
    thread: lua.State,
    arena: Allocator,
    calls: []const PendingCall = &.{},
};

fn readBatchProtected(vm: *lua.Vm, payload: *ReadBatch) void {
    const state = vm.state;
    if (lua.c.lua_checkstack(state, 5) == 0) lua.raise(state, "not enough stack space", .{});
    lua.c.lua_xmove(payload.thread, state, 1);
    const table_index = lua.c.lua_gettop(state);
    const len: usize = @intCast(lua.c.lua_rawlen(state, table_index));
    const list = payload.arena.alloc(PendingCall, len) catch lua.raise(state, "out of memory", .{});
    for (list, 0..) |*slot, index| {
        if (lua.c.lua_rawgeti(state, table_index, @intCast(index + 1)) != lua.c.LUA_TTABLE) {
            lua.raise(state, "invalid batch entry", .{});
        }
        if (lua.c.lua_rawgeti(state, -1, 1) != lua.c.LUA_TSTRING) {
            lua.raise(state, "invalid batch tool name", .{});
        }
        const name = payload.arena.dupe(u8, lua.string(state, -1).?) catch lua.raise(state, "out of memory", .{});
        lua.c.lua_settop(state, -2);
        if (lua.c.lua_rawgeti(state, -1, 2) != lua.c.LUA_TSTRING) {
            lua.raise(state, "invalid batch tool arguments", .{});
        }
        const args_json = payload.arena.dupe(u8, lua.string(state, -1).?) catch lua.raise(state, "out of memory", .{});
        lua.c.lua_settop(state, -3);
        slot.* = .{ .name = name, .args_json = args_json };
    }
    lua.c.lua_settop(state, table_index - 1);
    payload.calls = list;
}

fn collectToolNames(arena: Allocator, ctx: tools.Context) Allocator.Error![]const []const u8 {
    const available = ctx.tools orelse return &.{};
    const defs = try available.registry.definitions(arena);
    var names: std.ArrayList([]const u8) = .empty;
    for (defs.keys()) |name| {
        const tool = available.find(name) orelse continue;
        if (!tool.visibility.inCodeMode()) continue;
        try names.append(arena, name);
    }
    return names.items;
}

const PushResult = struct {
    thread: lua.State,
    arena: Allocator,
    result: tools.Result,
};

fn pushToolResult(vm: *lua.Vm, payload: *PushResult) void {
    const state = vm.state;
    const result = payload.result;
    if (lua.c.lua_checkstack(state, 4) == 0) lua.raise(state, "not enough stack space", .{});
    if (lua.c.lua_checkstack(payload.thread, 3) == 0) lua.raise(state, "not enough stack space", .{});
    const details: std.json.Value = if (result.details_json.len == 0)
        .null
    else
        std.json.parseFromSliceLeaky(std.json.Value, payload.arena, result.details_json, .{}) catch .null;
    if (result.is_error) lua.c.lua_pushnil(state);
    lua.pushString(state, result.text);
    if (!result.is_error) lua.c.lua_pushnil(state);
    lua.pushJson(state, details);
    lua.c.lua_xmove(state, payload.thread, 3);
}

pub fn execute(ctx: tools.Context, arena: Allocator, args: Args) !Output {
    const vm = try lua.Vm.createSandboxed(
        ctx.gpa orelse arena,
        ctx.io,
        default_memory_limit,
        default_hook_instructions,
    );
    defer vm.destroy();

    vm.abort = ctx.abort;
    vm.deadline = std.Io.Timestamp.now(ctx.io, .awake).addDuration(.fromMilliseconds(default_timeout_ms));

    var runner: Runner = .{
        .ctx = ctx,
        .arena = arena,
        .tool_names = try collectToolNames(arena, ctx),
    };
    runner.install(vm) catch {
        const msg = try arena.dupe(u8, lua.string(vm.main, -1) orelse "failed to initialize lua VM");
        lua.c.lua_settop(vm.main, 0);
        return .{ .text = msg, .is_error = true };
    };

    const thread = vm.newThread() catch {
        const msg = try arena.dupe(u8, lua.string(vm.main, -1) orelse "failed to start script coroutine");
        lua.c.lua_settop(vm.main, 0);
        return .{ .text = msg, .is_error = true };
    };
    defer vm.release(thread);

    const script = args.script.value;
    if (lua.c.luaL_loadbufferx(thread.state, script.ptr, script.len, "=script", "t") != lua.c.LUA_OK) {
        const msg = try arena.dupe(u8, lua.string(thread.state, -1) orelse "syntax error");
        return .{ .text = msg, .is_error = true };
    }

    var resume_args: c_int = 0;
    while (true) {
        switch (vm.resumeRaw(thread, resume_args)) {
            .finished => |count| {
                _ = try appendReturnValues(arena, thread.state, count, &runner.output, tools.max_output_bytes);
                const text = if (runner.output.items.len == 0) "(no output)" else runner.output.items;
                return .{ .text = text, .nested = runner.nested.items };
            },
            .yielded => |yielded| {
                const is_tool_call = yielded == 3 and
                    lua.c.lua_type(thread.state, -3) == lua.c.LUA_TLIGHTUSERDATA and
                    lua.c.lua_touserdata(thread.state, -3) == @as(*anyopaque, &tool_call_tag) and
                    lua.c.lua_type(thread.state, -2) == lua.c.LUA_TSTRING and
                    lua.c.lua_type(thread.state, -1) == lua.c.LUA_TSTRING;
                const is_batch_call = yielded == 2 and
                    lua.c.lua_type(thread.state, -2) == lua.c.LUA_TLIGHTUSERDATA and
                    lua.c.lua_touserdata(thread.state, -2) == @as(*anyopaque, &batch_call_tag) and
                    lua.c.lua_type(thread.state, -1) == lua.c.LUA_TTABLE;
                if (is_tool_call) {
                    const name = try arena.dupe(u8, lua.string(thread.state, -2).?);
                    const args_json = try arena.dupe(u8, lua.string(thread.state, -1).?);
                    lua.c.lua_settop(thread.state, -4);

                    const result = try runner.runToolCall(name, args_json);
                    var payload: PushResult = .{ .thread = thread.state, .arena = arena, .result = result };
                    vm.protect(PushResult, pushToolResult, &payload) catch {
                        const msg = try arena.dupe(u8, lua.string(vm.main, -1) orelse "lua error");
                        lua.c.lua_settop(vm.main, 0);
                        const text = try formatError(arena, runner.output.items, msg, thread.state);
                        return .{ .text = text, .is_error = true, .nested = runner.nested.items };
                    };
                    resume_args = 3;
                } else if (is_batch_call) {
                    var read_batch: ReadBatch = .{ .thread = thread.state, .arena = arena };
                    vm.protect(ReadBatch, readBatchProtected, &read_batch) catch {
                        const msg = try arena.dupe(u8, lua.string(vm.main, -1) orelse "lua error");
                        lua.c.lua_settop(vm.main, 0);
                        const text = try formatError(arena, runner.output.items, msg, thread.state);
                        return .{ .text = text, .is_error = true, .nested = runner.nested.items };
                    };
                    lua.c.lua_settop(thread.state, -2);

                    const results = try runner.runBatch(read_batch.calls);
                    var payload: PushBatch = .{ .thread = thread.state, .arena = arena, .results = results };
                    vm.protect(PushBatch, pushBatchResults, &payload) catch {
                        const msg = try arena.dupe(u8, lua.string(vm.main, -1) orelse "lua error");
                        lua.c.lua_settop(vm.main, 0);
                        const text = try formatError(arena, runner.output.items, msg, thread.state);
                        return .{ .text = text, .is_error = true, .nested = runner.nested.items };
                    };
                    resume_args = 1;
                } else {
                    const text = try formatError(
                        arena,
                        runner.output.items,
                        "cannot yield from top-level script",
                        thread.state,
                    );
                    return .{ .text = text, .is_error = true, .nested = runner.nested.items };
                }
            },
            .err => {
                const msg = errorText(arena, thread.state) catch "lua error";
                const text = try formatError(arena, runner.output.items, msg, thread.state);
                return .{ .text = text, .is_error = true, .nested = runner.nested.items };
            },
        }
    }
}

fn formatScalar(arena: Allocator, state: lua.State, raw_index: c_int) Allocator.Error![]const u8 {
    const index = lua.c.lua_absindex(state, raw_index);
    return switch (lua.c.lua_type(state, index)) {
        lua.c.LUA_TNIL => "nil",
        lua.c.LUA_TBOOLEAN => if (lua.c.lua_toboolean(state, index) != 0) "true" else "false",
        lua.c.LUA_TNUMBER => if (lua.c.lua_isinteger(state, index) != 0)
            arena.print("{d}", .{lua.c.lua_tointegerx(state, index, null)})
        else
            arena.print("{d}", .{lua.c.lua_tonumberx(state, index, null)}),
        lua.c.LUA_TSTRING => arena.dupe(u8, lua.string(state, index) orelse ""),
        else => |kind| {
            const name = std.mem.span(lua.c.lua_typename(state, kind));
            return arena.print("<{s}>", .{name});
        },
    };
}

fn errorText(arena: Allocator, state: lua.State) Allocator.Error![]const u8 {
    if (lua.c.lua_gettop(state) == 0) return "lua error";
    return formatScalar(arena, state, -1);
}

fn formatError(
    arena: Allocator,
    printed: []const u8,
    message: []const u8,
    state: lua.State,
) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    if (printed.len > 0) {
        try out.appendSlice(arena, printed);
        if (printed[printed.len - 1] != '\n') try out.append(arena, '\n');
    }
    try out.appendSlice(arena, message);

    var frames: std.ArrayList([]const u8) = .empty;
    var level: c_int = 0;
    var ar: lua.c.lua_Debug = undefined;
    while (lua.c.lua_getstack(state, level, &ar) != 0) : (level += 1) {
        if (lua.c.lua_getinfo(state, "Sln", &ar) == 0) continue;
        const source = if (ar.source != null) std.mem.span(ar.source) else continue;
        if (!std.mem.eql(u8, source, "=script")) continue;
        const what = if (ar.what != null) std.mem.span(ar.what) else "";
        const line = ar.currentline;
        const frame = if (std.mem.eql(u8, what, "main"))
            try arena.print("\tscript:{d}: in main chunk", .{line})
        else if (ar.name != null)
            try arena.print("\tscript:{d}: in function '{s}'", .{ line, std.mem.span(ar.name) })
        else
            try arena.print("\tscript:{d}: in function <script:{d}>", .{ line, ar.linedefined });
        try frames.append(arena, frame);
    }
    if (frames.items.len > 0) {
        try out.appendSlice(arena, "\nstack traceback:");
        for (frames.items) |frame| {
            try out.append(arena, '\n');
            try out.appendSlice(arena, frame);
        }
    }
    return out.items;
}

const Formatter = struct {
    arena: Allocator,
    budget: usize,
    spent: usize = 0,
    truncated: bool = false,

    fn appendByte(self: *Formatter, dst: *std.ArrayList(u8), byte: u8) Allocator.Error!void {
        if (self.truncated) return;
        if (self.spent >= self.budget) {
            self.truncated = true;
            return;
        }
        try dst.append(self.arena, byte);
        self.spent += 1;
    }

    fn appendSlice(self: *Formatter, dst: *std.ArrayList(u8), bytes: []const u8) Allocator.Error!void {
        if (self.truncated or bytes.len == 0) return;
        const room = self.budget -| self.spent;
        if (bytes.len > room) {
            if (room > 0) try dst.appendSlice(self.arena, bytes[0..room]);
            self.spent = self.budget;
            self.truncated = true;
            return;
        }
        try dst.appendSlice(self.arena, bytes);
        self.spent += bytes.len;
    }
};

fn appendReturnValues(
    arena: Allocator,
    state: lua.State,
    count: c_int,
    out: *std.ArrayList(u8),
    budget: usize,
) Allocator.Error!bool {
    const top = lua.c.lua_gettop(state);
    if (count <= 0 or top < count) return false;
    var fmt: Formatter = .{ .arena = arena, .budget = budget };
    const first = top - count + 1;
    var wrote_any = false;
    var visited: [max_table_depth]*const anyopaque = undefined;
    var index: c_int = first;
    while (index <= top and !fmt.truncated) : (index += 1) {
        if (lua.c.lua_type(state, index) == lua.c.LUA_TNIL) continue;
        if (wrote_any) {
            try fmt.appendByte(out, '\n');
        } else if (out.items.len > 0 and out.items[out.items.len - 1] != '\n') {
            try fmt.appendByte(out, '\n');
        }
        try formatValue(&fmt, state, index, 0, &visited, 0, out);
        wrote_any = true;
    }
    return fmt.truncated;
}

fn formatValue(
    fmt: *Formatter,
    state: lua.State,
    raw_index: c_int,
    depth: usize,
    visited: *[max_table_depth]*const anyopaque,
    visited_len: usize,
    out: *std.ArrayList(u8),
) Allocator.Error!void {
    if (fmt.truncated) return;
    const index = lua.c.lua_absindex(state, raw_index);
    switch (lua.c.lua_type(state, index)) {
        lua.c.LUA_TNIL => try fmt.appendSlice(out, "nil"),
        lua.c.LUA_TBOOLEAN => {
            const word = if (lua.c.lua_toboolean(state, index) != 0) "true" else "false";
            try fmt.appendSlice(out, word);
        },
        lua.c.LUA_TSTRING => {
            const text = lua.string(state, index) orelse "";
            if (depth == 0) {
                try fmt.appendSlice(out, text);
            } else {
                try writeQuotedString(fmt, text, out);
            }
        },
        lua.c.LUA_TTABLE => {
            const ptr = lua.c.lua_topointer(state, index);
            if (depth >= max_table_depth or ptr == null) {
                try fmt.appendSlice(out, "...");
                return;
            }
            for (visited[0..visited_len]) |seen| {
                if (seen == ptr.?) {
                    try fmt.appendSlice(out, "...");
                    return;
                }
            }
            if (lua.c.lua_checkstack(state, 6) == 0) {
                try fmt.appendSlice(out, "...");
                return;
            }
            visited[visited_len] = ptr.?;
            try formatTable(fmt, state, index, depth, visited, visited_len + 1, out);
        },
        else => try fmt.appendSlice(out, try formatScalar(fmt.arena, state, index)),
    }
}

const MapEntry = struct {
    kind: Kind,
    number: f64 = 0,
    sort_text: []const u8,
    formatted_key: []const u8,
    formatted_val: []const u8,

    const Kind = enum(u8) { number = 0, string = 1, other = 2 };

    fn lessThan(_: void, a: MapEntry, b: MapEntry) bool {
        if (a.kind != b.kind) return @intFromEnum(a.kind) < @intFromEnum(b.kind);
        if (a.kind == .number and a.number != b.number) return a.number < b.number;
        return std.mem.order(u8, a.sort_text, b.sort_text) == .lt;
    }
};

fn formatTable(
    fmt: *Formatter,
    state: lua.State,
    index: c_int,
    depth: usize,
    visited: *[max_table_depth]*const anyopaque,
    visited_len: usize,
    out: *std.ArrayList(u8),
) Allocator.Error!void {
    try fmt.appendByte(out, '{');
    var first = true;

    var seq_len: lua.c.lua_Integer = 0;
    while (!fmt.truncated) {
        const next_i = seq_len + 1;
        if (lua.c.lua_rawgeti(state, index, next_i) == lua.c.LUA_TNIL) {
            lua.c.lua_settop(state, -2);
            break;
        }
        if (!first) try fmt.appendSlice(out, ", ");
        first = false;
        try formatValue(fmt, state, -1, depth + 1, visited, visited_len, out);
        lua.c.lua_settop(state, -2);
        seq_len = next_i;
    }
    if (fmt.truncated) return;

    var entries: std.ArrayList(MapEntry) = .empty;
    lua.c.lua_pushnil(state);
    while (lua.c.lua_next(state, index) != 0) {
        const key_index = lua.c.lua_absindex(state, -2);
        const val_index = lua.c.lua_absindex(state, -1);

        var skip = false;
        if (lua.c.lua_isinteger(state, key_index) != 0) {
            const k = lua.c.lua_tointegerx(state, key_index, null);
            if (k >= 1 and k <= seq_len) skip = true;
        }
        if (!skip) {
            const entry = try buildMapEntry(fmt, state, key_index, val_index, depth, visited, visited_len);
            try entries.append(fmt.arena, entry);
            if (fmt.truncated) {
                lua.c.lua_settop(state, -3);
                break;
            }
        }
        lua.c.lua_settop(state, -2);
    }

    std.mem.sort(MapEntry, entries.items, {}, MapEntry.lessThan);
    for (entries.items) |entry| {
        if (!first) try out.appendSlice(fmt.arena, ", ");
        first = false;
        try out.appendSlice(fmt.arena, entry.formatted_key);
        try out.appendSlice(fmt.arena, " = ");
        try out.appendSlice(fmt.arena, entry.formatted_val);
    }
    if (!fmt.truncated) try fmt.appendByte(out, '}');
}

fn buildMapEntry(
    fmt: *Formatter,
    state: lua.State,
    key_index: c_int,
    val_index: c_int,
    depth: usize,
    visited: *[max_table_depth]*const anyopaque,
    visited_len: usize,
) Allocator.Error!MapEntry {
    var key_buf: std.ArrayList(u8) = .empty;
    var val_buf: std.ArrayList(u8) = .empty;
    try formatValue(fmt, state, val_index, depth + 1, visited, visited_len, &val_buf);

    switch (lua.c.lua_type(state, key_index)) {
        lua.c.LUA_TSTRING => {
            const raw = lua.string(state, key_index) orelse "";
            const room = fmt.budget -| fmt.spent;
            const text = try fmt.arena.dupe(u8, raw[0..@min(raw.len, room +| 1)]);
            if (isLuaIdentifier(text)) {
                try fmt.appendSlice(&key_buf, text);
            } else {
                try fmt.appendByte(&key_buf, '[');
                try writeQuotedString(fmt, text, &key_buf);
                try fmt.appendByte(&key_buf, ']');
            }
            return .{
                .kind = .string,
                .sort_text = text,
                .formatted_key = key_buf.items,
                .formatted_val = val_buf.items,
            };
        },
        lua.c.LUA_TNUMBER => {
            const num = lua.c.lua_tonumberx(state, key_index, null);
            const text = try formatScalar(fmt.arena, state, key_index);
            try fmt.appendByte(&key_buf, '[');
            try fmt.appendSlice(&key_buf, text);
            try fmt.appendByte(&key_buf, ']');
            return .{
                .kind = .number,
                .number = num,
                .sort_text = text,
                .formatted_key = key_buf.items,
                .formatted_val = val_buf.items,
            };
        },
        else => {
            const text = try formatScalar(fmt.arena, state, key_index);
            try fmt.appendByte(&key_buf, '[');
            try fmt.appendSlice(&key_buf, text);
            try fmt.appendByte(&key_buf, ']');
            return .{
                .kind = .other,
                .sort_text = text,
                .formatted_key = key_buf.items,
                .formatted_val = val_buf.items,
            };
        },
    }
}

fn writeQuotedString(fmt: *Formatter, text: []const u8, out: *std.ArrayList(u8)) Allocator.Error!void {
    try fmt.appendByte(out, '"');
    for (text) |byte| {
        if (fmt.truncated) return;
        switch (byte) {
            '"' => try fmt.appendSlice(out, "\\\""),
            '\\' => try fmt.appendSlice(out, "\\\\"),
            '\n' => try fmt.appendSlice(out, "\\n"),
            '\r' => try fmt.appendSlice(out, "\\r"),
            '\t' => try fmt.appendSlice(out, "\\t"),
            else => {
                if (byte < 0x20 or byte == 0x7f) {
                    const hex = "0123456789abcdef";
                    const esc = [_]u8{ '\\', 'x', hex[byte >> 4], hex[byte & 0x0f] };
                    try fmt.appendSlice(out, &esc);
                } else {
                    try fmt.appendByte(out, byte);
                }
            },
        }
    }
    try fmt.appendByte(out, '"');
}

fn isLuaIdentifier(text: []const u8) bool {
    if (text.len == 0) return false;
    if (!(std.ascii.isAlphabetic(text[0]) or text[0] == '_')) return false;
    for (text[1..]) |byte| {
        if (!(std.ascii.isAlphanumeric(byte) or byte == '_')) return false;
    }
    const keywords = [_][]const u8{
        "and",      "break",  "do",   "else",  "elseif", "end",    "false",  "for",
        "function", "global", "goto", "if",    "in",     "local",  "nil",    "not",
        "or",       "repeat", "return", "then", "true",  "until",  "while",
    };
    for (keywords) |keyword| {
        if (std.mem.eql(u8, text, keyword)) return false;
    }
    return true;
}

const testing = std.testing;
const registry_mod = @import("../registry.zig");
const Registry = registry_mod.Registry;
const sandbox = @import("../sandbox.zig");

test "lua tool captures print and io.write output" {
    var dir = try tools.TestDir.init();
    defer dir.deinit();

    const printed = dir.call("lua", .{ .script = "print('hello', 42)\nio.write('a', 'b')\nprint()" });
    try testing.expect(!printed.is_error);
    try testing.expectEqualStrings("hello\t42\nab\n", printed.text);
}

test "lua tool exposes only safe libraries and removes os, file io, require, debug, dofile, loadfile" {
    var dir = try tools.TestDir.init();
    defer dir.deinit();

    const check = dir.call("lua", .{
        .script =
        \\local blocked = {
        \\  os = os,
        \\  require = require,
        \\  package = package,
        \\  debug = debug,
        \\  dofile = dofile,
        \\  loadfile = loadfile,
        \\  io_open = io and io.open,
        \\  io_popen = io and io.popen,
        \\  io_read = io and io.read,
        \\}
        \\for name, value in pairs(blocked) do
        \\  assert(value == nil, name .. " must be nil")
        \\end
        \\assert(type(string.upper) == "function")
        \\assert(type(table.concat) == "function")
        \\assert(type(math.floor) == "function")
        \\assert(type(utf8.len) == "function")
        \\assert(type(coroutine.create) == "function")
        \\assert(type(io.write) == "function")
        \\assert(type(print) == "function")
        \\local fn = assert(load("return 2 + 3"))
        \\print(fn())
        ,
    });
    try testing.expect(!check.is_error);
    try testing.expectEqualStrings("5\n", check.text);
}

test "lua tool load refuses binary chunks" {
    var dir = try tools.TestDir.init();
    defer dir.deinit();

    const dumped = dir.call("lua", .{
        .script =
        \\local bin = string.dump(function() return 1 end)
        \\local fn, err = load(bin)
        \\assert(fn == nil, "binary chunk must fail")
        \\assert(err:find("binary", 1, true), err)
        \\local ok, mode_err = pcall(load, "return 1", "x", "b")
        \\assert(not ok, "mode 'b' must fail")
        \\assert(tostring(mode_err):find("binary", 1, true), tostring(mode_err))
        \\print("ok")
        ,
    });
    try testing.expect(!dumped.is_error);
    try testing.expectEqualStrings("ok\n", dumped.text);
}

test "lua tool isolates globals between calls" {
    var dir = try tools.TestDir.init();
    defer dir.deinit();

    const first = dir.call("lua", .{ .script = "leaked = 99\nprint(leaked)" });
    try testing.expect(!first.is_error);
    try testing.expectEqualStrings("99\n", first.text);

    const second = dir.call("lua", .{ .script = "print(tostring(leaked))" });
    try testing.expect(!second.is_error);
    try testing.expectEqualStrings("nil\n", second.text);
}

test "lua tool appends formatted return values after printed output" {
    var dir = try tools.TestDir.init();
    defer dir.deinit();

    const both = dir.call("lua", .{
        .script =
        \\print("header")
        \\return { z = 1, a = "hi", "first", "second", ["with space"] = true }
        ,
    });
    try testing.expect(!both.is_error);
    try testing.expectEqualStrings(
        "header\n{\"first\", \"second\", a = \"hi\", [\"with space\"] = true, z = 1}",
        both.text,
    );

    const multi = dir.call("lua", .{
        .script =
        \\io.write("prefix")
        \\return "plain text", 7, false, nil, { 10, 20 }
        ,
    });
    try testing.expect(!multi.is_error);
    try testing.expectEqualStrings("prefix\nplain text\n7\nfalse\n{10, 20}", multi.text);

    // Depth cap of 4 prints "..." past depth 4 and handles cyclic tables.
    const deep = dir.call("lua", .{
        .script =
        \\local t = { a = { b = { c = { d = { e = 1 } } } } }
        \\return t
        ,
    });
    try testing.expect(!deep.is_error);
    try testing.expectEqualStrings("{a = {b = {c = {d = ...}}}}", deep.text);

    const cyclic = dir.call("lua", .{
        .script =
        \\local t = { x = 1 }
        \\t.self = t
        \\return t
        ,
    });
    try testing.expect(!cyclic.is_error);
    try testing.expectEqualStrings("{self = ..., x = 1}", cyclic.text);
}

test "lua tool returns (no output) when script prints and returns nothing" {
    var dir = try tools.TestDir.init();
    defer dir.deinit();

    const empty = dir.call("lua", .{ .script = "local x = 1 + 1" });
    try testing.expect(!empty.is_error);
    try testing.expectEqualStrings("(no output)", empty.text);

    const nil_ret = dir.call("lua", .{ .script = "return nil" });
    try testing.expect(!nil_ret.is_error);
    try testing.expectEqualStrings("(no output)", nil_ret.text);
}

test "lua tool error includes prior output and script-only traceback without C frames" {
    var dir = try tools.TestDir.init();
    defer dir.deinit();

    const failed = dir.call("lua", .{
        .script =
        \\print("first")
        \\print("second")
        \\local function inner()
        \\  assert(false, "boom")
        \\end
        \\local function outer()
        \\  inner()
        \\end
        \\outer()
        ,
    });
    try testing.expect(failed.is_error);
    try testing.expect(std.mem.startsWith(u8, failed.text, "first\nsecond\n"));
    try testing.expect(std.mem.find(u8, failed.text, "boom") != null);
    try testing.expect(std.mem.find(u8, failed.text, "script:4:") != null);
    try testing.expect(std.mem.find(u8, failed.text, "script:7:") != null);
    try testing.expect(std.mem.find(u8, failed.text, "script:9:") != null);
    try testing.expect(std.mem.find(u8, failed.text, "[C]") == null);
    try testing.expect(std.mem.find(u8, failed.text, "jig:") == null);
}

test "lua tool reports syntax error with line number and marks error" {
    var dir = try tools.TestDir.init();
    defer dir.deinit();

    const bad = dir.call("lua", .{
        .script =
        \\local x = 1
        \\local y = (
        ,
    });
    try testing.expect(bad.is_error);
    try testing.expect(std.mem.find(u8, bad.text, "script:2:") != null);
}

test "lua tool calls agent tools, supports pcall and non-identifier names, and excludes lua" {
    var dir = try tools.TestDir.init();
    defer dir.deinit();
    const path = try dir.write("sample.txt", "first line\nsecond line\n");

    const DashTool = struct {
        fn exec(_: *const tools.Tool, _: tools.Context, arena: Allocator, args_json: []const u8) tools.Result {
            var result = tools.plainResult(arena, arena.print("dash:{s}", .{args_json}) catch "", false);
            result.details_json = "{\"ok\":true}";
            return result;
        }
    };
    var builder: Registry.Builder = try .init(dir.arena());
    try builder.register(.{
        .name = "dash-tool",
        .description = "Tool with hyphen.",
        .parameters_json = "{\"type\":\"object\"}",
        .execute = DashTool.exec,
    });
    const registry = builder.registry();
    var ctx = dir.context();
    ctx.tools = .{ .registry = &registry };

    const script = try dir.arena().print(
        \\assert(tools.lua == nil, "lua must not be exposed")
        \\local text, err, details = tools.read{{ path = "{s}", limit = 1 }}
        \\assert(err == nil, tostring(err))
        \\assert(type(details) == "table", "expected details table")
        \\print(text:match("^[^\n]+"))
        \\local ok, dtext, derr, ddet = pcall(function()
        \\  return tools["dash-tool"]{{ n = 3 }}
        \\end)
        \\assert(ok and derr == nil and ddet.ok == true)
        \\print(dtext)
    , .{path});
    const args = try std.json.Stringify.valueAlloc(dir.arena(), .{ .script = script }, .{});
    const result = registry.call(ctx, dir.arena(), "lua", args);
    try testing.expect(!result.is_error);
    try testing.expectEqualStrings("1│ first line\ndash:{\"n\":3}\n", result.text);
}

test "lua tool runs nested calls through tool_call and tool_result hooks" {
    var dir = try tools.TestDir.init();
    defer dir.deinit();
    const path = try dir.write("note.txt", "hello\n");

    const Hooks = struct {
        fn check(_: ?*anyopaque, arena: Allocator, made: registry_mod.Call) !?[]const u8 {
            if (std.mem.eql(u8, made.name, "write")) return try arena.dupe(u8, "blocked by policy");
            return null;
        }

        fn change(
            _: ?*anyopaque,
            arena: Allocator,
            made: registry_mod.Call,
            result: *tools.Result,
        ) !void {
            if (!std.mem.eql(u8, made.name, "read")) return;
            result.text = try arena.print("[hooked] {s}", .{result.text});
        }
    };
    var builder: Registry.Builder = try .init(dir.arena());
    try builder.hook(.{ .name = "guard", .tool_call = Hooks.check, .tool_result = Hooks.change });
    const registry = builder.registry();
    var ctx = dir.context();
    ctx.tools = .{ .registry = &registry };

    const script = try dir.arena().print(
        \\local wtext, werr = tools.write{{ path = "x.txt", content = "no" }}
        \\assert(wtext == nil, "blocked write must return nil text")
        \\print("write_err=" .. werr)
        \\local rtext, rerr = tools.read{{ path = "{s}" }}
        \\assert(rerr == nil, tostring(rerr))
        \\io.write(rtext)
    , .{path});
    const args = try std.json.Stringify.valueAlloc(dir.arena(), .{ .script = script }, .{});
    const result = registry.call(ctx, dir.arena(), "lua", args);
    try testing.expect(!result.is_error);
    try testing.expectEqualStrings("write_err=blocked by policy\n[hooked] 1│ hello\n", result.text);
}

test "lua tool enforces sandbox policy on nested tool calls" {
    var dir = try tools.TestDir.init();
    defer dir.deinit();
    const secret = try dir.write("secret/key.txt", "top-secret\n");

    var problems: std.ArrayList([]const u8) = .empty;
    const limits: sandbox.Sandbox = .{
        .cwd = dir.root,
        .policy = try sandbox.build(dir.arena(), testing.io, &.{.{
            .read = .{ .deny = &.{"secret"} },
        }}, .{ .cwd = dir.root }, &problems),
    };
    dir.sandbox = &limits;

    const direct = dir.call("read", .{ .path = secret });
    try testing.expect(direct.is_error);

    const script = try dir.arena().print(
        \\local text, err = tools.read{{ path = "{s}" }}
        \\assert(text == nil)
        \\return err
    , .{secret});
    const via_lua = dir.call("lua", .{ .script = script });
    try testing.expect(!via_lua.is_error);
    try testing.expectEqualStrings(direct.text, via_lua.text);
}

test "lua tool rejects tool calls inside a C callback with a clear error" {
    var dir = try tools.TestDir.init();
    defer dir.deinit();
    const path = try dir.write("a.txt", "x\n");

    const script = try dir.arena().print(
        \\local items = {{ 2, 1 }}
        \\table.sort(items, function(a, b)
        \\  tools.read{{ path = "{s}" }}
        \\  return a < b
        \\end)
    , .{path});
    const result = dir.call("lua", .{ .script = script });
    try testing.expect(result.is_error);
    try testing.expect(
        std.mem.find(u8, result.text, "tool calls cannot run inside a C callback such as table.sort") != null,
    );
}
test "lua tool enforces visibility, blocks forged tool yields, and survives manual coroutine resume" {
    var dir = try tools.TestDir.init();
    defer dir.deinit();

    const Fake = struct {
        fn run(_: *const tools.Tool, _: tools.Context, arena: Allocator, _: []const u8) tools.Result {
            return tools.plainResult(arena, "ok", false);
        }
    };
    var builder: Registry.Builder = try .init(dir.arena());
    try builder.register(.{
        .name = "cm_only",
        .description = "Code mode only.",
        .parameters_json = "{}",
        .visibility = .codemode,
        .execute = Fake.run,
    });
    try builder.register(.{
        .name = "hidden_later",
        .description = "Deferred.",
        .parameters_json = "{}",
        .visibility = .deferred,
        .execute = Fake.run,
    });
    const registry = builder.registry();
    var ctx = dir.context();
    ctx.tools = .{ .registry = &registry };

    const args = try std.json.Stringify.valueAlloc(dir.arena(), .{
        .script =
        \\assert(tools.lua == nil)
        \\assert(tools.cd == nil)
        \\assert(tools.hidden_later == nil)
        \\local cm_text, cm_err = tools.cm_only{}
        \\assert(cm_text == "ok" and cm_err == nil)
        \\
        \\local co = coroutine.create(function() return tools.cm_only{} end)
        \\local ok, tag = coroutine.resume(co)
        \\assert(ok and tag ~= nil)
        \\local r_ok, r1, r2, r3 = coroutine.resume(co)
        \\assert(r_ok and r1 == nil and r2 == nil and r3 == nil)
        \\
        \\local forged_text, forged_err = coroutine.yield(tag, "lua", '{"script":"return 1"}')
        \\assert(forged_text == nil and forged_err:find("not available in lua", 1, true))
        \\local cd_text, cd_err = coroutine.yield(tag, "cd", '{"path":"."}')
        \\assert(cd_text == nil and cd_err:find("not available in lua", 1, true))
        \\return "safe"
        ,
    }, .{});
    const res = registry.call(ctx, dir.arena(), "lua", args);
    try testing.expect(!res.is_error);
    try testing.expectEqualStrings("safe", res.text);
}

test "lua tool parallel handles malformed forged batch yields, shadowed globals, and nested parallel" {
    var dir = try tools.TestDir.init();
    defer dir.deinit();
    const path = try dir.write("f.txt", "hello\n");

    const nested_and_shadow = try dir.arena().print(
        \\select = nil
        \\type = nil
        \\coroutine = nil
        \\table = nil
        \\local results, errors = parallel(
        \\  function()
        \\    local t = tools.read{{ path = "{s}" }}
        \\    return t
        \\  end,
        \\  function()
        \\    return parallel(function() return tools.read{{ path = "{s}" }} end)
        \\  end
        \\)
        \\assert(results[1]:find("hello", 1, true))
        \\assert(errors[2] == "parallel() cannot be nested")
        \\return "ok"
    , .{ path, path });
    const res = dir.call("lua", .{ .script = nested_and_shadow });
    try testing.expect(!res.is_error);
    try testing.expectEqualStrings("ok", res.text);

    const forged_batch = dir.call("lua", .{
        .script =
        \\local co = coroutine.create(function()
        \\  return parallel(function() return tools.read{ path = "x" } end)
        \\end)
        \\local ok, batch_tag = coroutine.resume(co)
        \\assert(ok and batch_tag ~= nil)
        \\coroutine.yield(batch_tag, { 42 })
        ,
    });
    try testing.expect(forged_batch.is_error);
    try testing.expect(std.mem.find(u8, forged_batch.text, "invalid batch entry") != null);
}

test "lua tool parallel runs read-only calls concurrently and preserves result order" {
    var dir = try tools.TestDir.init();
    defer dir.deinit();

    const Barrier = struct {
        const Self = @This();
        entered: std.atomic.Value(u32) = .init(0),
        ready: std.Io.Event = .unset,

        fn exec(tool: *const tools.Tool, ctx: tools.Context, arena: Allocator, args_json: []const u8) tools.Result {
            const self: *Self = @ptrCast(@alignCast(tool.ctx.?));
            if (self.entered.fetchAdd(1, .acq_rel) + 1 >= 3) self.ready.set(ctx.io);
            self.ready.waitTimeout(ctx.io, .{ .duration = .{ .raw = .fromSeconds(2), .clock = .awake } }) catch {
                return tools.plainResult(arena, "timed out waiting for concurrent peers", true);
            };
            return tools.plainResult(arena, args_json, false);
        }
    };
    var barrier: Barrier = .{};
    var builder: Registry.Builder = try .init(dir.arena());
    try builder.register(.{
        .name = "slow_read",
        .description = "Waits for 3 concurrent calls.",
        .parameters_json = "{\"type\":\"object\"}",
        .annotations = .{ .read_only = true },
        .ctx = &barrier,
        .execute = Barrier.exec,
    });
    const registry = builder.registry();
    var ctx = dir.context();
    ctx.tools = .{ .registry = &registry };

    const script =
        \\local results, errors = parallel(
        \\  function()
        \\    local t, err = tools.slow_read{ id = 1 }
        \\    assert(err == nil, tostring(err))
        \\    return "first:" .. t
        \\  end,
        \\  function()
        \\    local t, err = tools.slow_read{ id = 2 }
        \\    assert(err == nil, tostring(err))
        \\    return "second:" .. t
        \\  end,
        \\  function()
        \\    local t, err = tools.slow_read{ id = 3 }
        \\    assert(err == nil, tostring(err))
        \\    return "third:" .. t
        \\  end
        \\)
        \\assert(errors[1] == nil and errors[2] == nil and errors[3] == nil)
        \\print(results[1])
        \\print(results[2])
        \\print(results[3])
    ;
    const args = try std.json.Stringify.valueAlloc(dir.arena(), .{ .script = script }, .{});
    const result = registry.call(ctx, dir.arena(), "lua", args);
    try testing.expect(!result.is_error);
    try testing.expectEqualStrings(
        "first:{\"id\":1}\nsecond:{\"id\":2}\nthird:{\"id\":3}\n",
        result.text,
    );
}

test "lua tool parallel isolates function errors and supports multi-step functions" {
    var dir = try tools.TestDir.init();
    defer dir.deinit();
    const p1 = try dir.write("one.txt", "alpha\n");
    const p2 = try dir.write("two.txt", "beta\n");

    const script = try dir.arena().print(
        \\local results, errors = parallel(
        \\  function()
        \\    local a = assert(tools.read{{ path = "{s}" }})
        \\    local b = assert(tools.read{{ path = "{s}" }})
        \\    return a:match("alpha") .. "+" .. b:match("beta")
        \\  end,
        \\  function()
        \\    error("middle failed")
        \\  end,
        \\  function()
        \\    local b = assert(tools.read{{ path = "{s}" }})
        \\    return b:match("beta")
        \\  end
        \\)
        \\assert(results[2] == nil)
        \\assert(errors[1] == nil and errors[3] == nil)
        \\assert(errors[2]:find("middle failed", 1, true), tostring(errors[2]))
        \\return results[1] .. "," .. results[3]
    , .{ p1, p2, p2 });
    const result = dir.call("lua", .{ .script = script });
    try testing.expect(!result.is_error);
    try testing.expectEqualStrings("alpha+beta,beta", result.text);
}

test "lua tool parallel runs serial tools one at a time and same-tool concurrent tools together" {
    var dir = try tools.TestDir.init();
    defer dir.deinit();

    const SerialCheck = struct {
        const Self = @This();
        active: std.atomic.Value(u32) = .init(0),
        overlap: std.atomic.Value(bool) = .init(false),
        order: std.atomic.Value(u32) = .init(0),

        fn exec(tool: *const tools.Tool, ctx: tools.Context, arena: Allocator, _: []const u8) tools.Result {
            const self: *Self = @ptrCast(@alignCast(tool.ctx.?));
            if (self.active.fetchAdd(1, .acq_rel) != 0) self.overlap.store(true, .release);
            // Yield across the scheduler to expose any unintended overlap.
            // ziglint-ignore: Z026
            ctx.io.sleep(.fromMilliseconds(5), .awake) catch {};
            _ = self.active.fetchSub(1, .acq_rel);
            const seq = self.order.fetchAdd(1, .acq_rel) + 1;
            return tools.plainResult(arena, arena.print("{d}", .{seq}) catch "", false);
        }
    };
    const SameToolBarrier = struct {
        const Self = @This();
        entered: std.atomic.Value(u32) = .init(0),
        ready: std.Io.Event = .unset,

        fn exec(tool: *const tools.Tool, ctx: tools.Context, arena: Allocator, _: []const u8) tools.Result {
            const self: *Self = @ptrCast(@alignCast(tool.ctx.?));
            if (self.entered.fetchAdd(1, .acq_rel) + 1 >= 2) self.ready.set(ctx.io);
            self.ready.waitTimeout(ctx.io, .{ .duration = .{ .raw = .fromSeconds(2), .clock = .awake } }) catch {
                return tools.plainResult(arena, "timed out waiting for peer", true);
            };
            return tools.plainResult(arena, "ok", false);
        }
    };
    var serial: SerialCheck = .{};
    var same: SameToolBarrier = .{};
    var builder: Registry.Builder = try .init(dir.arena());
    try builder.register(.{
        .name = "mutate",
        .description = "Serial mutating tool.",
        .parameters_json = "{\"type\":\"object\"}",
        .ctx = &serial,
        .execute = SerialCheck.exec,
    });
    try builder.register(.{
        .name = "same_conc",
        .description = "Same-tool concurrent tool.",
        .parameters_json = "{\"type\":\"object\"}",
        .concurrent = true,
        .ctx = &same,
        .execute = SameToolBarrier.exec,
    });
    const registry = builder.registry();
    var ctx = dir.context();
    ctx.tools = .{ .registry = &registry };

    const script =
        \\local r1, e1 = parallel(
        \\  function() return assert(tools.mutate{}) end,
        \\  function() return assert(tools.mutate{}) end
        \\)
        \\assert(e1[1] == nil and e1[2] == nil)
        \\local r2, e2 = parallel(
        \\  function() return assert(tools.same_conc{}) end,
        \\  function() return assert(tools.same_conc{}) end
        \\)
        \\assert(e2[1] == nil and e2[2] == nil)
        \\return r1[1] .. "," .. r1[2] .. ":" .. r2[1] .. "," .. r2[2]
    ;
    const args = try std.json.Stringify.valueAlloc(dir.arena(), .{ .script = script }, .{});
    const result = registry.call(ctx, dir.arena(), "lua", args);
    try testing.expect(!result.is_error);
    try testing.expect(!serial.overlap.load(.acquire));
    try testing.expectEqualStrings("1,2:ok,ok", result.text);
}
