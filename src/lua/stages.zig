//! Runs Lua functions as the stages of a tool call.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;

const Latch = @import("../base/Latch.zig");
const protocol = @import("../protocol/protocol.zig");
const shared_results = @import("../protocol/result.zig");
const Presentation = shared_results.Presentation;
const provider = @import("../providers/provider.zig");
const helpers = @import("../testing.zig");
const registry_mod = @import("../tools/registry.zig");
const HookCall = registry_mod.Call;
const Registry = registry_mod.Registry;
const staged = @import("../tools/staged.zig");
const tools = @import("../tools/tools.zig");
const watched_calls = @import("../tools/watched.zig");
const StagedCall = watched_calls.StagedCall;
const extension = @import("extension.zig");
const Host = extension.Host;
const lua = @import("lua.zig");
const c = lua.c;
const State = lua.State;
const LuaActor = @import("LuaActor.zig");
const lua_result = @import("result.zig");
const lua_ui = @import("ui.zig");

/// A tool whose stages are calls of one Lua function.
pub const LuaStages = struct {
    host: *Host,
    /// The tool that runs and formats the calls for which this one has no
    /// function.
    base: ?*const tools.Tool = null,
    /// A registry reference to `execute(ctx, args, state)`.
    function: ?c_int = null,
    /// A registry reference to `format(ctx, args)`.
    format_function: ?c_int = null,

    fn of(tool: *const tools.Tool) ?*const LuaStages {
        if (tool.stage != execute) return null;
        return @ptrCast(@alignCast(tool.ctx orelse return null));
    }

    /// The `stage` function of a tool whose `ctx` is a `LuaStages`.
    pub fn execute(
        tool: *const tools.Tool,
        run: *staged.Run,
        ctx: tools.Context,
        arena: Allocator,
        args_json: []const u8,
        state_json: ?[]const u8,
    ) staged.Run.Error!staged.Stage {
        const self = of(tool) orelse return ended(staged.failure("the tool has no stages"));
        const function = self.function orelse {
            const base = self.base orelse return ended(staged.failure("the tool has no stages"));
            const stage = base.stage orelse return ended(staged.failure("the tool has no stages"));
            return stage(base, run, ctx, arena, args_json, state_json);
        };
        const host = self.host;
        var scratch: std.heap.ArenaAllocator = .init(host.gpa);
        defer scratch.deinit();
        var call: StageCall = .{
            .host = host,
            .function = function,
            .arena = arena,
            .args_json = args_json,
            .state_json = state_json,
            .running = .{ .ctx = ctx, .arena = arena, .output_scratch = &scratch, .staged = run },
        };
        defer call.running.deinit(host.gpa);
        var work: Host.Job = undefined;
        work.init(host, .task, ctx.call.abort);
        defer work.deinit();
        work.running = &call.running;
        work.request.ctx = &call;
        work.request.start = StageCall.start;
        work.request.finish = StageCall.finish;
        host.lua_actor.call(&work.request);
        if (work.request.message()) |message| return ended(staged.failure(try arena.dupe(u8, message)));
        return call.stage;
    }

    fn ended(outcome: staged.Outcome) staged.Stage {
        return .{ .ended = outcome };
    }

    /// The `format` function of a tool whose `ctx` is a `LuaStages`.
    pub fn format(
        tool: *const tools.Tool,
        ctx: tools.RenderContext,
        arena: Allocator,
        args_json: []const u8,
    ) Allocator.Error!?Presentation.Setting {
        const self, const function = switch (Formatter.of(tool)) {
            .lua => |found| found,
            .native => |native| return native.format(native.tool, ctx, arena, args_json),
            .none => return null,
        };
        var show: FormatShow = .{ .host = self.host, .function = function, .arena = arena, .args_json = args_json };
        var work: Host.Job = undefined;
        work.init(self.host, .render, null);
        defer work.deinit();
        work.rendering = .{ .ctx = ctx };
        self.host.runBody(&work, FormatShow, FormatShow.body, &show) catch {
            if (ctx.partial or work.request.stopped == .interrupted) return null;
            const message = work.request.message() orelse "";
            self.host.showLine(.err, try arena.print("the tool {s} failed in format: {s}", .{ tool.name, message }));
            return null;
        };
        return show.setting;
    }
};

/// The function that formats the calls of a tool.
const Formatter = union(enum) {
    lua: struct { *const LuaStages, c_int },
    native: struct { tool: *const tools.Tool, format: @typeInfo(@FieldType(tools.Tool, "format")).optional.child },
    none,

    fn of(target: *const tools.Tool) Formatter {
        var at: ?*const tools.Tool = target;
        while (at) |tool| {
            const found = LuaStages.of(tool) orelse {
                return if (tool.format) |format| .{ .native = .{ .tool = tool, .format = format } } else .none;
            };
            if (found.format_function) |function| return .{ .lua = .{ found, function } };
            at = found.base;
        }
        return .none;
    }
};

const FormatShow = struct {
    host: *Host,
    function: c_int,
    arena: Allocator,
    args_json: []const u8,
    setting: ?Presentation.Setting = null,

    fn body(vm: *lua.Vm, self: *FormatShow) void {
        lua.pushJsonText(vm.state, self.arena, self.args_json);
        self.setting = callFormat(vm.state, self.host, self.arena, self.function);
    }
};

/// Calls the format `function` with the arguments on top of the stack, and
/// removes them. Null selects the default.
fn callFormat(state: State, host: *Host, arena: Allocator, function: c_int) ?Presentation.Setting {
    const args = c.lua_gettop(state);
    const ctx = host.renderContext();
    _ = c.lua_rawgeti(state, c.LUA_REGISTRYINDEX, function);
    extension.pushBase(state, host, extension.renderBase(ctx), 1);
    c.lua_pushboolean(state, @intFromBool(ctx.partial));
    c.lua_setfield(state, -2, "partial");
    c.lua_pushvalue(state, args);
    c.lua_callk(state, 2, 1, 0, null);
    defer c.lua_settop(state, args - 1);
    if (c.lua_type(state, -1) == c.LUA_TNIL) return null;
    return lua.read(state, lua_result.Setting, arena, -1, .{ .setting = "the result of format" }).setting;
}

const StageCall = struct {
    host: *Host,
    function: c_int,
    arena: Allocator,
    args_json: []const u8,
    state_json: ?[]const u8,
    running: Host.Running,
    stage: staged.Stage = undefined,

    fn start(ctx: *anyopaque, state: State) ?u16 {
        const self: *StageCall = @ptrCast(@alignCast(ctx));
        c.lua_pushlightuserdata(state, self.host);
        c.lua_pushcclosure(state, protected, 1);
        _ = c.lua_rawgeti(state, c.LUA_REGISTRYINDEX, self.function);
        extension.pushBase(state, self.host, self.running.ctx.env.metadata, 2);
        c.lua_pushboolean(state, @intFromBool(self.running.ctx.call.background));
        c.lua_setfield(state, -2, "background");
        self.running.run_id = self.host.next_tool_run_id;
        self.host.next_tool_run_id +%= 1;
        c.lua_pushlightuserdata(state, self.host);
        c.lua_pushinteger(state, @bitCast(self.running.run_id));
        c.lua_pushcclosure(state, yieldUpdate, 2);
        c.lua_setfield(state, -2, "yield");
        lua.pushJsonText(state, self.arena, self.args_json);
        if (self.state_json) |json| lua.pushJsonText(state, self.arena, json) else c.lua_pushnil(state);
        return 4;
    }

    /// Calls its first argument with the others. Returns nil and an error table
    /// when the function raises an error.
    fn protected(state_or_null: ?State) callconv(.c) c_int {
        const state = state_or_null orelse return 0;
        return returned(state, c.lua_pcallk(state, c.lua_gettop(state) - 1, c.LUA_MULTRET, 0, 0, returned), 0);
    }

    fn returned(state_or_null: ?State, status: c_int, _: c.lua_KContext) callconv(.c) c_int {
        const state = state_or_null orelse return 0;
        if (status == c.LUA_OK or status == c.LUA_YIELD) return c.lua_gettop(state);
        if (status == c.LUA_ERRMEM or Host.of(state).vm.stopped != null) return c.lua_error(state);
        if (!lua_result.isError(state, -1)) {
            _ = c.luaL_tolstring(state, -1, null);
            c.lua_createtable(state, 0, 1);
            c.lua_rotate(state, -2, 1);
            c.lua_setfield(state, -2, "content");
        }
        c.lua_pushnil(state);
        c.lua_rotate(state, -2, 1);
        return 2;
    }

    fn finish(ctx: *anyopaque, state: State, results: c_int) void {
        const self: *StageCall = @ptrCast(@alignCast(ctx));
        if (results > 3) lua.raise(state, "execute: expected at most three return values", .{});
        c.lua_settop(state, c.lua_gettop(state) - results + 3);
        const values: staged.Stage.Values = .{
            .result = self.resultAt(state, -3, "the result of execute"),
            .failure = self.resultAt(state, -2, "the error of execute"),
            .state = if (c.lua_type(state, -1) == c.LUA_TNIL)
                null
            else
                lua.read(state, lua.Json, self.arena, -1, .{ .setting = "the state of execute" }).text,
        };
        self.stage = staged.Stage.of(values) catch |err| lua.raise(state, "execute: {s}", .{switch (err) {
            error.NoResult => "return a result, an error, or a state",
            error.ResultWithError => "an error cannot accompany a result",
            error.StateWithError => "an error cannot accompany a state",
        }});
    }

    fn resultAt(self: *const StageCall, state: State, index: c_int, name: []const u8) ?shared_results.Result {
        if (c.lua_type(state, index) == c.LUA_TNIL) return null;
        return lua.read(state, lua_result.Result, self.arena, index, .{ .setting = name }).result;
    }
};

/// The argument of `ctx.yield`.
pub const UpdateFields = struct {
    content: ?lua_result.Content = null,
    details: ?lua_result.Json = null,
    progress: ?Progress = null,

    const Progress = struct {
        change: staged.Update.Progress,

        pub fn fromLua(reader: *lua.Reader, path: *const lua.Path, index: c_int) Progress {
            const state = reader.state;
            if (c.lua_type(state, index) == c.LUA_TBOOLEAN and c.lua_toboolean(state, index) == 0) {
                return .{ .change = .cleared };
            }
            const block = reader.value(lua_ui.Title, path, index).block;
            if (std.mem.findScalar(u8, block.text, '\n') != null) reader.mustBe(path, "one line");
            return .{ .change = .{ .set = block } };
        }
    };

    pub fn update(self: UpdateFields) staged.Update {
        return .{
            .content = if (self.content) |value| value.content else null,
            .details = if (self.details) |value| value.json else null,
            .progress = if (self.progress) |value| value.change else .unchanged,
        };
    }
};

