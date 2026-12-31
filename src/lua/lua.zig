//! Memory-bounded Lua VM wrapper and Lua/JSON conversion helpers.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;

const Latch = @import("../base/Latch.zig");
const trace = @import("../base/trace.zig");
const protocol = @import("../protocol/protocol.zig");
const helpers = @import("../testing.zig");
const content = @import("content.zig");
const reading = @import("read.zig");

pub const c = @import("lua_c");

pub const State = *c.lua_State;

pub const read = reading.read;
pub const Bytes = reading.Bytes;
pub const Function = reading.Function;
pub const Callable = reading.Callable;
pub const Any = reading.Any;
pub const Json = reading.Json;
pub const Named = reading.Named;
pub const NonEmpty = reading.NonEmpty;
pub const OneOrMany = reading.OneOrMany;
pub const Path = reading.Path;
pub const Reader = reading.Reader;
pub const Text = reading.Text;

pub fn dottedToolNames(arena: Allocator, names: []const []const u8) Allocator.Error![]const []const u8 {
    const result = try arena.alloc([]const u8, names.len);
    for (names, result) |name, *out| out.* = try protocol.dottedToolName(arena, name);
    return result;
}

pub fn setTool(state: State, name: []const u8) void {
    pushString(state, name);
    c.lua_pushvalue(state, -2);
    c.lua_rawset(state, -4);
    if (std.mem.findScalar(u8, name, '.')) |i| {
        pushString(state, name[0..i]);
        if (c.lua_rawget(state, -3) == c.LUA_TNIL) {
            c.lua_settop(state, -2);
            c.lua_createtable(state, 0, 1);
            pushString(state, name[0..i]);
            c.lua_pushvalue(state, -2);
            c.lua_rawset(state, -5);
        }
        if (c.lua_type(state, -1) != c.LUA_TTABLE) raise(state, "tool namespace conflict: {s}", .{name});
        pushString(state, name[i + 1 ..]);
        c.lua_pushvalue(state, -3);
        c.lua_rawset(state, -3);
        c.lua_settop(state, -2);
    }
    c.lua_settop(state, -2);
}

pub const Error = error{
    /// Error string is left on top of the stack.
    Lua,
};

const alignment: std.mem.Alignment = .@"16";

/// VM instruction interval between abort and deadline checks.
const instructions_per_check = 10_000;

const array_key = "jig.json.array";
const nulls_key = "jig.json.nulls";

