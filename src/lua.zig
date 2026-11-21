//! A Lua VM with a memory limit, and the conversion between Lua values and
//! JSON. Only the calls that jig uses are here.

const std = @import("std");
const Abort = @import("abort.zig").Abort;
const trace = @import("trace.zig");

pub const c = @import("lua_c");

const Allocator = std.mem.Allocator;

pub const State = *c.lua_State;
pub const Function = fn (state: ?State) callconv(.c) c_int;

pub const Error = error{
    /// The message is the string on the top of the stack.
    Lua,
};

/// The alignment that C code may ask of an allocation.
const alignment: std.mem.Alignment = .@"16";

/// How many VM instructions run between two checks for an interrupt.
const instructions_per_check = 10_000;

/// The registry key of the metatable that marks a table as a JSON array.
const array_key = "jig.json.array";

pub const Vm = struct {
    gpa: Allocator,
    /// The thread that runs Lua code now.
    state: State,
    main: State,
    /// The most bytes the VM may hold.
    limit: usize,
    used: usize = 0,
    /// Lua code stops with an error soon after this is set.
    abort: ?*const Abort = null,
    /// Lua code got the error of `abort`. It can catch that error, so this
    /// stays set until the caller resets it.
    interrupted: bool = false,

    /// A VM with the standard libraries, without the loading of C modules.
    /// Code that needs more than `limit` bytes gets a Lua error.
    pub fn create(gpa: Allocator, limit: usize) error{OutOfMemory}!*Vm {
        const self = try gpa.create(Vm);
        errdefer gpa.destroy(self);
        self.* = .{ .gpa = gpa, .state = undefined, .main = undefined, .limit = limit };
        self.state = c.lua_newstate(alloc, self, 0) orelse return error.OutOfMemory;
        self.main = self.state;
        errdefer c.lua_close(self.state);
        c.lua_sethook(self.state, checkAbort, c.LUA_MASKCOUNT, instructions_per_check);
        self.protect(Vm, setUp, self) catch return error.OutOfMemory;
        return self;
    }

    pub fn destroy(self: *Vm) void {
        c.lua_close(self.main);
        self.gpa.destroy(self);
    }

    /// A thread of the VM: a stack of its own, which lives until `release`.
    /// Its code stops on `abort` too.
    pub const Thread = struct { state: State, ref: c_int };

    pub fn newThread(self: *Vm) Error!Thread {
        var thread: Thread = undefined;
        try self.protect(Thread, makeThread, &thread);
        return thread;
    }

    fn makeThread(self: *Vm, thread: *Thread) void {
        thread.state = c.lua_newthread(self.state).?;
        thread.ref = c.luaL_ref(self.state, c.LUA_REGISTRYINDEX);
    }

    pub fn release(self: *Vm, thread: Thread) void {
        c.luaL_unref(self.state, c.LUA_REGISTRYINDEX, thread.ref);
    }

    fn setUp(self: *Vm, _: *Vm) void {
        const state = self.state;
        // Omit Lua's io library; extensions use jig.fs and jig.process for direct access,
        // or ctx.tools for sandboxed access.
        c.luaL_openselectedlibs(state, ~@as(c_int, c.LUA_IOLIBK), 0);
        _ = c.luaL_newmetatable(state, array_key);
        c.lua_settop(state, 0);
        const limits =
            \\package.loadlib = nil
            \\package.cpath = ""
            \\package.searchers[4] = nil
            \\package.searchers[3] = nil
            \\os.execute, os.remove, os.rename, os.tmpname, os.exit = nil, nil, nil, nil, nil
            \\do
            \\  local raw_loadfile = loadfile
            \\  local function check_mode(mode)
            \\    if mode ~= nil and mode ~= "t" then error("binary chunks are not allowed", 3) end
            \\    return "t"
            \\  end
            \\  function loadfile(path, mode, env)
            \\    if type(path) ~= "string" or path == "" then error("loadfile requires a path", 2) end
            \\    if env ~= nil then return raw_loadfile(path, check_mode(mode), env) end
            \\    return raw_loadfile(path, check_mode(mode))
            \\  end
            \\  function dofile(path)
            \\    if type(path) ~= "string" or path == "" then error("dofile requires a path", 2) end
            \\    local chunk, err = raw_loadfile(path, "t")
            \\    if not chunk then error(err, 2) end
            \\    return chunk()
            \\  end
            \\end
        ;
        if (c.luaL_loadbufferx(state, limits, limits.len, "=jig", null) != c.LUA_OK) {
            _ = c.lua_error(state);
        }
        c.lua_callk(state, 0, 0, 0, null);
    }

    fn alloc(ud: ?*anyopaque, ptr: ?*anyopaque, old_size: usize, new_size: usize) callconv(.c) ?*anyopaque {
        const self: *Vm = @ptrCast(@alignCast(ud.?));
        const address = @returnAddress();
        const old: ?[]u8 = if (ptr) |known| @as([*]u8, @ptrCast(known))[0..old_size] else null;
        if (new_size == 0) {
            if (old) |memory| {
                self.gpa.rawFree(memory, alignment, address);
                self.used -= memory.len;
            }
            return null;
        }
        // Without a block, the old size is a kind of object and not a size.
        const held = if (old) |memory| memory.len else 0;
        if (new_size > held and self.used - held + new_size > self.limit) {
            return null;
        }
        const new: [*]u8 = new: {
            const memory = old orelse break :new self.gpa.rawAlloc(new_size, alignment, address) orelse return null;
            if (self.gpa.rawRemap(memory, alignment, new_size, address)) |moved| {
                break :new moved;
            }
            const moved = self.gpa.rawAlloc(new_size, alignment, address) orelse return null;
            const kept = @min(memory.len, new_size);
            @memcpy(moved[0..kept], memory[0..kept]);
            self.gpa.rawFree(memory, alignment, address);
            break :new moved;
        };
        self.used = self.used - held + new_size;
        return new;
    }

    fn checkAbort(state: ?State, _: [*c]c.lua_Debug) callconv(.c) void {
        const self = of(state.?);
        if (self.abort) |abort| if (abort.isSet()) {
            self.interrupted = true;
            _ = c.luaL_error(state, "interrupted");
        };
    }

    /// The VM that owns `state`.
    pub fn of(state: State) *Vm {
        var ud: ?*anyopaque = null;
        _ = c.lua_getallocf(state, &ud);
        return @ptrCast(@alignCast(ud.?));
    }

    /// Runs `body` so that a Lua error in it does not end the program. A
    /// Lua error skips the `defer` statements of `body`, so `body` must keep
    /// what it allocates in an arena. The stack is as before when `body`
    /// returned, and has the error message on top when it did not.
    pub fn protect(self: *Vm, comptime T: type, comptime body: fn (vm: *Vm, arg: *T) void, arg: *T) Error!void {
        const Trampoline = struct {
            fn run(state: ?State) callconv(.c) c_int {
                const given: *T = @ptrCast(@alignCast(c.lua_touserdata(state, 1).?));
                c.lua_settop(state, 0);
                body(of(state.?), given);
                return 0;
            }
        };
        // Room for the two pushes is certain: Lua keeps 20 free slots.
        c.lua_pushcclosure(self.state, Trampoline.run, 0);
        c.lua_pushlightuserdata(self.state, arg);
        try self.call(1, 0);
    }

    /// Calls the function below its `args` arguments, like `lua_pcall`, and
    /// adds a traceback to the message of an error.
    pub fn call(self: *Vm, args: c_int, results: c_int) Error!void {
        const span = trace.begin("lua.call");
        defer span.end();
        const state = self.state;
        const handler = c.lua_gettop(state) - args;
        c.lua_pushcclosure(state, traceback, 0);
        c.lua_rotate(state, handler, 1);
        const status = c.lua_pcallk(state, args, results, handler, 0, null);
        c.lua_rotate(state, handler, -1);
        c.lua_settop(state, -2);
        if (status != c.LUA_OK) {
            return error.Lua;
        }
    }

    fn traceback(state: ?State) callconv(.c) c_int {
        const message = c.luaL_tolstring(state, 1, null);
        c.luaL_traceback(state, state, message, 1);
        return 1;
    }

    /// Compiles `source` and runs it. `name` is how messages name it.
    pub fn run(self: *Vm, source: []const u8, name: [:0]const u8) Error!void {
        if (c.luaL_loadbufferx(self.state, source.ptr, source.len, name.ptr, "t") != c.LUA_OK) {
            return error.Lua;
        }
        try self.call(0, 0);
    }

    /// The message of the last error, without its traceback, and takes it
    /// off the stack. Valid until the next call into the VM.
    pub fn takeMessage(self: *Vm) []const u8 {
        const full = self.takeError();
        return std.mem.sliceTo(full, '\n');
    }

    /// The message of the last error with its traceback, and takes it off
    /// the stack. Valid until the next call into the VM.
    pub fn takeError(self: *Vm) []const u8 {
        const text = string(self.state, -1) orelse "error";
        // A string that left the stack lives until the next collection, and no Lua code runs before the caller copies it.
        c.lua_settop(self.state, -2);
        return text;
    }
};