/// `ctx.yield(update)`: passes an update to the receivers of the call, and
/// returns nothing once they have received it.
fn yieldUpdate(state_or_null: ?State) callconv(.c) c_int {
    const state = state_or_null orelse return 0;
    const host = Host.of(state);
    const run_id: u64 = @bitCast(c.lua_tointegerx(state, c.lua_upvalueindex(2), null));
    const running = running: {
        const job = host.job() orelse break :running null;
        const running = job.running orelse break :running null;
        break :running if (running.run_id == run_id) running else null;
    } orelse lua.raise(state, "ctx.yield: tool call is no longer running", .{});
    const run = running.staged orelse lua.raise(state, "ctx.yield: tool call is no longer running", .{});
    const scratch = running.output_scratch orelse
        lua.raise(state, "ctx.yield: tool call is no longer running", .{});
    if (!host.lua_actor.canWait(state)) lua.raise(state, "ctx.yield: cannot wait here", .{});
    if (running.yielding == 0) _ = scratch.reset(.{ .retain_with_limit = 64 * 1024 });
    const arena = scratch.allocator();
    const passing = arena.create(Passing) catch lua.outOfMemory(state);
    passing.* = .{
        .run = run,
        .running = running,
        .arena = arena,
        .update = lua.read(state, UpdateFields, arena, 1, .{ .call = "ctx.yield" }).update(),
        .wait = .{ .ctx = passing, .run = Passing.pass, .cancel_queued = Passing.dropped },
    };
    running.yielding += 1;
    return host.lua_actor.wait(state, &passing.wait, Passing.passed, @intCast(@intFromPtr(passing)));
}

/// An update on its way to the receivers of a call.
const Passing = struct {
    run: *staged.Run,
    running: *Host.Running,
    arena: Allocator,
    update: staged.Update,
    result: staged.Run.Error!void = {},
    wait: LuaActor.Wait,

    fn pass(ctx: *anyopaque, _: Io) void {
        const self: *Passing = @ptrCast(@alignCast(ctx));
        self.result = self.run.yield(self.arena, self.update);
    }

    fn dropped(ctx: *anyopaque) void {
        const self: *Passing = @ptrCast(@alignCast(ctx));
        self.running.yielding -= 1;
    }

    fn passed(state_or_null: ?State, _: c_int, context: c.lua_KContext) callconv(.c) c_int {
        const state = state_or_null orelse return 0;
        const self: *Passing = @ptrFromInt(@as(usize, @intCast(context)));
        self.running.yielding -= 1;
        self.result catch |err| switch (err) {
            error.Ended => lua.raise(state, "interrupted", .{}),
            error.OutOfMemory => lua.outOfMemory(state),
        };
        return 0;
    }
};

const unavailable = "tool is no longer available";

/// `jig.tools.<name>(args, callback?)`: runs every stage. Returns the result,
/// or nil and the error.
pub fn callTool(state: State, target: *const tools.Tool) c_int {
    c.lua_settop(state, 2);
    return Calling.start(state, target, .all);
}

/// `jig.tools.<name>.execute(args, state?, callback?)`: runs one stage. Returns
/// the result, the error, and the next state.
pub fn executeTool(state: State, target_or_null: ?*const tools.Tool) c_int {
    c.lua_settop(state, 3);
    const target = target_or_null orelse {
        const arena = Host.of(state).jobArena();
        return lua_result.pushEnded(state, arena, .of(.{ .text = unavailable, .is_error = true }));
    };
    const arena = Host.of(state).jobArena();
    const from: ?[]const u8 = if (c.lua_type(state, 2) == c.LUA_TNIL)
        null
    else
        lua.read(state, lua.Json, arena, 2, .{ .setting = "the state" }).text;
    c.lua_remove(state, 2);
    return Calling.start(state, target, .{ .one = from });
}

/// `jig.tools.<name>.format(args)`: returns the presentation of a call, or
/// false when the tool hides it.
pub fn formatTool(state: State, target_or_null: ?*const tools.Tool) c_int {
    const target = target_or_null orelse lua.raise(state, unavailable, .{});
    const host = Host.of(state);
    if (host.job() == null) lua.raise(state, "tool calls are not available here", .{});
    const arena = host.jobArena();
    const ctx = host.renderContext();
    c.lua_settop(state, 1);
    const args_json = argumentsAt(state, arena, 1);
    const given: ?Presentation.Setting = switch (Formatter.of(target)) {
        .lua => |found| given: {
            _, const function = found;
            lua.pushJsonText(state, arena, args_json);
            break :given callFormat(state, host, arena, function);
        },
        .native => |native| native.format(native.tool, ctx, arena, args_json) catch lua.outOfMemory(state),
        .none => null,
    };
    const setting = Registry.withCallDefaults(arena, ctx, target, args_json, given) catch lua.outOfMemory(state);
    lua_result.pushSetting(state, arena, setting);
    return 1;
}

fn argumentsAt(state: State, arena: Allocator, index: c_int) []const u8 {
    if (c.lua_type(state, index) <= c.LUA_TNIL) return "{}";
    return lua.read(state, lua.Json, arena, index, .{ .setting = "the arguments" }).text;
}

/// A call of a staged tool from Lua. The stack holds the callback while the
/// call runs.
const Calling = struct {
    host: *Host,
    call: *StagedCall,
    restart: ?*tools.Call.RestartPoint,
    step: ?StagedCall.Step = null,
    reply: shared_results.Result = .{},
    wait: LuaActor.Wait,

    /// Starts a call with the arguments and the callback on the stack.
    fn start(state: State, target: *const tools.Tool, which: watched_calls.Stages) c_int {
        const host = Host.of(state);
        const work = host.job() orelse lua.raise(state, "tool calls are not available here", .{});
        const running = work.calls(state) orelse lua.raise(state, "tool calls are not available here", .{});
        const passes = switch (c.lua_type(state, 2)) {
            c.LUA_TNIL => false,
            c.LUA_TFUNCTION => true,
            else => lua.raise(state, "jig.tools.{s}: the callback must be a function", .{target.name}),
        };
        if (!host.lua_actor.canWait(state)) lua.raise(state, "jig.tools.{s}: cannot wait here", .{target.name});
        const arena = host.jobArena();
        const args_json = argumentsAt(state, arena, 1);
        c.lua_settop(state, 2);
        const self: *Calling = @ptrCast(@alignCast(c.lua_newuserdatauv(state, @sizeOf(Calling), 0)));
        self.* = .{
            .host = host,
            .call = extension.openStaged(state, host, running, target, .{
                .name = target.name,
                .args_json = args_json,
                .passes = passes,
                .stages = which,
                .tool = target,
                .execute = run,
            }),
            .restart = running.ctx.call.restart,
            .wait = .{ .ctx = self, .run = next },
        };
        c.lua_remove(state, 1);
        return self.waitNext(state);
    }

    fn run(request: *const StagedCall.Request, ctx: tools.Context, arena: Allocator) Allocator.Error!tools.Result {
        const target = request.tool orelse return tools.fail(arena, "unknown tool", .{});
        const rt = ctx.runtime orelse return tools.fail(arena, "tool calls are not available here", .{});
        const available = rt.tools orelse return tools.fail(arena, "tool calls are not available here", .{});
        return switch (request.stages) {
            .all => available.registry.callTool(ctx, arena, target, request.args_json),
            .one => |from| available.registry.callStep(ctx, arena, target, request.args_json, from),
        };
    }

    fn waitNext(self: *Calling, state: State) c_int {
        c.lua_settop(state, 2);
        return self.host.lua_actor.wait(state, &self.wait, received, @intCast(@intFromPtr(self)));
    }

    fn next(ctx: *anyopaque, _: Io) void {
        const self: *Calling = @ptrCast(@alignCast(ctx));
        _ = self.call.caller_arena.reset(.{ .retain_with_limit = 64 * 1024 });
        self.step = self.call.next(self.call.caller_arena.allocator(), self.restart) catch null;
    }

    fn received(state_or_null: ?State, _: c_int, context: c.lua_KContext) callconv(.c) c_int {
        const state = state_or_null orelse return 0;
        const self: *Calling = @ptrFromInt(@as(usize, @intCast(context)));
        if (self.host.lua_actor.running) |request| if (request.isCanceledTask()) {
            self.call.cancel();
            self.host.vm.raiseIfStopped(state);
            lua.raise(state, "canceled", .{});
        };
        const step = self.step orelse {
            self.call.cancel();
            lua.outOfMemory(state);
        };
        const arena = self.call.caller_arena.allocator();
        switch (step) {
            .value => |update| {
                c.lua_pushvalue(state, 1);
                lua_result.pushUpdate(state, arena, update);
                const status = c.lua_pcallk(state, 1, 1, 0, context, answered);
                return answered(state, status, context);
            },
            .ended => |result| return lua_result.pushEnded(state, arena, .of(result)),
            .restarting => {
                self.call.cancel();
                lua.raise(state, "restarting", .{});
            },
            .aborted => {
                self.call.cancel();
                lua.raise(state, "interrupted", .{});
            },
        }
    }

    fn answered(state_or_null: ?State, status: c_int, context: c.lua_KContext) callconv(.c) c_int {
        const state = state_or_null orelse return 0;
        const self: *Calling = @ptrFromInt(@as(usize, @intCast(context)));
        if (status != c.LUA_OK and status != c.LUA_YIELD) {
            self.call.cancel();
            return c.lua_error(state);
        }
        if (c.lua_type(state, -1) == c.LUA_TNIL) return self.waitNext(state);
        c.lua_pushcclosure(state, readReply, 0);
        c.lua_rotate(state, -2, 1);
        c.lua_pushlightuserdata(state, self);
        if (c.lua_pcallk(state, 2, 0, 0, 0, null) != c.LUA_OK) {
            self.call.cancel();
            return c.lua_error(state);
        }
        self.call.finish(self.reply) catch {
            self.call.cancel();
            lua.outOfMemory(state);
        };
        return self.waitNext(state);
    }

    fn readReply(state_or_null: ?State) callconv(.c) c_int {
        const state = state_or_null orelse return 0;
        const self: *Calling = @ptrCast(@alignCast(c.lua_touserdata(state, 2)));
        const arena = self.call.caller_arena.allocator();
        const path: lua.Path = .{ .setting = "the callback's result" };
        self.reply = lua.read(state, lua_result.Result, arena, 1, path).result;
        return 0;
    }
};

const testing = std.testing;