pub const Vm = struct {
    gpa: Allocator,
    io: Io,
    state: State,
    main: State,
    limit: usize,
    used: usize = 0,
    /// The bytes that binary data can still take. Binary data does not count
    /// against `limit`.
    binary_room: usize,
    /// Whether the VM ever held binary data.
    holds_binary: bool = false,
    abort: ?*const Latch = null,
    cancel: ?*const Latch = null,
    deadline: ?Io.Timestamp = null,
    /// Time to sleep on `io` before each abort and deadline check. On a
    /// simulated `Io`, Lua code that never yields then advances the clock.
    hook_cost: ?Io.Duration = null,
    /// Stop reason if execution was interrupted or timed out. Stays set even
    /// if Lua catches the error until the caller resets it.
    stopped: ?Stop = null,
    /// The innermost running coroutine that Lua code resumed.
    resumed: ?*const Resume = null,

    const Resume = struct { from: State, outer: ?*const Resume };

    pub const Stop = enum { interrupted, timed_out };

    /// Creates a Lua VM with the standard libraries (excluding `io` and C
    /// module loading), capped at `limit` bytes. Binary data has a separate
    /// limit of the same size.
    pub fn create(gpa: Allocator, io: Io, limit: usize) error{OutOfMemory}!*Vm {
        return createWith(setUp, gpa, io, limit, instructions_per_check);
    }

    /// Creates a throwaway sandboxed Lua VM with only `string`, `table`,
    /// `math`, `utf8`, `coroutine`, and text-only `load`, capped at `limit`
    /// bytes and checked every `hook_instructions` instructions.
    pub fn createSandboxed(
        gpa: Allocator,
        io: Io,
        limit: usize,
        hook_instructions: c_int,
    ) error{OutOfMemory}!*Vm {
        return createWith(setUpSandboxed, gpa, io, limit, hook_instructions);
    }

    fn createWith(
        comptime init_fn: fn (vm: *Vm, arg: *Vm) void,
        gpa: Allocator,
        io: Io,
        limit: usize,
        hook_instructions: c_int,
    ) error{OutOfMemory}!*Vm {
        const self = try gpa.create(Vm);
        errdefer gpa.destroy(self);
        self.* = .{ .gpa = gpa, .io = io, .state = undefined, .main = undefined, .limit = limit, .binary_room = limit };
        self.state = c.lua_newstate(alloc, self, 0) orelse return error.OutOfMemory;
        self.main = self.state;
        waits(self.main).* = false;
        errdefer c.lua_close(self.state);
        c.lua_sethook(self.state, checkAbort, c.LUA_MASKCOUNT, hook_instructions);
        self.protect(Vm, init_fn, self) catch return error.OutOfMemory;
        return self;
    }

    pub fn destroy(self: *Vm) void {
        c.lua_close(self.main);
        self.gpa.destroy(self);
    }

    /// Coroutine thread pinned in the Lua registry until `release`.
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

    /// Closes `thread` (must not be running) and its to-be-closed variables,
    /// then unrefs it.
    pub fn release(self: *Vm, thread: Thread) void {
        std.debug.assert(thread.state != self.state);
        _ = c.lua_closethread(thread.state, self.main);
        c.luaL_unref(self.main, c.LUA_REGISTRYINDEX, thread.ref);
    }

    pub const Resumed = union(enum) {
        /// Number of return values left on top of the thread stack.
        finished: c_int,
        /// Thread yielded. Values pushed before the next `resumeThread` are
        /// delivered as yield results.
        yielded,
    };

    pub const RawResumed = union(enum) {
        /// Number of return values left on top of the thread stack.
        finished: c_int,
        /// Number of values yielded on top of the thread stack.
        yielded: c_int,
        /// Lua error status code; error object and call stack stay on `thread`.
        err: c_int,
    };

    /// Starts or resumes `thread` with `args` values on top of its stack
    /// without discarding yielded values or building a traceback on error.
    pub fn resumeRaw(self: *Vm, thread: Thread, args: c_int) RawResumed {
        const span = trace.begin("lua.resume");
        defer span.end();
        std.debug.assert(self.state == self.main);
        std.debug.assert(self.resumed == null);
        waits(thread.state).* = false;
        self.state = thread.state;
        defer self.state = self.main;
        var results: c_int = 0;
        const status = c.lua_resume(thread.state, self.main, args, &results);
        if (status == c.LUA_OK) return .{ .finished = results };
        if (status == c.LUA_YIELD) return .{ .yielded = results };
        return .{ .err = status };
    }

    /// Starts or resumes `thread` with `args` values on top of its stack.
    /// On error, pushes the error message and traceback onto `main`; the
    /// thread cannot be resumed again.
    pub fn resumeThread(self: *Vm, thread: Thread, args: c_int) Error!Resumed {
        switch (self.resumeRaw(thread, args)) {
            .finished => |results| return .{ .finished = results },
            .yielded => |results| {
                // Discard yielded values; callers pass results via continuation context.
                c.lua_settop(thread.state, -results - 1);
                return .yielded;
            },
            .err => {
                c.lua_xmove(thread.state, self.main, 1);
                c.lua_pushcclosure(self.main, threadTraceback, 0);
                c.lua_pushvalue(self.main, -2);
                c.lua_pushlightuserdata(self.main, thread.state);
                // Keep the raw error if building a traceback fails.
                if (c.lua_pcallk(self.main, 2, 1, 0, 0, null) == c.LUA_OK) {
                    c.lua_copy(self.main, -1, -2);
                }
                c.lua_settop(self.main, -2);
                return error.Lua;
            },
        }
    }

    fn threadTraceback(state: ?State) callconv(.c) c_int {
        const thread: State = @ptrCast(c.lua_touserdata(state, 2).?);
        const message = c.luaL_tolstring(state, 1, null);
        c.luaL_traceback(state, thread, message, 0);
        return 1;
    }

    const wrap_stop_lua =
        \\do
        \\  local checked, waits, resume, wrap = ...
        \\  local raw_pcall, raw_xpcall = pcall, xpcall
        \\  function pcall(...) return checked(raw_pcall(...)) end
        \\  function xpcall(...) return checked(raw_xpcall(...)) end
        \\  local status, close = coroutine.status, coroutine.close
        \\  coroutine.resume, coroutine.wrap = resume, wrap
        \\  function coroutine.status(co)
        \\    if waits(co) then return "normal" end
        \\    return status(co)
        \\  end
        \\  function coroutine.close(...)
        \\    if waits((...)) then error("cannot close a normal coroutine", 2) end
        \\    return close(...)
        \\  end
        \\end
    ;

    fn setUpWith(self: *Vm, libs: c_int, comptime limits: []const u8) void {
        const state = self.state;
        c.luaL_openselectedlibs(state, libs, 0);
        _ = c.luaL_newmetatable(state, array_key);
        pushNull(state);
        c.lua_createtable(state, 0, 1);
        c.lua_pushcclosure(state, lightToString, 0);
        c.lua_setfield(state, -2, "__tostring");
        _ = c.lua_setmetatable(state, -2);
        c.lua_settop(state, 0);
        const full = limits ++ "\n" ++ wrap_stop_lua;
        if (c.luaL_loadbufferx(state, full, full.len, "=jig", "t") != c.LUA_OK) {
            _ = c.lua_error(state);
        }
        const functions = [_]c.lua_CFunction{ raiseStop, luaWaits, luaResume, luaWrap };
        for (functions) |function| c.lua_pushcclosure(state, function, 0);
        c.lua_callk(state, functions.len, 0, 0, null);
    }

    /// Whether `state` yielded to wait. Only the code that it yielded to may
    /// resume it then.
    fn waits(state: State) *bool {
        const space: [*]u8 = @ptrCast(state);
        return @ptrCast(space - c.LUA_EXTRASPACE);
    }

    /// Yields `state` and the coroutines that resumed it to the caller of
    /// `resumeThread`. Requires `canWait`.
    pub fn yieldToWait(state: State, k: c.lua_KFunction, context: c.lua_KContext) c_int {
        waits(state).* = true;
        return c.lua_yieldk(state, 0, context, k);
    }

    /// Returns whether `state` runs in `thread`, directly or in nested
    /// coroutines, and all of them can yield.
    pub fn canWait(self: *const Vm, state: State, thread: Thread) bool {
        if (c.lua_isyieldable(state) == 0) return false;
        var outermost = state;
        var next = self.resumed;
        while (next) |nested| : (next = nested.outer) {
            if (c.lua_isyieldable(nested.from) == 0) return false;
            outermost = nested.from;
        }
        return outermost == thread.state;
    }

    const Nested = union(enum) {
        /// Number of values that the coroutine returned or yielded, on top of the caller's stack.
        values: c_int,
        /// The error is on top of the caller's stack.
        failed,
        waits,
    };

    /// Moves `args` values from `state` to `co` and resumes `co`.
    fn resumeNested(state: State, co: State, args: c_int) Nested {
        const self = of(state);
        if (waits(co).*) {
            _ = c.lua_pushstring(state, "cannot resume non-suspended coroutine");
            return .failed;
        }
        if (c.lua_checkstack(co, args) == 0) {
            _ = c.lua_pushstring(state, "too many arguments to resume");
            return .failed;
        }
        c.lua_xmove(state, co, args);
        const nested: Resume = .{ .from = state, .outer = self.resumed };
        self.resumed = &nested;
        var values: c_int = 0;
        const status = c.lua_resume(co, state, args, &values);
        self.resumed = nested.outer;
        if (status != c.LUA_OK and status != c.LUA_YIELD) {
            c.lua_xmove(co, state, 1);
            return .failed;
        }
        if (status == c.LUA_YIELD and waits(co).*) {
            std.debug.assert(values == 0);
            return .waits;
        }
        if (c.lua_checkstack(state, values + 1) == 0) {
            c.lua_settop(co, -values - 1);
            _ = c.lua_pushstring(state, "too many results to resume");
            return .failed;
        }
        c.lua_xmove(co, state, values);
        return .{ .values = values };
    }

    fn luaWaits(state_or_null: ?State) callconv(.c) c_int {
        const state = state_or_null orelse return 0;
        const co = c.lua_tothread(state, 1);
        c.lua_pushboolean(state, @intFromBool(if (co) |thread| waits(thread).* else false));
        return 1;
    }

    /// `coroutine.resume`
    fn luaResume(state_or_null: ?State) callconv(.c) c_int {
        const state = state_or_null orelse return 0;
        const co = c.lua_tothread(state, 1) orelse return c.luaL_typeerror(state, 1, "thread");
        return finishResume(state, resumeNested(state, co, c.lua_gettop(state) - 1));
    }

    fn continueResume(state_or_null: ?State, _: c_int, _: c.lua_KContext) callconv(.c) c_int {
        const state = state_or_null orelse return 0;
        const co = c.lua_tothread(state, 1) orelse return 0;
        waits(co).* = false;
        return finishResume(state, resumeNested(state, co, 0));
    }

    fn finishResume(state: State, nested: Nested) c_int {
        const values = switch (nested) {
            .waits => return yieldToWait(state, continueResume, 0),
            .values => |count| count,
            .failed => 1,
        };
        of(state).raiseIfStopped(state);
        c.lua_pushboolean(state, @intFromBool(nested != .failed));
        c.lua_rotate(state, -values - 1, 1);
        return values + 1;
    }

    /// `coroutine.wrap`
    fn luaWrap(state_or_null: ?State) callconv(.c) c_int {
        const state = state_or_null orelse return 0;
        c.luaL_checktype(state, 1, c.LUA_TFUNCTION);
        const co = c.lua_newthread(state) orelse return 0;
        c.lua_pushvalue(state, 1);
        c.lua_xmove(state, co, 1);
        c.lua_pushcclosure(state, luaWrapped, 1);
        return 1;
    }

    fn luaWrapped(state_or_null: ?State) callconv(.c) c_int {
        const state = state_or_null orelse return 0;
        const co = c.lua_tothread(state, c.lua_upvalueindex(1)) orelse return 0;
        return finishWrapped(state, co, resumeNested(state, co, c.lua_gettop(state)));
    }

    fn continueWrapped(state_or_null: ?State, _: c_int, _: c.lua_KContext) callconv(.c) c_int {
        const state = state_or_null orelse return 0;
        const co = c.lua_tothread(state, c.lua_upvalueindex(1)) orelse return 0;
        waits(co).* = false;
        return finishWrapped(state, co, resumeNested(state, co, 0));
    }

    fn finishWrapped(state: State, co: State, nested: Nested) c_int {
        switch (nested) {
            .waits => return yieldToWait(state, continueWrapped, 0),
            .values => |count| return count,
            .failed => {},
        }
        var status = c.lua_status(co);
        if (status != c.LUA_OK and status != c.LUA_YIELD) {
            status = c.lua_closethread(co, state);
            c.lua_xmove(co, state, 1);
        }
        if (status != c.LUA_ERRMEM and c.lua_type(state, -1) == c.LUA_TSTRING) {
            c.luaL_where(state, 1);
            c.lua_rotate(state, -2, 1);
            c.lua_concat(state, 2);
        }
        return c.lua_error(state);
    }

    fn setUp(self: *Vm, _: *Vm) void {
        // Omit Lua's io library; extensions use jig.fs and jig.exec for direct access,
        // or ctx.tools for sandboxed access.
        self.setUpWith(~@as(c_int, c.LUA_IOLIBK),
            \\package.loadlib = nil
            \\package.cpath = ""
            \\package.searchers[4] = nil
            \\package.searchers[3] = nil
            \\os.execute, os.remove, os.rename, os.tmpname, os.exit = nil, nil, nil, nil, nil
        );
    }

    fn setUpSandboxed(self: *Vm, _: *Vm) void {
        const libs =
            c.LUA_GLIBK | c.LUA_STRLIBK | c.LUA_TABLIBK | c.LUA_MATHLIBK | c.LUA_UTF8LIBK | c.LUA_COLIBK;
        self.setUpWith(libs,
            \\dofile, loadfile, warn = nil, nil, nil
            \\do
            \\  local raw_load = load
            \\  function load(chunk, chunkname, mode, env)
            \\    if mode ~= nil and mode ~= "t" then error("binary chunks are not allowed", 2) end
            \\    if env ~= nil then return raw_load(chunk, chunkname, "t", env) end
            \\    return raw_load(chunk, chunkname, "t")
            \\  end
            \\end
        );
    }

    /// Returns its arguments, or raises the stop error again when Lua code
    /// caught it. A loop around `pcall` would otherwise never stop.
    fn raiseStop(state: ?State) callconv(.c) c_int {
        const self = of(state.?);
        if (self.stopNow()) |stop| self.raise(state.?, stop);
        return c.lua_gettop(state);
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
        std.debug.assert(held <= self.used);
        const base = self.used - held;
        std.debug.assert(base <= self.limit);
        if (new_size > held and new_size > self.limit - base) {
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

    /// Returns an `Allocator` whose allocations count against the VM's memory limit.
    pub fn allocator(self: *Vm) Allocator {
        return .{
            .ptr = self,
            .vtable = &allocator_vtable,
        };
    }

    const allocator_vtable: Allocator.VTable = .{
        .alloc = zigAlloc,
        .resize = zigResize,
        .remap = zigRemap,
        .free = zigFree,
    };

    fn zigAlloc(ctx: *anyopaque, len: usize, align_val: std.mem.Alignment, ret_addr: usize) ?[*]u8 {
        const self: *Vm = @ptrCast(@alignCast(ctx));
        std.debug.assert(self.used <= self.limit);
        if (len > self.limit - self.used) return null;
        const ptr = self.gpa.rawAlloc(len, align_val, ret_addr) orelse return null;
        self.used += len;
        return ptr;
    }

    fn zigResize(
        ctx: *anyopaque,
        memory: []u8,
        align_val: std.mem.Alignment,
        new_len: usize,
        ret_addr: usize,
    ) bool {
        const self: *Vm = @ptrCast(@alignCast(ctx));
        std.debug.assert(memory.len <= self.used);
        if (new_len > memory.len and new_len - memory.len > self.limit - self.used) return false;
        if (!self.gpa.rawResize(memory, align_val, new_len, ret_addr)) return false;
        self.used = self.used - memory.len + new_len;
        return true;
    }

    fn zigRemap(
        ctx: *anyopaque,
        memory: []u8,
        align_val: std.mem.Alignment,
        new_len: usize,
        ret_addr: usize,
    ) ?[*]u8 {
        const self: *Vm = @ptrCast(@alignCast(ctx));
        std.debug.assert(memory.len <= self.used);
        if (new_len > memory.len and new_len - memory.len > self.limit - self.used) return null;
        const ptr = self.gpa.rawRemap(memory, align_val, new_len, ret_addr) orelse return null;
        self.used = self.used - memory.len + new_len;
        return ptr;
    }

    fn zigFree(ctx: *anyopaque, memory: []u8, align_val: std.mem.Alignment, ret_addr: usize) void {
        const self: *Vm = @ptrCast(@alignCast(ctx));
        std.debug.assert(memory.len <= self.used);
        self.gpa.rawFree(memory, align_val, ret_addr);
        self.used -= memory.len;
    }

    /// Pushes a string of the bytes in Base64 `data`, which counts against the
    /// binary budget until it is collected. Pushes nothing and returns false
    /// if `data` is invalid.
    pub fn pushBase64(self: *Vm, state: State, data: []const u8) bool {
        const decoder = std.base64.standard.Decoder;
        const len = decoder.calcSizeForSlice(data) catch return false;
        takeBinaryRoom(self, state, len + 1);
        const bytes = self.gpa.allocSentinel(u8, len, 0) catch {
            self.binary_room += len + 1;
            outOfMemory(state);
        };
        decoder.decode(bytes, data) catch {
            _ = freeBinary(self, bytes.ptr, len + 1, 0);
            return false;
        };
        _ = c.lua_pushexternalstring(state, bytes.ptr, len, freeBinary, self);
        return true;
    }

    /// Lua calls this when it collects the string, and when it cannot create it.
    fn freeBinary(ud: ?*anyopaque, ptr: ?*anyopaque, size: usize, _: usize) callconv(.c) ?*anyopaque {
        const self: *Vm = @ptrCast(@alignCast(ud orelse return null));
        const bytes: [*]u8 = @ptrCast(ptr orelse return null);
        self.gpa.rawFree(bytes[0..size], .of(u8), @returnAddress());
        self.binary_room += size;
        return null;
    }

    fn checkAbort(state: ?State, _: [*c]c.lua_Debug) callconv(.c) void {
        const self = of(state.?);
        if (self.hook_cost) |cost| self.io.sleep(cost, .awake) catch |err| switch (err) {
            error.Canceled => {
                self.io.recancel();
                self.raise(state.?, .interrupted);
            },
        };
        const stop = self.stopNow() orelse return;
        self.raise(state.?, stop);
    }

    /// Raises the stop error if the running code must stop now.
    pub fn raiseIfStopped(self: *Vm, state: State) void {
        const stop = self.stopNow() orelse return;
        self.raise(state, stop);
    }

    fn raise(self: *Vm, state: State, why: Stop) void {
        self.stopped = why;
        _ = c.lua_pushstring(state, switch (why) {
            .interrupted => "interrupted",
            .timed_out => "timed out",
        });
        _ = c.lua_error(state);
    }

    fn stopNow(self: *const Vm) ?Stop {
        if (self.abort) |abort| {
            if (abort.isSet()) return .interrupted;
        }
        if (self.cancel) |cancel| {
            if (cancel.isSet()) return .interrupted;
        }
        const deadline = self.deadline orelse return null;
        const left = Io.Timestamp.now(self.io, .awake).durationTo(deadline);
        if (left.nanoseconds > 0) return null;
        return .timed_out;
    }

    pub fn of(state: State) *Vm {
        var ud: ?*anyopaque = null;
        _ = c.lua_getallocf(state, &ud);
        return @ptrCast(@alignCast(ud.?));
    }

    /// Runs `body` under `lua_pcall` so Lua errors do not abort the process.
    /// Because a Lua error skips `defer` in `body`, allocate through an arena.
    /// Restores the stack on success or pushes the error message on failure.
    pub fn protect(self: *Vm, comptime T: type, comptime body: fn (vm: *Vm, arg: *T) void, arg: *T) Error!void {
        const Trampoline = struct {
            fn run(state: ?State) callconv(.c) c_int {
                const given: *T = @ptrCast(@alignCast(c.lua_touserdata(state, 1).?));
                c.lua_settop(state, 0);
                body(of(state.?), given);
                return 0;
            }
        };
        // Lua guarantees LUA_MINSTACK (20) free slots on entry.
        c.lua_pushcclosure(self.state, Trampoline.run, 0);
        c.lua_pushlightuserdata(self.state, arg);
        try self.call(1, 0);
    }

    /// Calls the function below `args` arguments via `lua_pcall`, attaching a
    /// traceback on error.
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

    /// Compiles and executes `source`, using `name` in error messages.
    pub fn run(self: *Vm, source: []const u8, name: [:0]const u8) Error!void {
        if (c.luaL_loadbufferx(self.state, source.ptr, source.len, name.ptr, "t") != c.LUA_OK) {
            return error.Lua;
        }
        try self.call(0, 0);
    }

    /// Pops and returns the last error message without its traceback. Valid
    /// until the next VM call.
    pub fn takeMessage(self: *Vm) []const u8 {
        const full = self.takeError();
        return std.mem.sliceTo(full, '\n');
    }

    /// Pops and returns the last error message with its traceback. Valid until
    /// the next VM call.
    pub fn takeError(self: *Vm) []const u8 {
        const text = string(self.state, -1) orelse "error";
        // Popped Lua strings remain alive until the next GC cycle, and no Lua code runs before callers copy.
        c.lua_settop(self.state, -2);
        return text;
    }
};

/// Returns the string or number at `index` as bytes, or null for other types.
pub fn string(state: State, index: c_int) ?[]const u8 {
    var len: usize = 0;
    const ptr = c.lua_tolstring(state, index, &len) orelse return null;
    return ptr[0..len];
}

pub fn pushString(state: State, text: []const u8) void {
    _ = c.lua_pushlstring(state, text.ptr, text.len);
}

pub fn checkString(state: State, index: c_int) []const u8 {
    var len: usize = 0;
    return c.luaL_checklstring(state, index, &len)[0..len];
}

pub fn outOfMemory(state: State) noreturn {
    raise(state, "out of memory", .{});
}

/// Pushes a Zig value onto the Lua stack as its Lua equivalent: booleans,
/// numbers, strings, enums (as tag names), optionals (`nil` when null),
/// slices (1-based array tables), and structs (keyed tables omitting null
/// optional fields).
pub fn push(state: State, value: anytype) void {
    const T = @TypeOf(value);
    if (T == std.json.Value) {
        if (value == .null) c.lua_pushnil(state) else pushJson(state, value);
        return;
    }
    switch (@typeInfo(T)) {
        .null => c.lua_pushnil(state),
        .bool => c.lua_pushboolean(state, @intFromBool(value)),
        .int, .comptime_int => c.lua_pushinteger(state, @intCast(value)),
        .float, .comptime_float => c.lua_pushnumber(state, @floatCast(value)),
        .@"enum" => pushString(state, @tagName(value)),
        .optional => if (value) |inner| push(state, inner) else c.lua_pushnil(state),
        .pointer => |ptr| switch (ptr.size) {
            .slice => if (ptr.child == u8) {
                pushString(state, value);
            } else {
                createArray(state, value.len);
                for (value, 1..) |item, index| {
                    push(state, item);
                    c.lua_rawseti(state, -2, @intCast(index));
                }
            },
            .one => switch (@typeInfo(ptr.child)) {
                .array => |arr| if (arr.child == u8) pushString(state, value) else push(state, value[0..]),
                else => push(state, value.*),
            },
            else => @compileError("lua.push does not support " ++ @typeName(T)),
        },
        .@"struct" => |info| {
            c.lua_createtable(state, 0, info.field_names.len);
            inline for (info.field_names, info.field_types) |name, FieldType| {
                const field_value = @field(value, name);
                if (@typeInfo(FieldType) == .optional) {
                    if (field_value) |inner| {
                        push(state, inner);
                        c.lua_setfield(state, -2, name);
                    }
                } else {
                    push(state, field_value);
                    c.lua_setfield(state, -2, name);
                }
            }
        },
        else => @compileError("lua.push does not support " ++ @typeName(T)),
    }
}

/// Takes `len` bytes from the binary budget, after a collection if needed.
/// Raises when the budget is used up.
fn takeBinaryRoom(vm: *Vm, state: State, len: usize) void {
    if (len > vm.binary_room) _ = c.lua_gc(state, c.LUA_GCCOLLECT);
    if (len > vm.binary_room) raise(state, "too much binary data is in use", .{});
    vm.binary_room -= len;
}

pub fn raise(state: State, comptime format: []const u8, args: anytype) noreturn {
    var buffer: [512]u8 = undefined;
    var writer: Io.Writer = .fixed(&buffer);
    writer.print(format, args) catch |err| switch (err) {
        error.WriteFailed => {},
    };
    c.luaL_where(state, 1);
    pushString(state, writer.buffered());
    c.lua_concat(state, 2);
    _ = c.lua_error(state);
    unreachable;
}

/// Creates a 1-based array table with space for `len` elements and marks it so
/// `jig.json.encode` serializes it as `[]` even when empty.
pub fn createArray(state: State, len: usize) void {
    c.lua_createtable(state, @intCast(@min(len, std.math.maxInt(c_int))), 0);
    markArray(state, -1);
}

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

/// Pushes the `jig.json.null` sentinel (lightuserdata `null`).
pub fn pushNull(state: State) void {
    c.lua_pushlightuserdata(state, null);
}

/// Whether the value at `index` is the `jig.json.null` sentinel.
pub fn isNull(state: State, index: c_int) bool {
    return c.lua_type(state, index) == c.LUA_TLIGHTUSERDATA and c.lua_touserdata(state, index) == null;
}

fn lightToString(state_or_null: ?State) callconv(.c) c_int {
    const state = state_or_null orelse return 0;
    if (isNull(state, 1)) {
        pushString(state, "null");
    } else {
        var buffer: [64]u8 = undefined;
        const address = @intFromPtr(c.lua_touserdata(state, 1));
        pushString(state, std.mem.print(&buffer, "userdata: 0x{x}", .{address}) catch "userdata");
    }
    return 1;
}

/// Marks the null fields of `object` on the table at the top of the stack. Each
/// one reads as nil and is encoded as null until a script assigns it.
fn markNulls(state: State, object: std.json.ObjectMap, count: usize) void {
    c.lua_createtable(state, 0, 2);
    c.lua_createtable(state, 0, @intCast(@min(count, std.math.maxInt(c_int))));
    var entries = object.iterator();
    while (entries.next()) |entry| {
        if (entry.value_ptr.* != .null) continue;
        pushString(state, entry.key_ptr.*);
        c.lua_pushboolean(state, 1);
        c.lua_rawset(state, -3);
    }
    c.lua_setfield(state, -2, nulls_key);
    c.lua_pushcclosure(state, assignNull, 0);
    c.lua_setfield(state, -2, "__newindex");
    _ = c.lua_setmetatable(state, -2);
}

/// Pushes the set of marked null keys of the value at `index`, or pushes nothing
/// and returns false.
pub fn pushNullKeys(state: State, index: c_int) bool {
    if (c.lua_getmetatable(state, index) == 0) return false;
    pushString(state, nulls_key);
    if (c.lua_rawget(state, -2) != c.LUA_TTABLE) {
        c.lua_settop(state, -3);
        return false;
    }
    c.lua_copy(state, -1, -2);
    c.lua_settop(state, -2);
    return true;
}

/// The `__newindex` of a table with marked null fields.
fn assignNull(state_or_null: ?State) callconv(.c) c_int {
    const state = state_or_null orelse return 0;
    c.luaL_checktype(state, 1, c.LUA_TTABLE);
    c.lua_settop(state, 3);
    if (c.lua_type(state, 2) == c.LUA_TSTRING and pushNullKeys(state, 1)) {
        c.lua_pushvalue(state, 2);
        c.lua_pushnil(state);
        c.lua_rawset(state, -3);
        c.lua_settop(state, 3);
    }
    c.lua_rawset(state, 1);
    return 0;
}

const json_depth_max = 64;

/// Pushes JSON `value` onto the Lua stack, marking arrays. A null field of an
/// object reads as nil and is encoded as null until it is assigned. Any other
/// null is `jig.json.null`. Raises on OOM or nesting deeper than
/// `json_depth_max`.
pub fn pushJson(state: State, value: std.json.Value) void {
    pushJsonDepth(state, value, 0);
}

/// Sets field `name` of the table at the top of the stack to `value`. A null
/// leaves the field nil.
pub fn setJson(state: State, name: [*:0]const u8, value: std.json.Value) void {
    if (value == .null) return;
    pushJson(state, value);
    c.lua_setfield(state, -2, name);
}

/// The value of `text`, which must be JSON. Raises on OOM.
pub fn parseJson(state: State, arena: Allocator, text: []const u8) std.json.Value {
    return std.json.parseFromSliceLeaky(std.json.Value, arena, text, .{}) catch |err| switch (err) {
        error.OutOfMemory => outOfMemory(state),
        else => unreachable,
    };
}

/// Decodes a JSON text slice onto the Lua stack.
pub fn pushJsonText(state: State, arena: Allocator, text: []const u8) void {
    pushJson(state, parseJson(state, arena, text));
}

pub const VarOptions = struct {
    agent: ?[]const u8 = null,
    persist: bool = false,
};

/// Parses the optional options table of `jig.vars.set(name, value, opts?)`.
pub fn parseVarOptions(state: State, arena: Allocator, index: c_int, who: []const u8) VarOptions {
    return read(state, ?VarOptions, arena, index, .{ .call = who }) orelse .{};
}

/// Parses the optional `{ agent?: string }` table of `jig.vars.get` and `jig.vars.list`.
pub fn parseVarReadOptions(state: State, arena: Allocator, index: c_int, who: []const u8) ?[]const u8 {
    const Options = struct { agent: ?[]const u8 = null };
    const options = read(state, ?Options, arena, index, .{ .call = who }) orelse return null;
    return options.agent;
}

/// Pushes `result, err` for a tool call or message. `result` is the decoded
/// `details_json` value, or `text` when `details_json` is empty or invalid
/// JSON. A failure pushes `nil, text`.
pub fn pushToolResult(
    state: State,
    arena: Allocator,
    text: []const u8,
    details_json: []const u8,
    is_error: bool,
) void {
    if (is_error) {
        c.lua_pushnil(state);
    } else if (details_json.len == 0) {
        pushString(state, text);
    } else {
        const value = std.json.parseFromSliceLeaky(std.json.Value, arena, details_json, .{}) catch |err| switch (err) {
            error.OutOfMemory => outOfMemory(state),
            else => std.json.Value{ .string = text },
        };
        pushJson(state, value);
    }
    if (is_error) pushString(state, text) else c.lua_pushnil(state);
}

fn pushJsonDepth(state: State, value: std.json.Value, depth: u8) void {
    if (depth >= json_depth_max) raise(state, "the JSON value is nested too deep", .{});
    c.luaL_checkstack(state, 6, "the JSON value is nested too deep");
    switch (value) {
        .null => pushNull(state),
        .bool => |flag| c.lua_pushboolean(state, @intFromBool(flag)),
        .integer => |number| c.lua_pushinteger(state, number),
        .float => |number| c.lua_pushnumber(state, number),
        .number_string => |text| pushString(state, text),
        .string => |text| pushString(state, text),
        .array => |array| {
            c.lua_createtable(state, @intCast(@min(array.items.len, std.math.maxInt(c_int))), 0);
            markArray(state, -1);
            for (array.items, 1..) |item, position| {
                pushJsonDepth(state, item, depth + 1);
                c.lua_rawseti(state, -2, @intCast(position));
            }
        },
        .object => |object| {
            c.lua_createtable(state, 0, @intCast(@min(object.count(), std.math.maxInt(c_int))));
            var nulls: usize = 0;
            var entries = object.iterator();
            while (entries.next()) |entry| {
                if (entry.value_ptr.* == .null) {
                    nulls += 1;
                    continue;
                }
                pushString(state, entry.key_ptr.*);
                pushJsonDepth(state, entry.value_ptr.*, depth + 1);
                c.lua_rawset(state, -3);
            }
            if (nulls > 0) markNulls(state, object, nulls);
        },
    }
}

pub const EncodeError = error{
    /// `Encoder.problem` describes the problem.
    Unsupported,
    WriteFailed,
};

/// Binary data held outside the memory of the VM. A script passes it on but
/// does not read it.
pub const Binary = struct {
    media_type: []const u8,
    /// The bytes in Base64.
    data: []const u8,

    const meta = "jig.binary";

    const Box = struct { value: ?Binary };

    /// Pushes a copy of `value` that counts against the binary budget until it
    /// is collected. Raises when the budget is used up.
    pub fn push(state: State, value: Binary) void {
        const vm = Vm.of(state);
        const gpa = vm.gpa;
        const raw = c.lua_newuserdatauv(state, @sizeOf(Box), 0) orelse outOfMemory(state);
        const box: *Box = @ptrCast(@alignCast(raw));
        box.* = .{ .value = null };
        if (c.luaL_newmetatable(state, meta) != 0) {
            c.lua_pushcclosure(state, release, 0);
            c.lua_setfield(state, -2, "__gc");
            c.lua_pushcclosure(state, toString, 0);
            c.lua_setfield(state, -2, "__tostring");
            c.lua_pushboolean(state, 0);
            c.lua_setfield(state, -2, "__metatable");
        }
        _ = c.lua_setmetatable(state, -2);
        takeBinaryRoom(vm, state, value.data.len);
        const media_type = gpa.dupe(u8, value.media_type) catch {
            vm.binary_room += value.data.len;
            outOfMemory(state);
        };
        const data = gpa.dupe(u8, value.data) catch {
            gpa.free(media_type);
            vm.binary_room += value.data.len;
            outOfMemory(state);
        };
        box.value = .{ .media_type = media_type, .data = data };
        vm.holds_binary = true;
    }

    pub fn at(state: State, index: c_int) ?Binary {
        const raw = c.luaL_testudata(state, index, meta) orelse return null;
        const box: *Box = @ptrCast(@alignCast(raw));
        return box.value;
    }

    /// The type and size, such as `[image/png, 14 bytes]`.
    pub fn describe(self: Binary, buffer: []u8) []const u8 {
        const size = std.base64.standard.Decoder.calcSizeForSlice(self.data) catch self.data.len;
        return std.mem.print(buffer, "[{s}, {d} bytes]", .{ self.media_type, size }) catch "[binary data]";
    }

    fn release(state_or_null: ?State) callconv(.c) c_int {
        const state = state_or_null orelse return 0;
        const box: *Box = @ptrCast(@alignCast(c.lua_touserdata(state, 1) orelse return 0));
        const value = box.value orelse return 0;
        box.value = null;
        const vm = Vm.of(state);
        vm.binary_room += value.data.len;
        vm.gpa.free(value.media_type);
        vm.gpa.free(value.data);
        return 0;
    }

    fn toString(state_or_null: ?State) callconv(.c) c_int {
        const state = state_or_null orelse return 0;
        var buffer: [128]u8 = undefined;
        const value = at(state, 1) orelse return 0;
        pushString(state, value.describe(&buffer));
        return 1;
    }
};

/// Writes Lua values as JSON.
pub const Encoder = struct {
    json: std.json.Stringify,
    problem: []const u8 = "",
    /// Writes values that hold binary data as text. Null rejects them.
    binary: ?BinaryText = null,

    pub const BinaryText = struct {
        ctx: *anyopaque,
        /// Returns null if the value at `index` has no text form.
        text: *const fn (ctx: *anyopaque, state: State, index: c_int) Allocator.Error!?[]const u8,
    };

    const max_depth = 64;

    pub fn init(writer: *Io.Writer) Encoder {
        return .{ .json = .{ .writer = writer } };
    }

    /// Encodes the Lua value at `index`. Tables with key `[1]` or the array
    /// marker encode as arrays; all other tables (including empty ones) encode
    /// as JSON objects, with their marked null fields.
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
                if (!std.unicode.utf8ValidateSlice(text)) {
                    return self.fail("a string that is not UTF-8 has no JSON form");
                }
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
                if (c.lua_checkstack(state, 6) == 0) {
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
                try self.nulls(state, index);
                try self.json.endObject();
            },
            c.LUA_TUSERDATA => {
                if (self.binary) |form| {
                    const text = form.text(form.ctx, state, index) catch return error.WriteFailed;
                    if (text) |shown| return self.json.write(shown);
                }
                if (Binary.at(state, index) != null) return self.fail("binary data has no JSON form");
                return self.fail(content.noJsonForm(state, index) orelse "a userdata has no JSON form");
            },
            else => return self.fail("a function, a thread or a userdata has no JSON form"),
        }
    }

    fn nulls(self: *Encoder, state: State, index: c_int) EncodeError!void {
        const top = c.lua_gettop(state);
        if (!pushNullKeys(state, index)) return;
        defer c.lua_settop(state, top);
        const keys = c.lua_gettop(state);
        c.lua_pushnil(state);
        while (c.lua_next(state, keys) != 0) {
            c.lua_settop(state, -2);
            if (c.lua_type(state, -1) != c.LUA_TSTRING) continue;
            const key = string(state, -1) orelse continue;
            c.lua_pushvalue(state, -1);
            const assigned = c.lua_rawget(state, index) != c.LUA_TNIL;
            c.lua_settop(state, -2);
            if (assigned) continue;
            if (!std.unicode.utf8ValidateSlice(key)) return self.fail("a key that is not UTF-8 has no JSON form");
            try self.json.objectField(key);
            try self.json.write(null);
        }
    }

    fn fail(self: *Encoder, problem: []const u8) EncodeError {
        self.problem = problem;
        return error.Unsupported;
    }
};