/// The string or the number at `index` as text, or null for another type.
pub fn string(state: State, index: c_int) ?[]const u8 {
    var len: usize = 0;
    const ptr = c.lua_tolstring(state, index, &len) orelse return null;
    return ptr[0..len];
}

pub fn pushString(state: State, text: []const u8) void {
    _ = c.lua_pushlstring(state, text.ptr, text.len);
}

/// Raises a Lua error with this message. Does not return.
pub fn raise(state: State, comptime format: []const u8, args: anytype) noreturn {
    var buffer: [512]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buffer);
    writer.print(format, args) catch {};
    c.luaL_where(state, 1);
    pushString(state, writer.buffered());
    c.lua_concat(state, 2);
    _ = c.lua_error(state);
    unreachable;
}

/// Marks the table at `index` as a JSON array.
pub fn markArray(state: State, index: c_int) void {
    const table = c.lua_absindex(state, index);
    _ = c.lua_getfield(state, c.LUA_REGISTRYINDEX, array_key);
    _ = c.lua_setmetatable(state, table);
}

fn isArray(state: State, index: c_int) bool {
    if (c.lua_getmetatable(state, index) == 0) {
        return false;
    }
    _ = c.lua_getfield(state, c.LUA_REGISTRYINDEX, array_key);
    const same = c.lua_rawequal(state, -1, -2) != 0;
    c.lua_settop(state, -3);
    return same;
}