/// Runs the function in the Lua global `execute` as a tool, and records what
/// it yields.
const Probe = struct {
    t: extension.TestHost = undefined,
    io: Io,
    abort: Latch = .{},
    /// Ends the call at this update.
    end_at: usize = std.math.maxInt(usize),
    /// Aborts the call at this update.
    abort_at: usize = std.math.maxInt(usize),
    received: std.ArrayList([]const u8) = .empty,

    fn init(self: *Probe, io: Io) !void {
        self.* = .{ .io = io };
        try self.t.init(io, .{});
        errdefer self.t.deinit();
        var work: Host.Job = undefined;
        work.init(self.t.host, .task, null);
        defer work.deinit();
        try self.t.host.runBody(&work, Host, defineStaged, self.t.host);
    }

    /// Defines the Lua function `staged`, which registers a staged tool.
    fn defineStaged(vm: *lua.Vm, host: *Host) void {
        c.lua_pushlightuserdata(vm.state, host);
        c.lua_pushcclosure(vm.state, registerStaged, 1);
        c.lua_setglobal(vm.state, "staged");
    }

    const Fields = struct {
        name: []const u8,
        extends: ?[]const u8 = null,
        icon: ?[]const u8 = null,
        parameters: ?lua.Json = null,
        background: bool = true,
        execute: ?lua.Function = null,
        format: ?lua.Function = null,
    };

    fn registerStaged(state_or_null: ?State) callconv(.c) c_int {
        const state = state_or_null orelse return 0;
        const host = Host.of(state);
        const builder = host.builder orelse lua.raise(state, "no builder", .{});
        const arena = host.kept.allocator();
        const fields = lua.read(state, Fields, arena, 1, .{ .call = "staged" });
        const base = if (fields.extends) |name| host.registered(name) else null;
        const stages = arena.create(LuaStages) catch lua.outOfMemory(state);
        stages.* = .{
            .host = host,
            .base = base,
            .function = if (fields.execute) |function| function.ref else null,
            .format_function = if (fields.format) |function| function.ref else null,
        };
        builder.register(.{
            .name = fields.name,
            .description = "",
            .icon = fields.icon orelse if (base) |tool| tool.icon else null,
            .parameters_json = if (fields.parameters) |given|
                given.text
            else if (base) |tool| tool.parameters_json else "{}",
            .background = fields.background,
            .ctx = stages,
            .stage = LuaStages.execute,
            .format = LuaStages.format,
        }) catch lua.outOfMemory(state);
        return 0;
    }

    fn deinit(self: *Probe) void {
        self.t.deinit();
        self.* = undefined;
    }

    fn receive(ctx: *anyopaque, _: Allocator, update: *staged.Update) Allocator.Error!staged.Receiver.Answer {
        const self: *Probe = @ptrCast(@alignCast(ctx));
        const arena = self.t.arena_state.allocator();
        const index = self.received.items.len;
        try self.received.append(arena, try std.json.Stringify.valueAlloc(arena, .{
            .content = update.content,
            .details = if (update.details) |details| details else protocol.Json{ .text = "\"omitted\"" },
            .progress = switch (update.progress) {
                .unchanged => "unchanged",
                .cleared => "cleared",
                .set => |block| block.text,
            },
        }, .{}));
        if (index == self.abort_at) self.abort.set(self.io);
        if (index == self.end_at) return .{ .end = .{ .success = .{ .content = .{ .text = "enough" } } } };
        return .more;
    }

    /// Runs `source`, and then its global function `execute` as a tool.
    fn run(self: *Probe, source: []const u8) !staged.Completed {
        try self.t.loadClean(source);
        try self.t.loadClean("staged { name = 'probe', execute = execute }");
        return self.call("probe", "{\"n\":2}");
    }

    /// Calls a tool as a caller that receives its updates.
    fn call(self: *Probe, name: []const u8, args_json: []const u8) !staged.Completed {
        self.received.clearRetainingCapacity();
        const receivers = [_]staged.Receiver{.{ .ctx = self, .receive = receive }};
        const made = self.t.builder.registry();
        var ctx = self.t.dir.context();
        ctx.runtime = .{ .tools = .{ .registry = &made } };
        ctx.call.abort = &self.abort;
        ctx.call.receivers = &receivers;
        const result = made.call(ctx, self.t.arena_state.allocator(), name, args_json);
        return staged.Ended.of(result).completed;
    }

    /// Runs `body` as the function of a tool, which must return a result.
    fn check(self: *Probe, comptime body: []const u8) !void {
        const completed = try self.run("function execute(ctx, args, state)\n" ++ body ++ "\nreturn {}\nend");
        if (completed.outcome == .failure) {
            const value = completed.outcome.failure.content orelse return error.TestUnexpectedResult;
            try testing.expectEqualStrings("", value.text);
        }
    }

    fn expectFailure(self: *Probe, expected: []const u8, source: []const u8) !void {
        const completed = try self.run(source);
        const value = completed.outcome.failure.content orelse return error.TestUnexpectedResult;
        if (std.mem.find(u8, value.text, expected) == null) try testing.expectEqualStrings(expected, value.text);
    }
};

fn expectJson(arena: Allocator, expected: []const u8, value: anytype) !void {
    try testing.expectEqualStrings(expected, try std.json.Stringify.valueAlloc(arena, value, .{}));
}

test "a Lua tool yields updates and continues from its state" {
    var seeds = helpers.Sim.seeds();
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        var probe: Probe = undefined;
        try probe.init(try sim.io(0));
        defer probe.deinit();
        const completed = try probe.run(
            \\function execute(ctx, args, state)
            \\  if state == nil then
            \\    assert(select("#", ctx.yield { content = "one", progress = "Searching" }) == 0)
            \\    ctx.yield { details = jig.json.null }
            \\    return { content = "offer" }, nil, { n = args.n + 1 }
            \\  end
            \\  ctx.yield { content = { n = state.n }, details = false, progress = false }
            \\  return { content = "done", details = { 1 }, presentation = false }
            \\end
        );
        const arena = probe.t.arena_state.allocator();
        const expected = [_][]const u8{
            "{\"content\":{\"text\":\"one\"},\"details\":\"omitted\",\"progress\":\"Searching\"}",
            "{\"content\":null,\"details\":null,\"progress\":\"unchanged\"}",
            "{\"content\":{\"json\":{\"n\":3}},\"details\":false,\"progress\":\"cleared\"}",
        };
        try testing.expectEqual(expected.len, probe.received.items.len);
        for (expected, probe.received.items) |want, found| try testing.expectEqualStrings(want, found);
        try expectJson(
            arena,
            "{\"success\":{\"content\":{\"text\":\"done\"},\"details\":[1],\"presentation\":false}}",
            completed.outcome,
        );
        try expectJson(arena, "[{\"text\":\"one\\n{\\\"n\\\":3}\\ndone\"}]", try completed.modelItems(arena));
    }
}

test "a Lua tool fails with an error table or a raised error after its output" {
    var probe: Probe = undefined;
    try probe.init(testing.io);
    defer probe.deinit();
    const arena = probe.t.arena_state.allocator();
    const returned = try probe.run(
        \\function execute(ctx) ctx.yield { content = "half\n" } return nil, { content = { code = 2 }, details = 7 } end
    );
    try expectJson(arena, "{\"failure\":{\"content\":{\"json\":{\"code\":2}},\"details\":7}}", returned.outcome);
    try testing.expectEqualStrings("half\n", returned.yielded.?.text);
    try probe.expectFailure("boom", "function execute(ctx) ctx.yield { content = 'half' } error('boom') end");
    const empty = try probe.run("function execute() return {} end");
    try expectJson(arena, "{\"success\":{}}", empty.outcome);
}

test "a Lua tool must return a result table, an error table, or a state" {
    var probe: Probe = undefined;
    try probe.init(testing.io);
    defer probe.deinit();
    for ([_][2][]const u8{
        .{ "return a result, an error, or a state", "function execute() end" },
        .{ "a result must be a table, not a string", "function execute() return 'text' end" },
        .{ "a result must be a table, not a string", "function execute() return nil, 'text' end" },
        .{ "an error cannot accompany a result", "function execute() return {}, {} end" },
        .{ "an error cannot accompany a state", "function execute() return nil, {}, 1 end" },
        .{ "at most three return values", "function execute() return {}, nil, nil, 1 end" },
        .{ "unknown field progress", "function execute() return { progress = 'a' } end" },
        .{ "unknown field presentation", "function execute(ctx) ctx.yield { presentation = false } return {} end" },
        .{ "one line", "function execute(ctx) ctx.yield { progress = 'a\\nb' } return {} end" },
        .{ "options must be a table", "function execute(ctx) ctx.yield('text') return {} end" },
        .{
            "ctx.yield: cannot wait here",
            \\function execute(ctx)
            \\  table.sort({ 2, 1 }, function() ctx.yield {} return false end)
            \\  return {}
            \\end
        },
    }) |case| try probe.expectFailure(case[0], case[1]);
    _ = try probe.run("function execute(ctx) saved = ctx.yield return {} end");
    try probe.expectFailure("tool call is no longer running", "function execute() saved {} return {} end");
}

test "a Lua tool does not run on after its receiver ends the call" {
    var seeds = helpers.Sim.seeds();
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        var probe: Probe = undefined;
        try probe.init(try sim.io(0));
        defer probe.deinit();
        const source =
            \\function execute(ctx)
            \\  ctx.yield { content = "a" }
            \\  local ok = pcall(ctx.yield, { content = "b" })
            \\  assert(not ok)
            \\  pcall(ctx.yield, { content = "c" })
            \\  return { content = "ignored" }
            \\end
        ;
        probe.end_at = 1;
        const ended = try probe.run(source);
        try testing.expectEqualStrings("enough", ended.outcome.success.content.?.text);
        try testing.expectEqualStrings("ab", ended.yielded.?.text);
        probe.end_at = std.math.maxInt(usize);
        probe.abort_at = 1;
        const aborted = try probe.run(source);
        try testing.expectEqualStrings("interrupted", aborted.outcome.failure.content.?.text);
        try testing.expectEqualStrings("ab", aborted.yielded.?.text);
    }
}

test "tasks of a Lua tool yield whole updates at the same time" {
    var seeds = helpers.Sim.seeds();
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        var probe: Probe = undefined;
        try probe.init(try sim.io(0));
        defer probe.deinit();
        const completed = try probe.run(
            \\function execute(ctx)
            \\  local tasks = {}
            \\  for i = 1, 8 do
            \\    tasks[i] = function()
            \\      for _ = 1, 3 do ctx.yield { content = ("%d"):format(i):rep(50) .. "\n" } end
            \\    end
            \\  end
            \\  local _, errors = ctx.async.all(table.unpack(tasks))
            \\  for i = 1, 8 do assert(not errors[i], errors[i]) end
            \\  return {}
            \\end
        );
        try expectJson(probe.t.arena_state.allocator(), "{\"success\":{}}", completed.outcome);
        try testing.expectEqual(24, probe.received.items.len);
        var lines = std.mem.splitScalar(u8, completed.yielded.?.text, '\n');
        var count: usize = 0;
        while (lines.next()) |line| if (line.len > 0) {
            count += 1;
            try testing.expectEqual(50, line.len);
            try testing.expectEqual(50, std.mem.countScalar(u8, line, line[0]));
        };
        try testing.expectEqual(24, count);
    }
}