const LimitedJsonWriter = struct {
    arena: Allocator,
    limit: usize,
    buf: std.ArrayList(u8) = .empty,
    exceeded: bool = false,
    oom: bool = false,
    writer: Io.Writer,

    fn init(arena: Allocator, limit: usize) LimitedJsonWriter {
        return .{
            .arena = arena,
            .limit = limit,
            .writer = .{ .vtable = &.{ .drain = drain }, .buffer = &.{} },
        };
    }

    fn drain(w: *Io.Writer, data: []const []const u8, splat: usize) Io.Writer.Error!usize {
        const self: *LimitedJsonWriter = @fieldParentPtr("writer", w);
        var total: usize = 0;
        const head = data[0 .. data.len - 1];
        for (head) |slice| {
            try self.append(slice);
            total += slice.len;
        }
        const pattern = data[data.len - 1];
        if (pattern.len > 0 and splat > 0) {
            for (0..splat) |_| {
                try self.append(pattern);
                total += pattern.len;
            }
        }
        return total;
    }

    fn append(self: *LimitedJsonWriter, slice: []const u8) Io.Writer.Error!void {
        if (slice.len > self.limit - self.buf.items.len) {
            self.exceeded = true;
            return error.WriteFailed;
        }
        self.buf.appendSlice(self.arena, slice) catch {
            self.oom = true;
            return error.WriteFailed;
        };
    }
};