/// What `jig.json.null` is: JSON null in a place where Lua cannot hold nil.
pub fn pushNull(state: State) void {
    c.lua_pushlightuserdata(state, null);
}

/// Pushes `value` as a Lua value. An array is marked as one. A null in an
/// object is a missing field, and a null in an array is `jig.json.null`.
/// Raises a Lua error when memory runs out.
pub fn pushJson(state: State, value: std.json.Value) void {
    c.luaL_checkstack(state, 4, "the JSON value is nested too deep");
    switch (value) {
        .null => c.lua_pushnil(state),
        .bool => |flag| c.lua_pushboolean(state, @intFromBool(flag)),
        .integer => |number| c.lua_pushinteger(state, number),
        .float => |number| c.lua_pushnumber(state, number),
        .number_string, .string => |text| pushString(state, text),
        .array => |array| {
            c.lua_createtable(state, @intCast(@min(array.items.len, std.math.maxInt(c_int))), 0);
            markArray(state, -1);
            for (array.items, 1..) |item, position| {
                if (item == .null) pushNull(state) else pushJson(state, item);
                c.lua_rawseti(state, -2, @intCast(position));
            }
        },
        .object => |object| {
            c.lua_createtable(state, 0, @intCast(@min(object.count(), std.math.maxInt(c_int))));
            var entries = object.iterator();
            while (entries.next()) |entry| {
                if (entry.value_ptr.* == .null) {
                    continue;
                }
                pushString(state, entry.key_ptr.*);
                pushJson(state, entry.value_ptr.*);
                c.lua_rawset(state, -3);
            }
        },
    }
}

pub const EncodeError = error{
    /// `Encoder.problem` says what.
    Unsupported,
    WriteFailed,
};