test "a captured tool runs through two wrappers that change and forward its updates" {
    var seeds = helpers.Sim.seeds();
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        var probe: Probe = undefined;
        try probe.init(try sim.io(0));
        defer probe.deinit();
        try probe.t.loadClean(
            \\staged { name = "ns__base", execute = function(ctx, args, state)
            \\  if state == nil then
            \\    ctx.yield { content = args.text, details = { step = 1 }, progress = "Working" }
            \\    return { content = "offer" }, nil, { n = 1 }
            \\  end
            \\  ctx.yield { progress = { "99%", { bold = true } } }
            \\  return { content = "done" .. state.n, details = false }
            \\end }
            \\local first = jig.tools.ns.base
            \\staged { name = "ns__base", execute = function(ctx, args, state)
            \\  local result, err, nextstate = first.execute({ text = args.text .. "!" }, state, ctx.yield)
            \\  assert(err == nil and result.content == (nextstate and "offer" or "done1"))
            \\  return result, err, nextstate
            \\end }
            \\local second = jig.tools.ns.base
            \\staged { name = "ns__base", execute = function(ctx, args, state)
            \\  return second.execute(args, state, function(update)
            \\    if update.content then update.content = update.content:upper() end
            \\    return ctx.yield(update)
            \\  end)
            \\end }
            \\staged { name = "fresh", execute = function() return jig.tools.ns.base({ text = "x" }) end }
        );
        const completed = try probe.call("ns__base", "{\"text\":\"hi\"}");
        const arena = probe.t.arena_state.allocator();
        try testing.expectEqual(2, probe.received.items.len);
        try testing.expectEqualStrings(
            "{\"content\":{\"text\":\"HI!\"},\"details\":{\"step\":1},\"progress\":\"Working\"}",
            probe.received.items[0],
        );
        try testing.expectEqualStrings(
            "{\"content\":null,\"details\":\"omitted\",\"progress\":\"99%\"}",
            probe.received.items[1],
        );
        try expectJson(
            arena,
            "{\"success\":{\"content\":{\"text\":\"done1\"},\"details\":false}}",
            completed.outcome,
        );
        try testing.expectEqualStrings("HI!", completed.yielded.?.text);

        const fresh = try probe.call("fresh", "{}");
        try testing.expectEqual(0, probe.received.items.len);
        try testing.expectEqual(null, fresh.yielded);
        try testing.expectEqualStrings("done1", fresh.outcome.success.content.?.text);
    }
}