/// Encodes the Lua value at `index` to JSON in `arena`. On `error.Unsupported`,
/// writes the offending type or reason to `problem`.
pub fn toJson(
    arena: Allocator,
    state: State,
    index: c_int,
    problem: *[]const u8,
) error{ OutOfMemory, Unsupported }![]const u8 {
    var out: Io.Writer.Allocating = .init(arena);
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

/// Encodes the Lua value at `index` to JSON in `arena`, failing with
/// `error.LimitExceeded` if the encoded output exceeds `max_bytes`.
pub fn toJsonLimited(
    arena: Allocator,
    state: State,
    index: c_int,
    max_bytes: usize,
    problem: *[]const u8,
) error{ OutOfMemory, Unsupported, LimitExceeded }![]const u8 {
    var out: LimitedJsonWriter = .init(arena, max_bytes);
    var encoder: Encoder = .init(&out.writer);
    encoder.write(state, index) catch |err| switch (err) {
        error.WriteFailed => {
            if (out.exceeded) return error.LimitExceeded;
            return error.OutOfMemory;
        },
        error.Unsupported => {
            problem.* = encoder.problem;
            return error.Unsupported;
        },
    };
    return out.buf.items;
}

/// The functions of the `jig.json` table.
pub const json_functions = .{
    .{ "encode", jsonEncode },
    .{ "decode", jsonDecode },
    .{ "array", jsonArray },
    .{ "isnull", jsonIsNull },
};

/// Pushes a `jig.json` table with the functions and `null`.
pub fn pushJsonTable(state: State) void {
    c.lua_createtable(state, 0, json_functions.len + 1);
    inline for (json_functions) |entry| {
        c.lua_pushcclosure(state, entry[1], 0);
        c.lua_setfield(state, -2, entry[0]);
    }
    pushNull(state);
    c.lua_setfield(state, -2, "null");
}

/// `jig.json.encode`.
pub fn jsonEncode(state_or_null: ?State) callconv(.c) c_int {
    const state = state_or_null.?;
    c.luaL_checkany(state, 1);
    const vm = Vm.of(state);
    var out: Io.Writer.Allocating = .init(vm.allocator());
    var encoder: Encoder = .init(&out.writer);
    var buffer: [128]u8 = undefined;
    encoder.binary = .{ .ctx = &buffer, .text = struct {
        fn text(ctx: *anyopaque, at: State, index: c_int) Allocator.Error!?[]const u8 {
            const space: *[128]u8 = @ptrCast(ctx);
            const value = Binary.at(at, index) orelse return null;
            return value.describe(space);
        }
    }.text };
    encoder.write(state, 1) catch |err| {
        out.deinit();
        return switch (err) {
            error.WriteFailed => outOfMemory(state),
            error.Unsupported => raise(state, "jig.json.encode: {s}", .{encoder.problem}),
        };
    };
    if (c.lua_checkstack(state, 2) == 0) {
        out.deinit();
        return raise(state, "not enough stack space", .{});
    }
    const Push = struct {
        bytes: []const u8,
        const Self = @This();
        fn run(s: ?State) callconv(.c) c_int {
            const payload: *const Self = @ptrCast(@alignCast(c.lua_touserdata(s, 1).?));
            pushString(s.?, payload.bytes);
            return 1;
        }
    };
    var payload: Push = .{ .bytes = out.written() };
    c.lua_pushcclosure(state, Push.run, 0);
    c.lua_pushlightuserdata(state, &payload);
    const status = c.lua_pcallk(state, 1, 1, 0, 0, null);
    out.deinit();
    if (status != c.LUA_OK) return c.lua_error(state);
    return 1;
}

fn jsonDecode(state_or_null: ?State) callconv(.c) c_int {
    const state = state_or_null.?;
    var len: usize = 0;
    const text = c.luaL_checklstring(state, 1, &len)[0..len];
    const vm = Vm.of(state);
    var scratch: std.heap.ArenaAllocator = .init(vm.allocator());
    var value = std.json.parseFromSliceLeaky(std.json.Value, scratch.allocator(), text, .{}) catch |err| {
        scratch.deinit();
        return switch (err) {
            error.OutOfMemory => outOfMemory(state),
            else => raise(state, "jig.json.decode: the text is not JSON", .{}),
        };
    };
    if (c.lua_checkstack(state, 2) == 0) {
        scratch.deinit();
        return raise(state, "not enough stack space", .{});
    }
    const Push = struct {
        fn run(s: ?State) callconv(.c) c_int {
            const ptr: *const std.json.Value = @ptrCast(@alignCast(c.lua_touserdata(s, 1).?));
            pushJson(s.?, ptr.*);
            return 1;
        }
    };
    c.lua_pushcclosure(state, Push.run, 0);
    c.lua_pushlightuserdata(state, &value);
    const status = c.lua_pcallk(state, 1, 1, 0, 0, null);
    scratch.deinit();
    if (status != c.LUA_OK) return c.lua_error(state);
    return 1;
}

fn jsonIsNull(state_or_null: ?State) callconv(.c) c_int {
    const state = state_or_null orelse return 0;
    c.luaL_checktype(state, 1, c.LUA_TTABLE);
    c.luaL_checkany(state, 2);
    c.lua_settop(state, 2);
    c.lua_pushvalue(state, 2);
    const kind = c.lua_rawget(state, 1);
    var found = isNull(state, -1);
    if (kind == c.LUA_TNIL and pushNullKeys(state, 1)) {
        c.lua_pushvalue(state, 2);
        found = c.lua_rawget(state, -2) != c.LUA_TNIL;
    }
    c.lua_pushboolean(state, @intFromBool(found));
    return 1;
}

fn jsonArray(state_or_null: ?State) callconv(.c) c_int {
    const state = state_or_null.?;
    if (c.lua_type(state, 1) <= c.LUA_TNIL) {
        c.lua_settop(state, 0);
        c.lua_createtable(state, 0, 0);
    } else {
        c.luaL_checktype(state, 1, c.LUA_TTABLE);
        c.lua_settop(state, 1);
    }
    markArray(state, 1);
    return 1;
}

const testing = std.testing;

const megabyte = 1024 * 1024;

test "a VM runs Lua code and reports an error with its message" {
    var seeds = helpers.Sim.seeds();
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = try sim.io(0);
        const vm = try Vm.create(testing.allocator, io, 16 * megabyte);
        defer vm.destroy();

        try vm.run("answer = 1 + 1", "=test");
        _ = c.lua_getglobal(vm.state, "answer");
        try testing.expectEqual(2, c.lua_tointegerx(vm.state, -1, null));
        c.lua_settop(vm.state, 0);

        try testing.expectError(error.Lua, vm.run("error('boom')", "=test"));
        try testing.expectEqualStrings("test:1: boom", vm.takeMessage());
        try testing.expectError(error.Lua, vm.run("x = = 1", "=test"));
        try testing.expectStringStartsWith(vm.takeMessage(), "test:1:");
        try testing.expectEqual(0, c.lua_gettop(vm.state));

        try vm.run("answer = answer + 1", "=test");
    }
}