/// Writes Lua values as JSON.
pub const Encoder = struct {
    json: std.json.Stringify,
    problem: []const u8 = "",

    const max_depth = 64;

    pub fn init(writer: *std.Io.Writer) Encoder {
        return .{ .json = .{ .writer = writer } };
    }

    /// Writes the value at `index`. A table with a first element or with
    /// the array mark is an array, and any other table is an object, so an
    /// empty table is `{}`.
    pub fn write(self: *Encoder, state: State, index: c_int) EncodeError!void {
        return self.value(state, c.lua_absindex(state, index), 0);
    }

    fn value(self: *Encoder, state: State, index: c_int, depth: usize) EncodeError!void {
        switch (c.lua_type(state, index)) {
            c.LUA_TNIL => try self.json.write(null),
            c.LUA_TBOOLEAN => try self.json.write(c.lua_toboolean(state, index) != 0),
            c.LUA_TNUMBER => if (c.lua_isinteger(state, index) != 0) {
                try self.json.write(c.lua_tointegerx(state, index, null));
            } else {
                const number = c.lua_tonumberx(state, index, null);
                if (!std.math.isFinite(number)) {
                    return self.fail("a number that is not finite has no JSON form");
                }
                try self.json.write(number);
            },
            c.LUA_TSTRING => {
                const text = string(state, index).?;
                if (!std.unicode.utf8ValidateSlice(text)) return self.fail("a string that is not UTF-8 has no JSON form");
                try self.json.write(text);
            },
            c.LUA_TLIGHTUSERDATA => if (c.lua_touserdata(state, index) == null) {
                try self.json.write(null);
            } else {
                return self.fail("a userdata has no JSON form");
            },
            c.LUA_TTABLE => {
                if (depth == max_depth) {
                    return self.fail("the table is nested too deep, or holds itself");
                }
                if (c.lua_checkstack(state, 4) == 0) {
                    return self.fail("the table is nested too deep");
                }
                const length = c.lua_rawlen(state, index);
                if (length > 0 or isArray(state, index)) {
                    try self.json.beginArray();
                    var position: c.lua_Integer = 1;
                    while (position <= length) : (position += 1) {
                        _ = c.lua_rawgeti(state, index, position);
                        const item = self.value(state, c.lua_gettop(state), depth + 1);
                        c.lua_settop(state, -2);
                        try item;
                    }
                    try self.json.endArray();
                    return;
                }
                try self.json.beginObject();
                c.lua_pushnil(state);
                while (c.lua_next(state, index) != 0) {
                    if (c.lua_type(state, -2) != c.LUA_TSTRING) {
                        c.lua_settop(state, -3);
                        return self.fail("a key of an object must be a string");
                    }
                    const key = string(state, -2).?;
                    if (!std.unicode.utf8ValidateSlice(key)) {
                        c.lua_settop(state, -3);
                        return self.fail("a key that is not UTF-8 has no JSON form");
                    }
                    self.json.objectField(key) catch |err| {
                        c.lua_settop(state, -3);
                        return err;
                    };
                    const field = self.value(state, c.lua_gettop(state), depth + 1);
                    c.lua_settop(state, -2);
                    field catch |err| {
                        c.lua_settop(state, -2);
                        return err;
                    };
                }
                try self.json.endObject();
            },
            else => return self.fail("a function, a thread or a userdata has no JSON form"),
        }
    }

    fn fail(self: *Encoder, problem: []const u8) EncodeError {
        self.problem = problem;
        return error.Unsupported;
    }
};

/// The value at `index` as JSON text in `arena`. With `error.Unsupported`,
/// `problem` says what the value holds that JSON cannot.
pub fn toJson(arena: Allocator, state: State, index: c_int, problem: *[]const u8) error{ OutOfMemory, Unsupported }![]const u8 {
    var out: std.Io.Writer.Allocating = .init(arena);
    var encoder: Encoder = .init(&out.writer);
    encoder.write(state, index) catch |err| switch (err) {
        error.WriteFailed => return error.OutOfMemory,
        error.Unsupported => {
            problem.* = encoder.problem;
            return error.Unsupported;
        },
    };
    return out.written();
}

const testing = std.testing;

const megabyte = 1024 * 1024;

