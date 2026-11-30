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

pub const definition = .{
    .name = "lua",
    .description = "Run a Lua script in a fresh sandboxed VM. Print what you want returned.",
    .prompt = &.{
        "Use lua to run a short script when combining or filtering several steps in one turn.",
        "Print the output you want returned.",
    },
    .Args = Args,
    .execute = execute,
};

pub const Args = struct {
    script: schema.String(.{ .description = "Lua script to run.", .min_length = 1 }),
};

pub const Output = struct {
    text: []const u8,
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

const Runner = struct {
    arena: Allocator,
    output: std.ArrayList(u8) = .empty,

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
    }

    fn fromUpvalue(state: lua.State) *Runner {
        return @ptrCast(@alignCast(lua.c.lua_touserdata(state, lua.c.lua_upvalueindex(1)).?));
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

fn fail(ctx: tools.Context, message: []const u8) error{ScriptFailed} {
    if (ctx.detail) |slot| slot.* = message;
    return error.ScriptFailed;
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

    var runner: Runner = .{ .arena = arena };
    runner.install(vm) catch {
        const msg = try arena.dupe(u8, lua.string(vm.main, -1) orelse "failed to initialize lua VM");
        lua.c.lua_settop(vm.main, 0);
        return fail(ctx, msg);
    };

    const thread = vm.newThread() catch {
        const msg = try arena.dupe(u8, lua.string(vm.main, -1) orelse "failed to start script coroutine");
        lua.c.lua_settop(vm.main, 0);
        return fail(ctx, msg);
    };
    defer vm.release(thread);

    const script = args.script.value;
    if (lua.c.luaL_loadbufferx(thread.state, script.ptr, script.len, "=script", "t") != lua.c.LUA_OK) {
        const msg = try arena.dupe(u8, lua.string(thread.state, -1) orelse "syntax error");
        return fail(ctx, msg);
    }

    const resumed = vm.resumeThread(thread, 0) catch {
        const msg = try arena.dupe(u8, lua.string(vm.main, -1) orelse "lua error");
        lua.c.lua_settop(vm.main, 0);
        return fail(ctx, msg);
    };
    switch (resumed) {
        .finished => return .{ .text = runner.output.items },
        .yielded => return fail(ctx, "cannot yield from top-level script"),
    }
}

const testing = std.testing;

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