test "an error carries a traceback after its first line" {
    var seeds = helpers.Sim.seeds();
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = try sim.io(0);
        const vm = try Vm.create(testing.allocator, io, 16 * megabyte);
        defer vm.destroy();
        try testing.expectError(error.Lua, vm.run("local function inner() error('deep') end\ninner()", "=test"));
        const full = vm.takeError();
        try testing.expectStringStartsWith(full, "test:1: deep\nstack traceback:");
        try testing.expect(std.mem.find(u8, full, "inner") != null);
    }
}

test "Lua stdlibs exclude io/os and block loading C modules" {
    const vm = try Vm.create(testing.allocator, testing.io, 16 * megabyte);
    defer vm.destroy();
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
    , "=test");
}

test "memory-limit error leaves Lua VM usable" {
    var seeds = helpers.Sim.seeds();
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = try sim.io(0);
        const vm = try Vm.create(testing.allocator, io, 512 * 1024);
        defer vm.destroy();
        const grow = "local t = {} for i = 1, 1e9 do t[i] = string.rep('x', 1000) .. i end";
        try testing.expectError(error.Lua, vm.run(grow, "=test"));
        try testing.expect(std.mem.find(u8, vm.takeMessage(), "not enough memory") != null);
        try testing.expect(vm.used <= vm.limit);
        try vm.run("collectgarbage() assert(1 + 1 == 2)", "=test");
    }
}