test "a VM runs Lua code and reports an error with its message" {
    const vm = try Vm.create(testing.allocator, 16 * megabyte);
    defer vm.destroy();

    try vm.run("answer = 1 + 1", "=test");
    _ = c.lua_getglobal(vm.state, "answer");
    try testing.expectEqual(2, c.lua_tointegerx(vm.state, -1, null));
    c.lua_settop(vm.state, 0);

    try testing.expectError(error.Lua, vm.run("error('boom')", "=test"));
    try testing.expectEqualStrings("test:1: boom", vm.takeMessage());
    try testing.expectError(error.Lua, vm.run("x = = 1", "=test"));
    try testing.expect(std.mem.startsWith(u8, vm.takeMessage(), "test:1:"));
    try testing.expectEqual(0, c.lua_gettop(vm.state));

    // The VM works after an error.
    try vm.run("answer = answer + 1", "=test");
}

test "an error carries a traceback after its first line" {
    const vm = try Vm.create(testing.allocator, 16 * megabyte);
    defer vm.destroy();
    try testing.expectError(error.Lua, vm.run("local function inner() error('deep') end\ninner()", "=test"));
    const full = vm.takeError();
    try testing.expect(std.mem.startsWith(u8, full, "test:1: deep\nstack traceback:"));
    try testing.expect(std.mem.indexOf(u8, full, "inner") != null);
}

test "the standard libraries are there without io and processes, and C modules cannot be loaded" {
    const vm = try Vm.create(testing.allocator, 16 * megabyte);
    defer vm.destroy();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "chunk.lua", .data = "return 42" });
    var path_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const path = path_buffer[0..try tmp.dir.realPathFile(testing.io, "chunk.lua", &path_buffer)];
    const load = try std.fmt.allocPrint(testing.allocator, "assert(dofile('{s}') == 42 and loadfile('{s}')() == 42)", .{ path, path });
    defer testing.allocator.free(load);
    try vm.run(load, "=test");
    try vm.run(
        \\assert(string.rep("a", 3) == "aaa")
        \\assert(type(os.time()) == "number")
        \\assert(os.date and os.clock and os.difftime and os.getenv)
        \\assert(io == nil and package.loaded.io == nil)
        \\assert(not (os.execute or os.remove or os.rename or os.tmpname or os.exit))
        \\assert(package.loadlib == nil)
        \\assert(package.cpath == "")
        \\assert(#package.searchers == 2)
        \\assert(not pcall(require, "no_such_module"))
        \\assert(not pcall(loadfile))
        \\assert(not pcall(dofile))
        \\assert(not pcall(loadfile, "chunk.lua", "b"))
        \\assert(not pcall(loadfile, "chunk.lua", "bt"))
    , "=test");
}

test "code that needs more memory than the limit gets an error, and the VM works after it" {
    const vm = try Vm.create(testing.allocator, 512 * 1024);
    defer vm.destroy();
    try testing.expectError(error.Lua, vm.run("local t = {} for i = 1, 1e9 do t[i] = string.rep('x', 1000) .. i end", "=test"));
    try testing.expect(std.mem.indexOf(u8, vm.takeMessage(), "not enough memory") != null);
    try testing.expect(vm.used <= vm.limit);
    try vm.run("collectgarbage() assert(1 + 1 == 2)", "=test");
}

test "a loop without an end stops soon after the interrupt" {
    const vm = try Vm.create(testing.allocator, 16 * megabyte);
    defer vm.destroy();
    var abort: Abort = .{};
    vm.abort = &abort;

    const Setter = struct {
        fn run(flag: *Abort) void {
            std.Io.sleep(testing.io, .fromMilliseconds(50), .awake) catch {};
            flag.set(testing.io);
        }
    };
    var setter = try testing.io.concurrent(Setter.run, .{&abort});
    defer setter.await(testing.io);

    const started = std.Io.Timestamp.now(testing.io, .awake);
    try testing.expectError(error.Lua, vm.run("while true do end", "=test"));
    try testing.expectEqualStrings("interrupted", vm.takeMessage());
    try testing.expect(started.untilNow(testing.io, .awake).nanoseconds < 5 * std.time.ns_per_s);

    // Without the flag, code runs again.
    abort.reset();
    try vm.run("local n = 0 for i = 1, 100000 do n = n + i end", "=test");
}

