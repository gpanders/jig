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

    fn runToolCall(self: *Runner, name: []const u8, args_json: []const u8) Allocator.Error!tools.Result {
        const available = self.ctx.tools orelse return tools.plainResult(
            self.arena,
            "tool calls are not available here",
            true,
        );
        if (available.depth >= max_nesting) {
            return tools.plainResult(self.arena, "not run: tool call nesting limit reached", true);
        }
        const registered = available.registry.find(name);
        if (registered) |tool| {
            if (!tool.visibility.inCodeMode()) {
                return tools.plainResult(self.arena, "not run: tool is not available in lua", true);
            }
        }
        self.call_seq += 1;
        const child_id = if (self.ctx.call_id.len > 0)
            try self.arena.print("{s}/{d}", .{ self.ctx.call_id, self.call_seq })
        else
            try self.arena.print("{d}", .{self.call_seq});

        const found = available.find(name);
        const render_ctx: tools.RenderContext = .{
            .cwd = self.ctx.metadata.cwd orelse "",
            .session = self.ctx.metadata.session,
            .tools = available,
        };
        const rendered = try available.registry.renderCall(self.arena, render_ctx, name, args_json);
        const hidden = self.ctx.hidden or rendered == null;
        if (!hidden) {
            if (self.ctx.nested) |nested| {
                nested.on_call(nested.ctx, child_id, self.ctx.call_id, name, rendered.?);
                const started_ms = std.Io.Clock.real.now(self.ctx.io).toMilliseconds();
                nested.on_start(nested.ctx, child_id, started_ms, &.{});
            }
        }

        var child_ctx = self.ctx;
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
            tools.plainResult(self.arena, "not run: this agent cannot use the tool", true)
        else
            available.registry.call(child_ctx, self.arena, name, args_json);

        const finished_ms = std.Io.Clock.real.now(self.ctx.io).toMilliseconds();
        if (!hidden) {
            if (self.ctx.nested) |nested| {
                nested.on_result(nested.ctx, child_id, result, finished_ms);
            }
        }

        const display_name = if (rendered) |shown|
            if (shown.name) |custom| if (!std.mem.eql(u8, custom, name)) custom else null else null
        else
            null;
        try self.nested.append(self.arena, .{
            .call_id = child_id,
            .parent_call_id = self.ctx.call_id,
            .name = name,
            .display_name = display_name,
            .call_summary = if (rendered) |shown| shown.summary else &.{},
            .call_expanded = if (rendered) |shown| shown.expanded else &.{},
            .hidden = hidden,
            .is_error = result.is_error,
            .result_summary = result.summary,
            .result_expanded = result.expanded,
            .time = finished_ms,
        });
        return result;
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
                if (!is_tool_call) {
                    const text = try formatError(
                        arena,
                        runner.output.items,
                        "cannot yield from top-level script",
                        thread.state,
                    );
                    return .{ .text = text, .is_error = true, .nested = runner.nested.items };
                }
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
        \\-- Capture the internal tag and try to forge direct-only tool calls.
        \\local co = coroutine.create(function() return tools.cm_only{} end)
        \\local ok, tag = coroutine.resume(co)
        \\assert(ok and tag ~= nil)
        \\-- Resuming the inner coroutine with 0 args must not crash.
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