test "a loop without an end stops soon after the interrupt" {
    var seeds = helpers.Sim.seeds();
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = try sim.io(0);
        const vm = try Vm.create(testing.allocator, io, 16 * megabyte);
        defer vm.destroy();
        vm.hook_cost = .fromMicroseconds(10);
        var abort: Latch = .{};
        vm.abort = &abort;

        const Setter = struct {
            fn run(setter_io: Io, flag: *Latch) void {
                Io.sleep(setter_io, .fromMilliseconds(50), .awake) catch |err| switch (err) {
                    error.Canceled => return,
                };
                flag.set(setter_io);
            }
        };
        var setter = try io.concurrent(Setter.run, .{ io, &abort });
        defer setter.await(io);

        const started: Io.Timestamp = .now(io, .awake);
        try testing.expectError(error.Lua, vm.run("while true do end", "=test"));
        try testing.expectEqualStrings("interrupted", vm.takeMessage());
        try testing.expect(started.untilNow(io, .awake).nanoseconds < 5 * std.time.ns_per_s);

        abort.reset();
        try vm.run("local n = 0 for i = 1, 100000 do n = n + i end", "=test");
    }
}

fn waitForValue(state: ?State) callconv(.c) c_int {
    return c.lua_yieldk(state, 0, 0, null);
}