/// The JSON text of the Lua expression `expression`.
fn encoded(vm: *Vm, arena: Allocator, comptime expression: []const u8) ![]const u8 {
    try vm.run("value = " ++ expression, "=test");
    _ = c.lua_getglobal(vm.state, "value");
    defer c.lua_settop(vm.state, 0);
    var problem: []const u8 = "";
    return toJson(arena, vm.state, -1, &problem) catch |err| switch (err) {
        error.Unsupported => try std.fmt.allocPrint(arena, "error: {s}", .{problem}),
        else => |other| return other,
    };
}

test "Lua values become JSON: an empty table is an object, and a table with a first element is an array" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const vm = try Vm.create(testing.allocator, 16 * megabyte);
    defer vm.destroy();

    try testing.expectEqualStrings("{}", try encoded(vm, arena, "{}"));
    try testing.expectEqualStrings("[1,\"two\",true,2.5]", try encoded(vm, arena, "{1, 'two', true, 2.5}"));
    try testing.expectEqualStrings("{\"a\":{\"b\":[1]}}", try encoded(vm, arena, "{a = {b = {1}}}"));
    try testing.expectEqualStrings("\"line\\n\\\"quoted\\\"\"", try encoded(vm, arena, "'line\\n\"quoted\"'"));
    try testing.expectEqualStrings("null", try encoded(vm, arena, "nil"));
    try testing.expectEqualStrings("-3", try encoded(vm, arena, "-3"));
    try testing.expectEqualStrings("error: a key of an object must be a string", try encoded(vm, arena, "{[2] = 'x'}"));
    try testing.expectEqualStrings("error: a string that is not UTF-8 has no JSON form", try encoded(vm, arena, "'\\255'"));
    try testing.expectEqualStrings("error: a key that is not UTF-8 has no JSON form", try encoded(vm, arena, "{['\\255'] = 1}"));
    try testing.expectEqualStrings("error: a number that is not finite has no JSON form", try encoded(vm, arena, "{1/0}"));
    try testing.expectEqualStrings("error: a function, a thread or a userdata has no JSON form", try encoded(vm, arena, "{f = print}"));
    try vm.run("loop = {} loop.self = loop", "=test");
    try testing.expectEqualStrings("error: the table is nested too deep, or holds itself", try encoded(vm, arena, "loop"));
    try testing.expectEqual(0, c.lua_gettop(vm.state));
}

test "JSON becomes Lua values and back: arrays stay arrays, also empty ones, and null in an array stays" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const vm = try Vm.create(testing.allocator, 16 * megabyte);
    defer vm.destroy();

    const text = "{\"list\":[],\"nested\":{\"items\":[1,null,\"x\",{\"deep\":[true,false]}],\"empty\":{}},\"n\":1.5,\"s\":\"é\"}";
    const value = try std.json.parseFromSliceLeaky(std.json.Value, arena, text, .{});
    pushJson(vm.state, value);
    c.lua_setglobal(vm.state, "value");
    try vm.run(
        \\assert(#value.list == 0)
        \\assert(value.nested.items[1] == 1 and value.nested.items[3] == "x")
        \\assert(#value.nested.items == 4)
        \\assert(value.nested.items[4].deep[2] == false)
        \\assert(math.type(value.nested.items[1]) == "integer")
        \\assert(value.n == 1.5 and value.s == "é")
    , "=test");
    _ = c.lua_getglobal(vm.state, "value");
    var problem: []const u8 = "";
    const back = try toJson(arena, vm.state, -1, &problem);
    c.lua_settop(vm.state, 0);
    const again = try std.json.parseFromSliceLeaky(std.json.Value, arena, back, .{});
    try testing.expectEqual(0, again.object.get("list").?.array.items.len);
    try testing.expectEqual(0, again.object.get("nested").?.object.get("empty").?.object.count());
    const items = again.object.get("nested").?.object.get("items").?.array.items;
    try testing.expectEqual(4, items.len);
    try testing.expect(items[1] == .null);
    try testing.expectEqual(true, items[3].object.get("deep").?.array.items[0].bool);
    try testing.expectEqualStrings("é", again.object.get("s").?.string);

    // A null in an object is a missing field.
    pushJson(vm.state, try std.json.parseFromSliceLeaky(std.json.Value, arena, "{\"a\":null,\"b\":1}", .{}));
    c.lua_setglobal(vm.state, "value");
    try vm.run("assert(value.a == nil and value.b == 1)", "=test");
}