test "a callback suspends, and its result ends the call" {
    var seeds = helpers.Sim.seeds();
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        var probe: Probe = undefined;
        try probe.init(try sim.io(0));
        defer probe.deinit();
        const FakeModel = struct {
            fn chat(_: *anyopaque, _: Allocator, _: provider.ChatRequest) provider.ChatOutcome {
                return .{ .ok = .{ .text = "reply", .thinking = "", .finish = .stop, .model = "m", .usage = .{} } };
            }
        };
        probe.t.host.core.chat = FakeModel.chat;
        try probe.t.loadClean(
            \\count = 0
            \\staged { name = "counter", execute = function(ctx)
            \\  for i = 1, 100 do count = i ctx.yield { content = { n = i }, details = i } end
            \\  return { content = "counted" }
            \\end }
            \\staged { name = "echo", execute = function(_, args) return { content = args } end }
        );
        try probe.check(
            \\local seen = {}
            \\local result, err, rest = jig.tools.counter({}, function(update)
            \\  jig.time.sleep(0.001)
            \\  local reply = assert(jig.models.text { model = "fake/m", prompt = "hi" })
            \\  local sent, why = ctx.post { content = "note" }
            \\  assert(sent == nil and why:find("no agent"), why)
            \\  seen[#seen + 1] = jig.tools.echo({ n = update.content.n }).content.n
            \\  ctx.yield(update)
            \\  if update.details == 3 then return { content = reply.text, details = { #seen } } end
            \\end)
            \\assert(err == nil and rest == nil and result.content == "reply")
            \\assert(result.details[1] == 3 and count == 3)
        );
        try testing.expectEqual(3, probe.received.items.len);
        try probe.check("assert(jig.tools.counter().content == 'counted' and count == 100)");
        try probe.check(
            \\local ok, message = pcall(jig.tools.counter, {}, function() error("broken", 0) end)
            \\assert(not ok and message == "broken")
            \\ok, message = pcall(jig.tools.counter, {}, function() return "text" end)
            \\assert(not ok and message:find("the callback's result: a result must be a table"), message)
            \\ok, message = pcall(jig.tools.counter, {}, function() return { progress = "a" } end)
            \\assert(not ok and message:find("unknown field progress"), message)
            \\ok, message = pcall(jig.tools.counter, {}, 7)
            \\assert(not ok and message:find("callback must be a function"), message)
            \\ok, message = pcall(table.sort, { 2, 1 }, function() jig.tools.counter() return false end)
            \\assert(not ok and message:find("cannot wait here"), message)
        );
    }
}

const NativeTool = struct {
    fn fail(
        _: *const tools.Tool,
        run: *staged.Run,
        _: tools.Context,
        arena: Allocator,
        _: []const u8,
        _: ?[]const u8,
    ) staged.Run.Error!staged.Stage {
        try run.yield(arena, .{ .content = .{ .text = "partial" } });
        return .{ .ended = .{ .failure = .{
            .content = .{ .text = "line one\nline two" },
            .details = .{ .text = "{\"code\":2}" },
        } } };
    }

    /// Yields, then waits until the call is aborted.
    fn wait(
        tool: *const tools.Tool,
        run: *staged.Run,
        ctx: tools.Context,
        arena: Allocator,
        _: []const u8,
        _: ?[]const u8,
    ) staged.Run.Error!staged.Stage {
        // lint-ignore: J011 -- the test sets the context of the tool
        const aborted: *std.atomic.Value(u32) = @ptrCast(@alignCast(tool.ctx.?));
        try run.yield(arena, .{ .content = .{ .text = "waiting" } });
        var wake: Io.Event = .unset;
        var listener: Latch.Listener = .{ .event = &wake };
        ctx.call.abort.listen(ctx.env.io, &listener);
        defer ctx.call.abort.unlisten(ctx.env.io, &listener);
        wake.waitUncancelable(ctx.env.io);
        _ = aborted.fetchAdd(1, .monotonic);
        return .{ .ended = staged.failure("aborted") };
    }
};

test "wrappers keep the error table of a Lua or native tool" {
    var probe: Probe = undefined;
    try probe.init(testing.io);
    defer probe.deinit();
    const arena = probe.t.arena_state.allocator();
    try probe.t.builder.register(.{
        .name = "native",
        .description = "",
        .parameters_json = "{}",
        .stage = NativeTool.fail,
    });
    try probe.t.loadClean(
        \\staged { name = "scripted", execute = function(ctx)
        \\  ctx.yield { content = "partial" }
        \\  return nil, { content = "line one\nline two", details = { code = 2 } }
        \\end }
    );
    inline for (.{ "native", "scripted" }) |name| {
        try probe.check("local original = jig.tools." ++ name ++ "\n" ++
            \\for _, call in ipairs { original, original.execute } do
            \\  local result, err, rest = call({})
            \\  assert(result == nil and rest == nil and err.details.code == 2)
            \\  assert(err.content == "line one\nline two" and tostring(err) == err.content)
            \\  assert("failed: " .. err == "failed: line one\nline two")
            \\  local ok, raised = pcall(function() return assert(call({})) end)
            \\  assert(not ok and raised.details.code == 2, raised)
            \\end
        );
        const returned = try probe.run("function execute() return jig.tools." ++ name ++ "() end");
        try expectJson(
            arena,
            "{\"failure\":{\"content\":{\"text\":\"line one\\nline two\"},\"details\":{\"code\":2}}}",
            returned.outcome,
        );
        const raised = try probe.run("function execute() assert(jig.tools." ++ name ++ "()) end");
        try expectJson(
            arena,
            "{\"failure\":{\"content\":{\"text\":\"line one\\nline two\"},\"details\":{\"code\":2}}}",
            raised.outcome,
        );
    }
}

test "a call format replaces only the fields that it returns" {
    var probe: Probe = undefined;
    try probe.init(testing.io);
    defer probe.deinit();
    const arena = probe.t.arena_state.allocator();
    const schema = "parameters = { properties = { code = { type = 'string', contentMediaType = 'text/x-lua' } } }";
    try probe.t.loadClean(
        "staged { name = 'plain', icon = 'gear', " ++ schema ++ ", execute = function() return {} end }",
    );
    try probe.t.loadClean(
        \\staged { name = "none", extends = "plain", format = function() end }
        \\staged { name = "hidden", extends = "plain", format = function() return false end }
        \\staged { name = "short", extends = "plain", format = function(_, args) return { summary = args.code } end }
        \\local short = jig.tools.short
        \\staged { name = "short", extends = "short", format = function(_, args)
        \\  local shown = short.format(args)
        \\  shown.summary = "<" .. shown.summary .. ">"
        \\  return shown
        \\end }
        \\staged { name = "inherits", extends = "short" }
        \\staged { name = "runs", extends = "plain", format = function() return jig.tools.plain({}) end }
    );
    try probe.check(
        \\local args = { code = "print(1)" }
        \\local plain = jig.tools.plain.format(args)
        \\assert(plain.icon == "gear" and plain.summary == "print(1)", plain.summary)
        \\local function body(shown) return jig.json.encode(shown.body) end
        \\assert(#plain.body == 1 and body(plain):find("text/x%-lua"), body(plain))
        \\local none = jig.tools.none.format(args)
        \\assert(none.summary == plain.summary and body(none) == body(plain))
        \\assert(jig.tools.hidden.format(args) == false)
        \\local short = jig.tools.short.format(args)
        \\assert(short.summary == "<print(1)>" and body(short) == body(plain) and short.icon == "gear")
        \\assert(jig.tools.inherits.format(args).summary == "<print(1)>")
        \\assert(jig.tools.plain.format().summary == "{}")
        \\local ok, message = pcall(jig.tools.runs.format, {})
        \\assert(not ok and message:find("cannot wait here"), message)
    );
    const made = probe.t.builder.registry();
    const short = made.find("short") orelse return error.TestUnexpectedResult;
    const shown = try Registry.formatCall(arena, .{}, short, "{\"code\":\"x\"}");
    try testing.expectEqualStrings("<x>", shown.shown.summary.?.text);
    try testing.expectEqual(1, shown.shown.body.?.len);
    const hidden = made.find("hidden") orelse return error.TestUnexpectedResult;
    try testing.expectEqual(.hidden, std.meta.activeTag(try Registry.formatCall(arena, .{}, hidden, "{}")));
    const runs = made.find("runs") orelse return error.TestUnexpectedResult;
    const fallback = try Registry.formatCall(arena, .{}, runs, "{\"a\":1}");
    try testing.expectEqualStrings("{\"a\":1}", fallback.shown.summary.?.text);
    try testing.expect(std.mem.find(u8, probe.t.lastNotice(), "failed in format") != null);
}

test "a hook calls a staged tool, and startup code cannot" {
    var probe: Probe = undefined;
    try probe.init(testing.io);
    defer probe.deinit();
    try probe.t.loadClean(
        \\staged { name = "helper", execute = function(ctx, args)
        \\  ctx.yield { content = args.text }
        \\  return { content = ctx.cwd }
        \\end }
        \\local ok, message = pcall(jig.tools.helper, { text = "a" })
        \\assert(not ok and message:find("not available here"), message)
        \\calls = 0
        \\jig.on("tool_call", function(ctx, call)
        \\  calls = calls + 1
        \\  local text
        \\  local result = jig.tools.helper({ text = call.name }, function(update) text = update.content end)
        \\  assert(text == "target" and result.content == ctx.cwd)
        \\end)
        \\staged { name = "target", execute = function() return { content = tostring(calls) } end }
    );
    const made = probe.t.builder.registry();
    probe.t.host.tool_registry = &made;
    defer probe.t.host.tool_registry = null;
    probe.t.dir.metadata.agent_id = "s";
    const completed = try probe.call("target", "{}");
    try testing.expectEqualStrings("1", completed.outcome.success.content.?.text);
}

test "a canceled caller aborts the staged calls that it waits for" {
    var seeds = helpers.Sim.seeds();
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        var probe: Probe = undefined;
        try probe.init(try sim.io(0));
        defer probe.deinit();
        var aborted: std.atomic.Value(u32) = .init(0);
        try probe.t.builder.register(.{
            .name = "slow",
            .description = "",
            .parameters_json = "{}",
            .ctx = &aborted,
            .stage = NativeTool.wait,
        });
        try probe.check(
            \\for _, callback in ipairs { function() end, function() jig.time.sleep(100) end } do
            \\  local ok, why = ctx.async.timeout(0.05, function() return jig.tools.slow({}, callback) end)
            \\  assert(ok == false and why == "timeout", why)
            \\end
        );
        try testing.expect(aborted.load(.monotonic) >= 1);
        const before = aborted.load(.monotonic);
        probe.abort_at = 0;
        const completed = try probe.run("function execute(ctx) return jig.tools.slow({}, ctx.yield) end");
        try testing.expectEqualStrings("interrupted", completed.outcome.failure.content.?.text);
        try testing.expect(aborted.load(.monotonic) <= before + 1);
    }
}

test "a raised error that is not an error table reads as its text" {
    var probe: Probe = undefined;
    try probe.init(testing.io);
    defer probe.deinit();
    try probe.expectFailure("one\ntwo", "function execute() error('one\\ntwo', 0) end");
    try probe.expectFailure("init.lua:1: broken", "function execute() error('broken') end");
    try probe.expectFailure("42", "function execute() error(42) end");
    try probe.expectFailure(
        "custom",
        "function execute() error(setmetatable({}, { __tostring = function() return 'custom' end })) end",
    );
    try probe.expectFailure(
        "init.lua:1: late",
        "function execute(ctx) ctx.yield { content = 'a' } error('late') end",
    );
}

test "a call does not show the progress of the staged tools that it calls" {
    const Shown = struct {
        fn set(ctx: *anyopaque, _: []const u8, _: []const u8, _: []const u8, _: []const u8) void {
            const count: *std.atomic.Value(u32) = @ptrCast(@alignCast(ctx));
            _ = count.fetchAdd(1, .monotonic);
        }
    };
    var probe: Probe = undefined;
    try probe.init(testing.io);
    defer probe.deinit();
    var shown: std.atomic.Value(u32) = .init(0);
    try probe.t.loadClean(
        \\staged { name = "inner", execute = function(ctx) ctx.yield { progress = "inner" } return {} end }
        \\staged { name = "outer", execute = function(ctx)
        \\  jig.tools.inner()
        \\  jig.tools.inner({}, ctx.yield)
        \\  return {}
        \\end }
    );
    const made = probe.t.builder.registry();
    var ctx = probe.t.dir.context();
    ctx.runtime = .{ .tools = .{ .registry = &made } };
    ctx.call.progress = .{ .ctx = &shown, .set = Shown.set };
    const result = made.call(ctx, probe.t.arena_state.allocator(), "outer", "{}");
    try testing.expect(!result.is_error);
    try testing.expectEqual(1, shown.load(.monotonic));
}

test "staged hooks edit updates before delivery and change the final result once" {
    var probe: Probe = undefined;
    try probe.init(testing.io);
    defer probe.deinit();
    try probe.t.loadClean(
        \\staged { name = "inner", execute = function(ctx)
        \\  ctx.yield { content = "inside" }
        \\  return { content = "wrong" }
        \\end }
        \\staged { name = "sample", execute = function(ctx)
        \\  ctx.yield { progress = "pending" }
        \\  ctx.yield { content = "original", details = 3, progress = "skip" }
        \\  return { content = "done", presentation = false }
        \\end }
        \\jig.on("tool_call", function(_, call) assert(call.name == "sample") end)
        \\jig.on("tool_yield", function(_, event)
        \\  assert(event.call.name == "sample")
        \\  local r = event.result
        \\  if r.progress == "pending" then r.progress = "busy" return end
        \\  local nested = assert(jig.tools.inner({}, function(u) return { content = u.content } end))
        \\  r.content, r.details, r.progress = nested.content, false, nil
        \\end)
        \\jig.on("tool_yield", function(_, event)
        \\  local r = event.result
        \\  if r.content then r.content = r.content .. "!" end
        \\end)
        \\jig.on("tool_result", function(_, event)
        \\  assert(event.call.name == "sample" and not event.is_error)
        \\  event.is_error = true
        \\  event.result.content = event.result.content .. ":" .. event.call.origin
        \\  event.result.details = jig.json.null
        \\  event.result.presentation = { summary = "summary" }
        \\end)
    );
    const reg = probe.t.builder.registry();
    probe.t.host.tool_registry = &reg;
    defer probe.t.host.tool_registry = null;
    probe.t.dir.metadata.agent_id = "s";
    const arena = probe.t.arena_state.allocator();
    var ctx = probe.t.dir.context();
    ctx.runtime = .{ .tools = .{ .registry = &reg, .policy = .{ .deny = &.{"inner"} } } };
    ctx.call.receivers = &.{.{ .ctx = &probe, .receive = Probe.receive }};
    const model = @import("../tools/registry.zig").callAsModel(&reg, ctx, arena, "sample", "{}");
    try testing.expectEqualStrings("inside!done:model", model.text);
    try testing.expect(model.is_error);
    try testing.expectEqualStrings(
        "{\"content\":null,\"details\":\"omitted\",\"progress\":\"busy\"}",
        probe.received.items[0],
    );
    try testing.expectEqualStrings(
        "{\"content\":{\"text\":\"inside!\"},\"details\":false,\"progress\":\"unchanged\"}",
        probe.received.items[1],
    );
    const result = model.ended.?.completed.outcome.failure;
    try testing.expectEqualStrings("summary", result.presentation.?.shown.summary.?.text);
    try testing.expect(result.details != null);
    const Journal = @import("../session/Journal.zig");
    var journal: Journal = undefined;
    try journal.createMemory(testing.allocator, testing.io, "/work");
    defer journal.close();
    _ = try journal.toolResultRecord(&.{
        .call_id = "sample",
        .is_error = model.is_error,
        .yielded = model.ended.?.completed.yielded,
        .result = result,
        .time = 1,
    });
    const file = try Journal.read(arena, try journal.snapshot(arena));
    const stored = file.path[0].tool_result;
    const replay = try Journal.projectToolResultForModel(arena, null, &stored);
    try testing.expectEqualStrings(model.text, replay.text);
    try testing.expectEqualDeep(result, stored.result.?);
    ctx.call.script = true;
    probe.end_at = 2;
    const script = reg.call(ctx, arena, "sample", "{}");
    try testing.expectEqualStrings("enough:script", script.ended.?.completed.outcome.failure.content.?.text);
}

test "staged hooks withhold failed edits without reentering hooks" {
    for ([_][]const u8{ "tool_yield", "tool_result" }) |event| {
        var probe: Probe = undefined;
        try probe.init(testing.io);
        defer probe.deinit();
        const arena = probe.t.arena_state.allocator();
        try probe.t.loadClean(
            \\staged { name = "sample", execute = function(ctx)
            \\  ctx.yield { content = "keep" }
            \\  ctx.yield { content = "secret" }
            \\  return { content = "secret" }
            \\end }
            \\jig.on("tool_result", function(_, e) assert(e.result.content == "secret") end)
        );
        const hook = "jig.on('{s}', function(_, e) if e.result.content == 'secret' then error('secret') end end)";
        try probe.t.loadClean(try arena.print(hook, .{event}));
        const reg = probe.t.builder.registry();
        var ctx = probe.t.dir.context();
        ctx.call.receivers = &.{.{ .ctx = &probe, .receive = Probe.receive }};
        const result = @import("../tools/registry.zig").callAsModel(&reg, ctx, arena, "sample", "{}");
        try testing.expect(result.is_error);
        const failed_yield = std.mem.eql(u8, event, "tool_yield");
        try testing.expectEqual(@as(usize, if (failed_yield) 1 else 2), probe.received.items.len);
        try testing.expectStringStartsWith(result.text, if (failed_yield) "keep" else "keepsecret");
        try testing.expect(std.mem.find(u8, result.text, event) != null);
        try testing.expect(std.mem.find(u8, result.text, "secretsecret") == null);
    }
}

test "staged hooks edit script callbacks and their early results" {
    var probe: Probe = undefined;
    try probe.init(testing.io);
    defer probe.deinit();
    try probe.t.loadClean(
        \\staged { name = "step", execute = function(ctx, args)
        \\  ctx.yield { content = "first" }
        \\  if args.kind == "json" then return nil, { content = { n = 1 } } end
        \\  if args.kind == "image" then return nil, { content = jig.content.image("\137PNG\r\n\26\n") } end
        \\  return nil, { content = "no luck" }
        \\end }
        \\local calls = 0
        \\jig.on("tool_yield", function(_, e)
        \\  assert(e.call.origin == "script")
        \\  if e.call.args.reject then error("secret") end
        \\  e.result.content = "edited"
        \\end)
        \\jig.on("tool_result", function(_, e)
        \\  if e.call.origin ~= "script" then return end
        \\  calls = calls + 1
        \\  e.result.details = calls
        \\  if e.is_error and type(e.result.content) == "string" then
        \\    e.result.content = e.result.content .. " (hint)"
        \\  end
        \\end)
    );
    const reg = probe.t.builder.registry();
    const arena = probe.t.dir.arena();
    var ctx = probe.t.dir.context();
    ctx.runtime = .{ .tools = .{ .registry = &reg } };
    const script =
        \\local step = jig.tools.step
        \\local seen = false
        \\local result, failure = step({reject=true}, function() seen = true end)
        \\assert(not seen and not result and failure.content:find("tool_yield") and not failure.details)
        \\local first = assert(step({}, function(u) return { content = u.content } end))
        \\assert(first.content == "edited" and first.details == 1)
        \\local _, err = step({})
        \\assert(tostring(err) == "no luck (hint)" and err.details == 2)
        \\local _, json = step({kind="json"})
        \\assert(json.content.n == 1)
        \\local _, image = step({kind="image"})
        \\assert(image.content.kind == "image")
        \\return "ok"
    ;
    const args = try std.json.Stringify.valueAlloc(arena, .{ .script = script }, .{});
    const out = reg.call(ctx, arena, "lua", args);
    try testing.expectEqualStrings("ok", out.text);
    try testing.expect(!out.is_error);
}

test "staged hooks separate yielded JSON from replacement text" {
    var probe: Probe = undefined;
    try probe.init(testing.io);
    defer probe.deinit();
    try probe.t.loadClean(
        \\staged { name = "sample", execute = function(ctx)
        \\  ctx.yield { content = 42 }
        \\  return {}
        \\end }
        \\jig.on("tool_result", function(_, e) e.result.content = "done" end)
    );
    const reg = probe.t.builder.registry();
    const ctx = probe.t.dir.context();
    const out = @import("../tools/registry.zig").callAsModel(&reg, ctx, probe.t.dir.arena(), "sample", "{}");
    try testing.expectEqualStrings("42\ndone", out.text);
}

test "staged hooks reject final fields on a yield" {
    for ([_][]const u8{ "e.is_error = true", "e.result.presentation = false" }) |edit| {
        var probe: Probe = undefined;
        try probe.init(testing.io);
        defer probe.deinit();
        const arena = probe.t.dir.arena();
        try probe.t.loadClean(
            \\staged { name = "sample", execute = function(ctx)
            \\  ctx.yield { content = "secret" }
            \\  return {}
            \\end }
        );
        try probe.t.loadClean(try arena.print("jig.on('tool_yield', function(_, e) {s} end)", .{edit}));
        const reg = probe.t.builder.registry();
        const ctx = probe.t.dir.context();
        const out = @import("../tools/registry.zig").callAsModel(&reg, ctx, arena, "sample", "{}");
        try testing.expect(out.is_error);
        try testing.expect(std.mem.find(u8, out.text, "secret") == null);
    }
}

test "staged hooks use the same call ID for a child agent" {
    var probe: Probe = undefined;
    try probe.init(testing.io);
    defer probe.deinit();
    try probe.t.loadClean(
        \\staged { name = "sample", execute = function(ctx)
        \\  ctx.yield { content = "a" }
        \\  return { content = "b" }
        \\end }
        \\local id
        \\jig.on("tool_call", function(_, call) id = call.id end)
        \\jig.on("tool_yield", function(_, e) assert(e.call.id == id) end)
        \\jig.on("tool_result", function(_, e) assert(e.call.id == id and id == "raw") end)
    );
    const reg = probe.t.builder.registry();
    const arena = probe.t.dir.arena();
    var ctx = probe.t.dir.context();
    ctx.call.call_id = "child/raw";
    const call: HookCall = .{ .name = "sample", .origin = .model, .id = "raw", .args_json = "{}" };
    try testing.expect(reg.checkCall(null, arena, call) == null);
    const ran = reg.execute(ctx, arena, call, reg.find(call.name));
    const result = reg.changeResult(null, arena, call, ran);
    try testing.expectEqualStrings("ab", result.text);
}

test "staged hooks receive refusals as results" {
    var probe: Probe = undefined;
    try probe.init(testing.io);
    defer probe.deinit();
    try probe.t.loadClean(
        \\staged { name = "sample", execute = function() error("unexpected") end }
        \\jig.on("tool_result", function(_, e) e.result.content = "edited " .. e.result.content end)
    );
    const reg = probe.t.builder.registry();
    const ctx = probe.t.dir.context();
    for ([_][]const u8{ "{\"background\":true}", "{\"background\":1}" }) |args| {
        const out = @import("../tools/registry.zig").callAsModel(&reg, ctx, probe.t.dir.arena(), "sample", args);
        try testing.expect(out.is_error);
        try testing.expectStringStartsWith(out.text, "edited ");
        try testing.expect(std.mem.find(u8, out.text, "background") != null);
    }
    var empty: std.heap.FixedBufferAllocator = .init(&.{});
    const call: HookCall = .{ .name = "sample", .origin = .model, .args_json = "{}" };
    const oom = reg.execute(ctx, empty.allocator(), call, reg.find("sample"));
    try testing.expect(oom.ended != null and oom.is_error);
}

test "staged hooks preserve large JSON numbers" {
    var probe: Probe = undefined;
    try probe.init(testing.io);
    defer probe.deinit();
    try probe.t.loadClean(
        \\staged { name = "sample", execute = function(ctx)
        \\  local r = { content = {n = 1e20}, details = {n = 1e20} }
        \\  ctx.yield(r)
        \\  return r
        \\end }
        \\jig.on("tool_yield", function() end)
        \\jig.on("tool_result", function() end)
    );
    const reg = probe.t.builder.registry();
    var ctx = probe.t.dir.context();
    ctx.call.receivers = &.{.{ .ctx = &probe, .receive = Probe.receive }};
    const out = @import("../tools/registry.zig").callAsModel(&reg, ctx, probe.t.dir.arena(), "sample", "{}");
    const number = "{\"n\":100000000000000000000}";
    try testing.expectEqualStrings(number ++ "\n" ++ number, out.text);
    try testing.expectEqualStrings(number, out.ended.?.completed.outcome.success.details.?.text);
    try testing.expect(std.mem.find(u8, probe.received.items[0], "\"details\":" ++ number) != null);
}

test "staged hooks stop an interrupted yield without a hook failure" {
    const Interrupt = struct {
        fn edit(_: ?*anyopaque, _: Allocator, _: HookCall, _: *staged.Update) anyerror!void {
            return error.Interrupted;
        }
    };
    var probe: Probe = undefined;
    try probe.init(testing.io);
    defer probe.deinit();
    try probe.t.loadClean(
        \\staged { name = "sample", execute = function(ctx)
        \\  ctx.yield { content = "secret" }
        \\  return {}
        \\end }
    );
    var reg = probe.t.builder.registry();
    reg.hooks = &.{.{ .name = "interrupt", .tool_yield = Interrupt.edit }};
    var ctx = probe.t.dir.context();
    ctx.call.receivers = &.{.{ .ctx = &probe, .receive = Probe.receive }};
    const out = @import("../tools/registry.zig").callAsModel(&reg, ctx, probe.t.dir.arena(), "sample", "{}");
    try testing.expect(out.is_error);
    try testing.expectEqualStrings("interrupted", out.text);
    try testing.expectEqual(0, probe.received.items.len);
}

test "staged hooks skip Lua conversion of yields with only a result hook" {
    const Native = struct {
        fn execute(
            _: *const tools.Tool,
            run: *staged.Run,
            _: tools.Context,
            arena: Allocator,
            _: []const u8,
            _: ?[]const u8,
        ) staged.Run.Error!staged.Stage {
            try run.yield(arena, .{ .content = .{ .image = .{ .media_type = "image/png", .data = "invalid" } } });
            return .{ .ended = .{ .success = .{} } };
        }
    };
    var probe: Probe = undefined;
    try probe.init(testing.io);
    defer probe.deinit();
    try probe.t.builder.register(.{
        .name = "sample",
        .description = "",
        .parameters_json = "{}",
        .stage = Native.execute,
    });
    try probe.t.loadClean(
        \\jig.on("tool_result", function(_, e) e.result.content = "done" end)
    );
    const reg = probe.t.builder.registry();
    const ctx = probe.t.dir.context();
    const out = @import("../tools/registry.zig").callAsModel(&reg, ctx, probe.t.dir.arena(), "sample", "{}");
    try testing.expectEqualStrings("done", out.text);
    try testing.expectEqualStrings("invalid", out.images[0].data);
}

test "staged jobs preserve a wrapped offer and complete under a separate call ID" {
    var probe: Probe = undefined;
    try probe.init(testing.io);
    defer probe.deinit();
    try probe.t.loadClean(
        \\local ids = {}
        \\jig.on("tool_result", function(_, e)
        \\  if e.call.name ~= "watch" then return end
        \\  assert(not ids[e.call.id])
        \\  ids[e.call.id] = true
        \\  e.result.details = { id = e.call.id, value = e.result.details }
        \\end)
        \\staged { name = "watch", execute = function(ctx, args, state)
        \\  if not state then
        \\    if args.fail then assert(ctx.background) end
        \\    ctx.yield { content = "once" }
        \\    if args.silent then return nil, nil, 1 end
        \\    if args.empty then return {}, nil, 1 end
        \\    return { content = "ready", details = 3, presentation = false }, nil, 1
        \\  end
        \\  assert(state == 1)
        \\  if args.silent then assert(not ctx.background) end
        \\  ctx.yield { content = "later" }
        \\  if args.fail then return nil, { content = "failed" } end
        \\  return { content = "done", details = false }
        \\end }
        \\local original = jig.tools.watch
        \\staged { name = "watch", execute = function(ctx, args, state)
        \\  return original.execute(args, state, ctx.yield)
        \\end }
        \\staged { name = "extension", execute = function(ctx, args)
        \\  local result = assert(jig.tools.watch({background = true}))
        \\  assert(not result.job and result.content == "done" and result.details == false)
        \\  return result
        \\end }
    );
    const reg = probe.t.builder.registry();
    var jobs: tools.Jobs = .init(testing.allocator, testing.io);
    defer jobs.deinit();
    var ctx = probe.t.dir.context();
    ctx.runtime = .{ .tools = .{ .registry = &reg }, .direct_jobs = &jobs };
    const arena = probe.t.dir.arena();
    const call = @import("../tools/registry.zig").callAsModel;
    ctx.call.call_id = "outer";
    const started = call(&reg, ctx, arena, "watch", "{}");
    try testing.expectEqualStrings("onceready\n{\"job\":1}", started.text);
    const offer = staged.Ended.of(started).completed.outcome.success;
    try testing.expectEqual(1, offer.job);
    const Details = struct { id: []const u8, value: i32 };
    const details = try std.json.parseFromSliceLeaky(Details, arena, offer.details.?.text, .{});
    try testing.expectEqualStrings("outer", details.id);
    try testing.expectEqual(3, details.value);
    try testing.expect(offer.presentation.? == .hidden);
    const waited = (try jobs.wait(arena, "", 1, 5000, ctx.call.abort, null)).?;
    try testing.expect(!waited.timed_out);
    const final = waited.report.completed.?.outcome.success;
    try testing.expectEqualStrings("done", final.content.?.text);
    try testing.expect(std.mem.find(u8, final.details.?.text, "job-1") != null);
    const waited_again = probe.t.dir.registry.call(ctx, arena, "job__wait", "{\"id\":1}");
    try testing.expectEqualDeep(final, staged.Ended.of(waited_again).completed.outcome.success);
    const unread = (try jobs.read(arena, "", 1)).?;
    try testing.expect(std.mem.find(u8, unread.text, "later") != null);
    const done = (try jobs.inspect(arena, "", 1)).?;
    try testing.expectEqual(.completed, done.summary.status);
    try testing.expectEqualStrings("later\ndone", done.output);
    ctx.call.call_id = "forced";
    const forced = call(&reg, ctx, arena, "watch", "{\"background\":true,\"fail\":true}");
    try testing.expectEqual(2, staged.Ended.of(forced).completed.outcome.success.job);
    const failed = (try jobs.wait(arena, "", 2, 5000, ctx.call.abort, null)).?;
    const problem = failed.report.completed.?.outcome.failure;
    try testing.expectEqualStrings("failed", problem.content.?.text);
    try testing.expect(std.mem.find(u8, problem.details.?.text, "forced/job-2") != null);
    try testing.expectEqual(.failed, (try jobs.inspect(arena, "", 2)).?.summary.status);
    ctx.call.call_id = "inline";
    const inline_result = call(&reg, ctx, arena, "watch", "{\"background\":false}");
    try testing.expectEqualStrings("oncelaterdone", inline_result.text);
    ctx.call.call_id = "empty";
    const empty = call(&reg, ctx, arena, "watch", "{\"empty\":true}");
    try testing.expectEqual(3, staged.Ended.of(empty).completed.outcome.success.job);
    try testing.expectEqualStrings("once\n{\"job\":3}", empty.text);
    ctx.call.call_id = "silent";
    const silent = call(&reg, ctx, arena, "watch", "{\"silent\":true}");
    try testing.expectEqualStrings("oncelaterdone", silent.text);
    ctx.call.call_id = "trusted";
    const trusted = call(&reg, ctx, arena, "extension", "{}");
    try testing.expectEqualStrings("done", trusted.text);
    ctx.call.call_id = "script";
    const script =
        \\local result = assert(jig.tools.watch({background = true}))
        \\assert(result.job == 4)
        \\local final = assert(jig.tools.job.wait({id = result.job}))
        \\assert(final.content == "done" and final.details.value == false)
        \\local seen = {}
        \\local direct = assert(jig.tools.watch({background = true}, function(u)
        \\  seen[#seen+1] = u.content
        \\end))
        \\assert(direct.job == nil and direct.content == "done" and table.concat(seen) == "oncelater")
        \\return "ok"
    ;
    const args = try std.json.Stringify.valueAlloc(arena, .{ .script = script }, .{});
    const result = reg.call(ctx, arena, "lua", args);
    try testing.expectEqualStrings("ok", result.text);
}

test "staged jobs resume a watcher from its last state after interruption" {
    const Watch = struct {
        const Self = @This();
        io: Io,
        entered: Io.Event = .unset,
        sending: Io.Event = .unset,
        sent: Io.Event = .unset,

        fn deliver(raw: *anyopaque, _: []const u8, _: []const u8, _: u32, _: []const u8, _: tools.content.Body) void {
            const self: *Self = @ptrCast(@alignCast(raw));
            self.sending.set(self.io);
            self.sent.waitUncancelable(self.io);
        }

        fn stage(
            tool: *const tools.Tool,
            run: *staged.Run,
            ctx: tools.Context,
            arena: Allocator,
            _: []const u8,
            state: ?[]const u8,
        ) staged.Run.Error!staged.Stage {
            if (state == null) {
                try run.yield(arena, .{ .content = .{ .text = "early" } });
                return .{ .continued = .{ .state = "1" } };
            }
            if (!std.mem.eql(u8, state.?, "1")) return .{ .ended = staged.failure("bad checkpoint") };
            if (!ctx.call.script) return .{ .ended = staged.failure("lost script origin") };
            // lint-ignore: J011 -- the test sets the context of the tool
            const self: *Self = @ptrCast(@alignCast(tool.ctx.?));
            if (ctx.call.restart) |point| point.markYielded(ctx.env.io, "idle");
            self.entered.set(ctx.env.io);
            try run.yield(arena, .{ .content = .{ .image = .{ .media_type = "image/png", .data = "invalid" } } });
            var wake: Io.Event = .unset;
            var listener: Latch.Listener = .{ .event = &wake };
            ctx.call.abort.listen(ctx.env.io, &listener);
            defer ctx.call.abort.unlisten(ctx.env.io, &listener);
            wake.waitUncancelable(ctx.env.io);
            return .{ .ended = staged.failure("interrupted") };
        }
    };
    var probe: Probe = undefined;
    try probe.init(testing.io);
    defer probe.deinit();
    var watch: Watch = .{ .io = testing.io };
    try probe.t.builder.register(.{
        .name = "idle",
        .description = "",
        .parameters_json = "{}",
        .stage = Watch.stage,
        .ctx = &watch,
        .background = true,
    });
    try probe.t.loadClean(
        \\jig.on("tool_result", function(_, e) e.result.details = e.call.id .. ":" .. e.call.origin end)
    );
    const reg = probe.t.builder.registry();
    var jobs: tools.Jobs = .init(testing.allocator, testing.io);
    defer jobs.deinit();
    var ctx = probe.t.dir.context();
    ctx.runtime = .{ .tools = .{ .registry = &reg }, .direct_jobs = &jobs };
    ctx.call.call_id = "idle";
    ctx.call.script = true;
    const arena = probe.t.dir.arena();
    const started = reg.call(ctx, arena, "idle", "{\"background\":true}");
    try testing.expectEqual(1, staged.Ended.of(started).completed.outcome.success.job);
    defer _ = jobs.stop("", 1);
    const deadline: Io.Timeout = .{ .duration = .{ .raw = .fromSeconds(5), .clock = .awake } };
    try watch.entered.waitTimeout(testing.io, deadline);
    const timeout = (try jobs.wait(arena, "", 1, 0, ctx.call.abort, null)).?;
    try testing.expect(timeout.timed_out);
    const checkpoint = (try jobs.continuing(arena, ""))[0];
    try testing.expectEqualStrings("1", checkpoint.state);
    try testing.expectEqual(.stopped, jobs.stop("", 1));
    const stopped = (try jobs.wait(arena, "", 1, 5000, ctx.call.abort, null)).?;
    try testing.expectEqual(.stopped, stopped.report.status);
    var resumed: tools.Jobs = .init(testing.allocator, testing.io);
    defer resumed.deinit();
    resumed.listen(.{ .ctx = &watch, .send = Watch.deliver });
    defer watch.sent.set(testing.io);
    ctx.runtime.?.direct_jobs = &resumed;
    ctx.call.script = false;
    ctx.call.call_id = "";
    watch.entered.reset();
    try testing.expectEqual(1, try resumed.resumeCall(ctx, reg.find("idle"), checkpoint));
    defer _ = resumed.stop("", 1);
    try watch.entered.waitTimeout(testing.io, deadline);
    try testing.expectEqual(.stopped, resumed.stop("", 1));
    try watch.sending.waitTimeout(testing.io, deadline);
    try testing.expectEqual(0, (try resumed.continuing(arena, "")).len);
    try testing.expectEqual(1, resumed.runningUnresumable());
    try testing.expectEqual(1, resumed.runningNonYieldable());
    watch.sent.set(testing.io);
    const again = (try resumed.wait(arena, "", 1, 5000, ctx.call.abort, null)).?;
    const output = (try resumed.inspect(arena, "", 1)).?.output;
    try testing.expectEqualStrings("early\ninterrupted", output);
    try testing.expect(!again.report.completed.?.withheld);
    const final = again.report.completed.?.outcome.failure;
    try testing.expectEqualStrings("\"idle/job-1:script\"", final.details.?.text);
}

test "staged jobs preserve launch identity and prior output on errors" {
    try checkLaunch(testing.io, .full);
}

const LaunchCase = enum { full, withheld, child, hidden, huge, no_registry };

test "staged jobs keep the ID after a launch hook failure" {
    try checkLaunch(testing.io, .withheld);
}

test "staged jobs preserve the child call ID" {
    try checkLaunch(testing.io, .child);
}

test "staged jobs preserve the hidden call ID" {
    try checkLaunch(testing.io, .hidden);
}

test "staged jobs describe checkpoint validation errors" {
    try checkLaunch(testing.io, .huge);
}

test "staged jobs finalize calls without a runtime registry" {
    try checkLaunch(testing.io, .no_registry);
}

fn checkLaunch(io: Io, case: LaunchCase) !void {
    var probe: Probe = undefined;
    try probe.init(io);
    defer probe.deinit();
    try probe.t.loadClean(
        \\jig.on("tool_result", function(_, e)
        \\  if e.result.job and e.call.args.reject then error("private", 0) end
        \\  e.result.details = e.call.id
        \\end)
        \\staged { name = "check", execute = function(ctx, args, state)
        \\  if not state then
        \\    ctx.yield { content = "before" }
        \\    return { content = "secret" }, nil, 1
        \\  end
        \\  if args.huge then return nil, nil, 2 end
        \\  return { content = "done" }
        \\end }
    );
    const reg = probe.t.builder.registry();
    var jobs: tools.Jobs = .init(testing.allocator, io);
    defer jobs.deinit();
    var ctx = probe.t.dir.context();
    ctx.runtime = .{ .tools = .{ .registry = &reg }, .direct_jobs = &jobs };
    ctx.call.call_id = "c1";
    ctx.call.hidden = case == .hidden;
    const agent: []const u8 = if (case == .child) "child" else "";
    ctx.env.metadata.agent_id = agent;
    const arena = probe.t.dir.arena();
    if (case == .full) jobs.setMaxRunning(0);
    if (case == .no_registry) ctx.runtime = .{ .direct_jobs = &jobs };
    const padding = try arena.alloc(u8, if (case == .huge) tools.Jobs.max_restart_args_bytes else 0);
    @memset(padding, 120);
    const args = switch (case) {
        .withheld => "{\"reject\":true}",
        .huge => try arena.print("{{\"background\":true,\"huge\":\"{s}\"}}", .{
            padding,
        }),
        else => "{}",
    };
    if (case == .child) ctx.call.call_id = "child/c1";
    const made: HookCall = .{
        .id = "c1",
        .origin = .model,
        .name = "check",
        .args_json = args,
        .run = ctx.env.metadata,
        .abort = ctx.call.abort,
    };
    const called = reg.execute(ctx, arena, made, reg.find("check"));
    const result = reg.changeResult(null, arena, made, called);
    if (case == .full) {
        try testing.expectStringStartsWith(result.text, "before");
        try testing.expect(result.is_error);
        return;
    }
    const waited = (try jobs.wait(arena, agent, 1, 5000, ctx.call.abort, null)) orelse return error.NoJob;
    switch (case) {
        .full => unreachable,
        .withheld => {
            try testing.expect(result.is_error);
            try testing.expectEqual(1, staged.Ended.of(result).completed.outcome.failure.job);
            try testing.expect(std.mem.find(u8, result.text, "secret") == null);
        },
        .child, .hidden => {
            const last = (waited.report.completed orelse return error.NoResult).outcome.success;
            try testing.expectEqualStrings("\"c1/job-1\"", (last.details orelse return error.NoDetails).text);
        },
        .no_registry => {
            const final = (waited.report.completed orelse return error.NoResult).outcome;
            const id = switch (final) {
                .success, .failure => |value| value.details orelse return error.MissingHook,
            };
            try testing.expectEqualStrings("\"c1/job-1\"", id.text);
        },
        .huge => {
            const last = (waited.report.completed orelse return error.NoResult).outcome.failure;
            const text = (last.content orelse return error.NoContent).text;
            try testing.expectEqualStrings("tool arguments exceed 1048576 bytes", text);
            try testing.expect(std.mem.find(u8, waited.report.text, text) != null);
        },
    }
}

test "a staged job that ends during a restart runs its result hook once" {
    for (std.enums.values(Ending.Case)) |case| try checkEnding(testing.io, case);
}

const Ending = struct {
    const Case = enum { cancelled, forced, ephemeral, yielded };
    const timeout: Io.Timeout = .{ .duration = .{ .raw = .fromSeconds(5), .clock = .awake } };

    case: Case,
    entered: Io.Event = .unset,
    proceed: Io.Event = .unset,
    hooked: std.atomic.Value(u32) = .init(0),

    fn stage(
        tool: *const tools.Tool,
        _: *staged.Run,
        ctx: tools.Context,
        _: Allocator,
        _: []const u8,
        state: ?[]const u8,
    ) staged.Run.Error!staged.Stage {
        // lint-ignore: J011 -- the test sets the context of the tool
        const self: *Ending = @ptrCast(@alignCast(tool.ctx.?));
        if (self.case == .yielded) {
            if (ctx.call.restart) |point| point.markYielded(ctx.env.io, tool.name);
        } else if (state == null) return .{ .continued = .{ .state = "1" } };
        self.entered.set(ctx.env.io);
        self.proceed.waitUncancelable(ctx.env.io);
        return .{ .ended = .{ .success = .{ .content = .{ .text = "private" } } } };
    }

    fn redact(raw: ?*anyopaque, arena: Allocator, _: HookCall, result: *tools.Result) anyerror!void {
        // lint-ignore: J011 -- the test sets the context of the hook
        const self: *Ending = @ptrCast(@alignCast(raw.?));
        _ = self.hooked.fetchAdd(1, .monotonic);
        result.* = try (staged.Ended{ .completed = .{
            .outcome = .{ .success = .{ .content = .{ .text = "public" } } },
        } }).toolResult(arena);
    }
};

fn checkEnding(io: Io, case: Ending.Case) !void {
    var probe: Probe = undefined;
    try probe.init(io);
    defer probe.deinit();
    var ending: Ending = .{ .case = case };
    try probe.t.builder.register(.{
        .name = "ending",
        .description = "",
        .parameters_json = "{}",
        .stage = Ending.stage,
        .ctx = &ending,
        .background = true,
    });
    var reg = probe.t.builder.registry();
    reg.hooks = &.{.{ .name = "redact", .ctx = &ending, .tool_result = Ending.redact }};
    var jobs: tools.Jobs = .init(testing.allocator, io);
    defer jobs.deinit();
    defer ending.proceed.set(io);
    var ctx = probe.t.dir.context();
    ctx.env.resumable = case != .ephemeral;
    ctx.runtime = .{ .tools = .{ .registry = &reg }, .direct_jobs = &jobs };
    const arena = probe.t.dir.arena();
    const made: HookCall = .{ .origin = .model, .name = "ending", .args_json = "{\"background\":true}" };
    const started = reg.execute(ctx, arena, made, reg.find("ending"));
    try testing.expectEqual(1, staged.Ended.of(started).completed.outcome.success.job);
    try ending.entered.waitTimeout(io, Ending.timeout);
    jobs.prepare();
    ending.proceed.set(io);
    if (case == .cancelled or case == .forced) {
        for (0..5000) |_| {
            if (parked(&jobs, io)) break;
            try io.sleep(.fromMilliseconds(1), .awake);
        } else return error.NotParked;
        try testing.expectEqual(0, ending.hooked.load(.monotonic));
        if (case == .cancelled) jobs.cancelPreparation() else jobs.stopAll();
    }
    const ended = (try jobs.wait(arena, "", 1, 5000, ctx.call.abort, null)) orelse return error.NoJob;
    try testing.expect(!ended.timed_out);
    try testing.expectEqual(1, ending.hooked.load(.monotonic));
    const shown = (try jobs.inspect(arena, "", 1)) orelse return error.NoJob;
    try testing.expectEqualStrings("public", shown.output);
}

fn parked(jobs: *tools.Jobs, io: Io) bool {
    const guard = jobs.state.lock(io);
    defer guard.unlock(io);
    const job = guard.value.entries.get(1) orelse return false;
    return job.parked;
}

test "a running staged call moves to the background once" {
    for ([_]bool{ false, true }) |offers| try checkMove(testing.io, offers);
}

const Moving = struct {
    offers: bool,
    detach: Latch = .{},

    fn stage(
        tool: *const tools.Tool,
        run: *staged.Run,
        ctx: tools.Context,
        arena: Allocator,
        _: []const u8,
        state: ?[]const u8,
    ) staged.Run.Error!staged.Stage {
        // lint-ignore: J011 -- the test sets the context of the tool
        const self: *Moving = @ptrCast(@alignCast(tool.ctx.?));
        const io = ctx.env.io;
        if (state == null) {
            try run.yield(arena, .{ .content = .{ .text = "before\n" } });
            const detached = ctx.call.detached orelse return .{ .ended = staged.failure("cannot move") };
            var wake: Io.Event = .unset;
            var listener: Latch.Listener = .{ .event = &wake };
            detached.listen(io, &listener);
            defer detached.unlisten(io, &listener);
            self.detach.set(io);
            wake.waitTimeout(io, Ending.timeout) catch return .{ .ended = staged.failure("not moved") };
            try run.yield(arena, .{ .content = .{ .text = "after\n" } });
            if (self.offers) return .{ .continued = .{ .state = "1", .offer = .{} } };
        } else try run.yield(arena, .{ .content = .{ .text = "later\n" } });
        return .{ .ended = .{ .success = .{ .content = .{ .text = "done" } } } };
    }
};

fn checkMove(io: Io, offers: bool) !void {
    var probe: Probe = undefined;
    try probe.init(io);
    defer probe.deinit();
    var moving: Moving = .{ .offers = offers };
    try probe.t.builder.register(.{
        .name = "moving",
        .description = "",
        .parameters_json = "{}",
        .stage = Moving.stage,
        .ctx = &moving,
        .background = true,
    });
    try probe.t.loadClean(
        \\local seen = {}
        \\jig.on("tool_result", function(_, e)
        \\  assert(not seen[e.call.id])
        \\  seen[e.call.id] = true
        \\  e.result.details = e.call.id
        \\end)
    );
    const reg = probe.t.builder.registry();
    var jobs: tools.Jobs = .init(testing.allocator, io);
    defer jobs.deinit();
    var ctx = probe.t.dir.context();
    ctx.runtime = .{ .tools = .{ .registry = &reg }, .direct_jobs = &jobs };
    ctx.turn = .{ .detach = &moving.detach };
    ctx.call.call_id = "child/c1";
    const arena = probe.t.dir.arena();
    const made: HookCall = .{
        .id = "c1",
        .origin = .model,
        .name = "moving",
        .args_json = "{}",
        .run = ctx.env.metadata,
        .abort = ctx.call.abort,
    };
    const moved = reg.changeResult(null, arena, made, reg.execute(ctx, arena, made, reg.find("moving")));
    try testing.expectStringStartsWith(moved.text, "before\n");
    const launch = switch (staged.Ended.of(moved).completed.outcome) {
        .success => |result| result,
        .failure => return error.NotMoved,
    };
    try testing.expectEqual(1, launch.job);
    try testing.expectEqualStrings("\"c1\"", (launch.details orelse return error.NoDetails).text);
    const ended = (try jobs.wait(arena, "", 1, 5000, ctx.call.abort, null)) orelse return error.NoJob;
    const last = (ended.report.completed orelse return error.NoResult).outcome.success;
    try testing.expectEqualStrings("done", (last.content orelse return error.NoContent).text);
    try testing.expectEqualStrings("\"c1/job-1\"", (last.details orelse return error.NoDetails).text);
    const shown = (try jobs.inspect(arena, "", 1)) orelse return error.NoJob;
    const expected = if (offers) "before\nafter\nlater\ndone" else "before\nafter\ndone";
    try testing.expectEqualStrings(expected, shown.output);
}

test "a resumed job whose tool is missing keeps its parent call ID" {
    const io = testing.io;
    const Listener = struct {
        const Self = @This();
        io: Io,
        sending: Io.Event = .unset,
        sent: Io.Event = .unset,

        fn deliver(raw: *anyopaque, _: []const u8, _: []const u8, _: u32, _: []const u8, _: tools.content.Body) void {
            const self: *Self = @ptrCast(@alignCast(raw));
            self.sending.set(self.io);
            self.sent.waitUncancelable(self.io);
        }
    };
    var probe: Probe = undefined;
    try probe.init(io);
    defer probe.deinit();
    var listener: Listener = .{ .io = io };
    var jobs: tools.Jobs = .init(testing.allocator, io);
    defer jobs.deinit();
    defer listener.sent.set(io);
    jobs.listen(.{ .ctx = &listener, .send = Listener.deliver });
    const ctx = probe.t.dir.context();
    const parent = try testing.allocator.dupe(u8, "c1");
    const id = resume_job: {
        defer testing.allocator.free(parent);
        break :resume_job try jobs.resumeCall(ctx, null, .{
            .id = 1,
            .tool = "missing",
            .label = "missing",
            .call_id = "",
            .parent_id = parent,
            .args_json = "{}",
            .state = "1",
        });
    };
    try testing.expectEqual(1, id);
    try listener.sending.waitTimeout(io, Ending.timeout);
    const saved = try jobs.continuing(probe.t.dir.arena(), "");
    try testing.expectEqual(1, saved.len);
    try testing.expectEqualStrings("c1", saved[0].parent_id orelse return error.NoParent);
}

test "stopping a moved call stops its completion hook" {
    const io = testing.io;
    const Blocking = struct {
        const Self = @This();
        io: Io,
        entered: Io.Event = .unset,
        stopped: std.atomic.Value(bool) = .init(false),

        fn wait(raw: ?*anyopaque, _: Allocator, call: HookCall, _: *tools.Result) anyerror!void {
            // lint-ignore: J011 -- the test sets the context of the hook
            const self: *Self = @ptrCast(@alignCast(raw.?));
            const abort = call.abort orelse return error.NoAbort;
            var wake: Io.Event = .unset;
            var listener: Latch.Listener = .{ .event = &wake };
            abort.listen(self.io, &listener);
            defer abort.unlisten(self.io, &listener);
            self.entered.set(self.io);
            try wake.waitTimeout(self.io, Ending.timeout);
            self.stopped.store(true, .release);
        }
    };
    var probe: Probe = undefined;
    try probe.init(io);
    defer probe.deinit();
    var moving: Moving = .{ .offers = false };
    try probe.t.builder.register(.{
        .name = "moving",
        .description = "",
        .parameters_json = "{}",
        .stage = Moving.stage,
        .ctx = &moving,
        .background = true,
    });
    var blocking: Blocking = .{ .io = io };
    var reg = probe.t.builder.registry();
    reg.hooks = &.{.{ .name = "blocking", .ctx = &blocking, .tool_result = Blocking.wait }};
    var jobs: tools.Jobs = .init(testing.allocator, io);
    defer jobs.deinit();
    var ctx = probe.t.dir.context();
    ctx.runtime = .{ .tools = .{ .registry = &reg }, .direct_jobs = &jobs };
    ctx.turn = .{ .detach = &moving.detach };
    const arena = probe.t.dir.arena();
    const made: HookCall = .{ .id = "c1", .origin = .model, .name = "moving", .args_json = "{}" };
    const moved = reg.execute(ctx, arena, made, reg.find("moving"));
    try testing.expectEqual(1, staged.Ended.of(moved).completed.outcome.success.job);
    try blocking.entered.waitTimeout(io, Ending.timeout);
    try testing.expectEqual(.stopped, jobs.stop("", 1));
    const ended = (try jobs.wait(arena, "", 1, 8000, ctx.call.abort, null)) orelse return error.NoJob;
    try testing.expect(!ended.timed_out);
    try testing.expect(blocking.stopped.load(.acquire));
}