/// A thread of `vm` that will run `source`.
fn threadOf(vm: *Vm, source: []const u8) !Vm.Thread {
    const thread = try vm.newThread();
    try testing.expectEqual(c.LUA_OK, c.luaL_loadbufferx(thread.state, source.ptr, source.len, "=test", "t"));
    return thread;
}

test "a thread waits in a C function and goes on with the values that resume it" {
    var seeds = helpers.Sim.seeds();
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = try sim.io(0);
        const vm = try Vm.create(testing.allocator, io, 16 * megabyte);
        defer vm.destroy();
        c.lua_pushcclosure(vm.state, waitForValue, 0);
        c.lua_setglobal(vm.state, "wait");
        const thread = try threadOf(vm, "return wait() + 1");
        defer vm.release(thread);

        try testing.expectEqual(Vm.Resumed.yielded, try vm.resumeThread(thread, 0));
        try testing.expectEqual(vm.main, vm.state);
        c.lua_pushinteger(thread.state, 41);
        try testing.expectEqual(Vm.Resumed{ .finished = 1 }, try vm.resumeThread(thread, 1));
        try testing.expectEqual(42, c.lua_tointegerx(thread.state, -1, null));
    }
}

test "a thread that fails gives its message with a traceback, and the VM goes on" {
    var seeds = helpers.Sim.seeds();
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = try sim.io(0);
        const vm = try Vm.create(testing.allocator, io, 16 * megabyte);
        defer vm.destroy();
        const thread = try threadOf(vm, "local function inner() error('deep') end\ninner()");
        defer vm.release(thread);

        try testing.expectError(error.Lua, vm.resumeThread(thread, 0));
        const full = vm.takeError();
        try testing.expectStringStartsWith(full, "test:1: deep\nstack traceback:");
        try testing.expect(std.mem.find(u8, full, "inner") != null);
        try testing.expectEqual(vm.main, vm.state);
        try vm.run("answer = 1", "=test");
    }
}

