//! Runs Lua functions as the stages of a tool call.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;

const Latch = @import("../base/Latch.zig");
const protocol = @import("../protocol/protocol.zig");
const shared_results = @import("../protocol/result.zig");
const helpers = @import("../testing.zig");
const staged = @import("../tools/staged.zig");
const tools = @import("../tools/tools.zig");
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
    /// A registry reference to `execute(ctx, args, state)`.
    function: c_int,

    /// The `staged.Execute` function of a tool whose `ctx` is a `LuaStages`.
    pub fn execute(
        tool: *const tools.Tool,
        run: *staged.Run,
        ctx: tools.Context,
        arena: Allocator,
        args_json: []const u8,
        state_json: ?[]const u8,
    ) staged.Run.Error!staged.Stage {
        // lint-ignore: J011 -- the tool is a LuaStages tool
        const self: *const LuaStages = @ptrCast(@alignCast(tool.ctx.?));
        const host = self.host;
        var scratch: std.heap.ArenaAllocator = .init(host.gpa);
        defer scratch.deinit();
        var call: StageCall = .{
            .host = host,
            .function = self.function,
            .arena = arena,
            .args_json = args_json,
            .state_json = state_json,
            .running = .{ .ctx = ctx, .arena = arena, .output_scratch = &scratch, .staged = run },
        };
        defer call.running.watched.deinit(host.gpa);
        var work: Host.Job = undefined;
        work.init(host, .task, ctx.call.abort);
        defer work.deinit();
        work.running = &call.running;
        work.request.ctx = &call;
        work.request.start = StageCall.start;
        work.request.finish = StageCall.finish;
        host.lua_actor.call(&work.request);
        if (work.request.message()) |message| return .{ .ended = .{ .failure = .{
            .content = .{ .text = try arena.dupe(u8, message) },
        } } };
        return call.stage;
    }
};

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
        return 3;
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
const UpdateFields = struct {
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

    fn update(self: UpdateFields) staged.Update {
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

    fn run(self: *Probe, source: []const u8) !staged.Completed {
        try self.t.loadClean(source);
        var stages: LuaStages = .{ .host = self.t.host, .function = undefined };
        const Take = struct {
            fn body(vm: *lua.Vm, function: *c_int) void {
                _ = c.lua_getglobal(vm.state, "execute");
                function.* = c.luaL_ref(vm.state, c.LUA_REGISTRYINDEX);
            }
        };
        var work: Host.Job = undefined;
        work.init(self.t.host, .task, null);
        defer work.deinit();
        try self.t.host.runBody(&work, c_int, Take.body, &stages.function);
        self.received.clearRetainingCapacity();
        const tool: tools.Tool = .{
            .name = "probe",
            .description = "",
            .parameters_json = "{}",
            .ctx = &stages,
        };
        var ctx = self.t.dir.context();
        ctx.call.abort = &self.abort;
        const receivers = [_]staged.Receiver{.{ .ctx = self, .receive = receive }};
        var call: staged.Run = .init(
            testing.allocator,
            self.t.arena_state.allocator(),
            self.io,
            &self.abort,
            &receivers,
        );
        defer call.deinit();
        return (try call.drive(&tool, LuaStages.execute, ctx, "{\"n\":2}", null, .completed)).completed;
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