test "a thread whose error cannot become text leaves the error for takeError" {
    var seeds = helpers.Sim.seeds();
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = try sim.io(0);
        const vm = try Vm.create(testing.allocator, io, 16 * megabyte);
        defer vm.destroy();
        const thread = try threadOf(vm, "error(setmetatable({}, { __tostring = function() error('no text') end }))");
        defer vm.release(thread);

        const top = c.lua_gettop(vm.main);
        try testing.expectError(error.Lua, vm.resumeThread(thread, 0));
        try testing.expectEqual(top + 1, c.lua_gettop(vm.main));
        try testing.expect(c.lua_type(vm.main, -1) == c.LUA_TTABLE);
        try testing.expectEqualStrings("error", vm.takeError());
        try testing.expectEqual(top, c.lua_gettop(vm.main));
    }
}

test "Lua code that runs past its deadline stops with an error" {
    const vm = try Vm.create(testing.allocator, testing.io, 16 * megabyte);
    defer vm.destroy();
    const started: Io.Timestamp = .now(testing.io, .awake);
    vm.deadline = started.addDuration(.fromMilliseconds(20));

    try testing.expectError(error.Lua, vm.run("while true do end", "=test"));
    try testing.expectEqualStrings("timed out", vm.takeMessage());
    try testing.expectEqual(Vm.Stop.timed_out, vm.stopped.?);
    try testing.expect(started.untilNow(testing.io, .awake).nanoseconds < 5 * std.time.ns_per_s);

    const thread = try threadOf(vm, "while true do end");
    defer vm.release(thread);
    try testing.expectError(error.Lua, vm.resumeThread(thread, 0));
    try testing.expectStringStartsWith(vm.takeError(), "timed out");

    vm.deadline = null;
    vm.stopped = null;
    try vm.run("local n = 0 for i = 1, 100000 do n = n + i end", "=test");
}

test "Lua code with a hook cost runs past its deadline on a simulated Io" {
    var seeds = helpers.Sim.seeds();
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = try sim.io(0);
        const vm = try Vm.create(testing.allocator, io, 16 * megabyte);
        defer vm.destroy();
        vm.hook_cost = .fromMicroseconds(10);
        const started: Io.Timestamp = .now(io, .awake);
        vm.deadline = started.addDuration(.fromMilliseconds(20));

        try testing.expectError(error.Lua, vm.run("while true do end", "=test"));
        try testing.expectEqualStrings("timed out", vm.takeMessage());

        const deep = "local function f(n) if n > 0 then return f(n - 1) end while true do end end f(150)";
        const thread = try threadOf(vm, deep);
        defer vm.release(thread);
        try testing.expectError(error.Lua, vm.resumeThread(thread, 0));
        try testing.expectStringStartsWith(vm.takeError(), "timed out");

        vm.deadline = Io.Timestamp.now(io, .awake).addDuration(.fromMilliseconds(20));
        const nested = "local function f(n) if n > 0 then pcall(f, n - 1) end while true do end end f(180)";
        try testing.expectError(error.Lua, vm.run(nested, "=test"));
        try testing.expectEqualStrings("timed out", vm.takeMessage());
    }
}

test "Lua code stops once its request is canceled" {
    var seeds = helpers.Sim.seeds();
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = try sim.io(0);
        const vm = try Vm.create(testing.allocator, io, 16 * megabyte);
        defer vm.destroy();
        var cancel: Latch = .{};
        cancel.set(io);
        vm.cancel = &cancel;

        try testing.expectError(error.Lua, vm.run("while true do end", "=test"));
        try testing.expectEqualStrings("interrupted", vm.takeMessage());
        try testing.expectEqual(Vm.Stop.interrupted, vm.stopped.?);
    }
}

test "Lua code that catches the stop error still stops" {
    var seeds = helpers.Sim.seeds();
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = try sim.io(0);
        const vm = try Vm.create(testing.allocator, io, 16 * megabyte);
        defer vm.destroy();
        var cancel: Latch = .{};
        cancel.set(io);
        vm.cancel = &cancel;

        const loops = [_][]const u8{
            "for _ = 1, 100 do pcall(function() while true do end end) end",
            "for _ = 1, 100 do xpcall(function() while true do end end, tostring) end",
            "for _ = 1, 100 do coroutine.resume(coroutine.create(function() while true do end end)) end",
        };
        for (loops) |source| {
            vm.stopped = null;
            try testing.expectError(error.Lua, vm.run(source, "=test"));
            try testing.expectEqualStrings("interrupted", vm.takeMessage());
            try testing.expectEqual(Vm.Stop.interrupted, vm.stopped.?);
        }

        vm.cancel = null;
        try vm.run("assert(not pcall(error))", "=test");
    }
}

/// The JSON text of the Lua expression `expression`.
fn encoded(comptime expression: []const u8, arena: Allocator, vm: *Vm) ![]const u8 {
    try vm.run("value = " ++ expression, "=test");
    _ = c.lua_getglobal(vm.state, "value");
    defer c.lua_settop(vm.state, 0);
    var problem: []const u8 = "";
    return toJson(arena, vm.state, -1, &problem) catch |err| switch (err) {
        error.Unsupported => try arena.print("error: {s}", .{problem}),
        else => |other| return other,
    };
}

test "JSON encoding maps empty tables to objects and 1-indexed tables to arrays" {
    var seeds = helpers.Sim.seeds();
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = try sim.io(0);
        var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const vm = try Vm.create(testing.allocator, io, 16 * megabyte);
        defer vm.destroy();

        try vm.run("loop = {} loop.self = loop", "=test");
        const cases = .{
            .{ "{}", "{}" },
            .{ "{1, 'two', true, 2.5}", "[1,\"two\",true,2.5]" },
            .{ "{a = {b = {1}}}", "{\"a\":{\"b\":[1]}}" },
            .{ "'line\\n\"quoted\"'", "\"line\\n\\\"quoted\\\"\"" },
            .{ "nil", "null" },
            .{ "-3", "-3" },
            .{ "{[2] = 'x'}", "error: a key of an object must be a string" },
            .{ "'\\255'", "error: a string that is not UTF-8 has no JSON form" },
            .{ "{['\\255'] = 1}", "error: a key that is not UTF-8 has no JSON form" },
            .{ "{1/0}", "error: a number that is not finite has no JSON form" },
            .{ "{f = print}", "error: a function, a thread or a userdata has no JSON form" },
            .{ "loop", "error: the table is nested too deep, or holds itself" },
        };
        inline for (cases) |case| {
            try testing.expectEqualStrings(case[1], try encoded(case[0], arena, vm));
        }
        try testing.expectEqual(0, c.lua_gettop(vm.state));
    }
}

test "JSON round-trip preserves empty arrays and null array elements" {
    var seeds = helpers.Sim.seeds();
    defer seeds.deinit();
    while (try seeds.next()) |sim| {
        const io = try sim.io(0);
        var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const vm = try Vm.create(testing.allocator, io, 16 * megabyte);
        defer vm.destroy();

        const text =
            \\{"list":[],"nested":{"items":[1,null,"x",{"deep":[true,false]}],"empty":{}},"n":1.5,"s":"é"}
        ;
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

        pushJson(vm.state, try std.json.parseFromSliceLeaky(std.json.Value, arena, "{\"a\":null,\"b\":1}", .{}));
        c.lua_setglobal(vm.state, "value");
        try vm.run("assert(value.a == nil and value.b == 1)", "=test");
    }
}
