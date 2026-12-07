const std = @import("std");
const lua = @import("lua.zig");
const Store = @import("../session/Store.zig");

const Io = std.Io;
const c = lua.c;

pub const functions = .{
    .{ "get", luaGet },
    .{ "set", luaSet },
    .{ "delete", luaDelete },
    .{ "keys", luaKeys },
    .{ "clear", luaClear },
};

pub fn pushTable(state: lua.State, store_slot: *const ?*Store) void {
    c.lua_createtable(state, 0, functions.len);
    inline for (functions) |entry| {
        c.lua_pushlightuserdata(state, @ptrCast(@constCast(store_slot)));
        c.lua_pushcclosure(state, entry[1], 1);
        c.lua_setfield(state, -2, entry[0]);
    }
}

fn storeOf(state: lua.State) *Store {
    const slot: *const ?*Store = @ptrCast(@alignCast(c.lua_touserdata(state, c.lua_upvalueindex(1))));
    return slot.* orelse lua.raise(state, "jig.store: session store is not available", .{});
}

fn checkKey(state: lua.State, fn_name: []const u8) []const u8 {
    if (c.lua_type(state, 1) != c.LUA_TSTRING) {
        lua.raise(state, "jig.store.{s}: key must be a non-empty string", .{fn_name});
    }
    const key = lua.string(state, 1).?;
    if (key.len == 0 or key.len > Store.max_key_bytes) {
        lua.raise(state, "jig.store.{s}: key must be 1 to {d} bytes", .{ fn_name, Store.max_key_bytes });
    }
    return key;
}

fn luaGet(state_or_null: ?lua.State) callconv(.c) c_int {
    const state = state_or_null.?;
    const key = checkKey(state, "get");
    const store = storeOf(state);
    const vm = lua.Vm.of(state);

    var scratch: std.heap.ArenaAllocator = .init(vm.allocator());
    const raw = store.get(scratch.allocator(), key) catch {
        scratch.deinit();
        return lua.outOfMemory(state);
    } orelse {
        scratch.deinit();
        c.lua_pushnil(state);
        return 1;
    };

    var value = std.json.parseFromSliceLeaky(std.json.Value, scratch.allocator(), raw, .{}) catch |err| {
        scratch.deinit();
        switch (err) {
            error.OutOfMemory => return lua.outOfMemory(state),
            else => return lua.raise(state, "jig.store.get: stored value is not valid JSON", .{}),
        }
    };
    if (c.lua_checkstack(state, 2) == 0) {
        scratch.deinit();
        return lua.raise(state, "not enough stack space", .{});
    }
    const Push = struct {
        fn run(s: ?lua.State) callconv(.c) c_int {
            const ptr: *const std.json.Value = @ptrCast(@alignCast(c.lua_touserdata(s, 1).?));
            if (ptr.* == .null) lua.pushNull(s.?) else lua.pushJson(s.?, ptr.*);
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

fn luaSet(state_or_null: ?lua.State) callconv(.c) c_int {
    const state = state_or_null.?;
    const key = checkKey(state, "set");
    const store = storeOf(state);

    if (c.lua_isnoneornil(state, 2)) {
        _ = store.delete(key) catch |err| switch (err) {
            error.OutOfMemory => return lua.outOfMemory(state),
            error.QuotaExceeded => return lua.raise(state, "jig.store.set: store byte limit exceeded", .{}),
            error.PersistFailed => return lua.raise(state, "jig.store.set: failed to persist session store", .{}),
        };
        c.lua_pushboolean(state, 1);
        return 1;
    }

    const vm = lua.Vm.of(state);
    var out: Io.Writer.Allocating = .init(vm.allocator());
    var encoder: lua.Encoder = .init(&out.writer);
    encoder.write(state, 2) catch |err| {
        out.deinit();
        switch (err) {
            error.WriteFailed => return lua.outOfMemory(state),
            error.Unsupported => return lua.raise(state, "jig.store.set: {s}", .{encoder.problem}),
        }
    };
    const set_result = store.set(key, out.written());
    out.deinit();
    set_result catch |err| switch (err) {
        error.QuotaExceeded => return lua.raise(state, "jig.store.set: store byte limit exceeded", .{}),
        error.OutOfMemory => return lua.outOfMemory(state),
        error.PersistFailed => return lua.raise(state, "jig.store.set: failed to persist session store", .{}),
    };
    c.lua_pushboolean(state, 1);
    return 1;
}

fn luaDelete(state_or_null: ?lua.State) callconv(.c) c_int {
    const state = state_or_null.?;
    const key = checkKey(state, "delete");
    const store = storeOf(state);
    const removed = store.delete(key) catch |err| switch (err) {
        error.OutOfMemory => return lua.outOfMemory(state),
        error.QuotaExceeded => return lua.raise(state, "jig.store.delete: store byte limit exceeded", .{}),
        error.PersistFailed => return lua.raise(state, "jig.store.delete: failed to persist session store", .{}),
    };
    c.lua_pushboolean(state, @intFromBool(removed));
    return 1;
}

fn luaKeys(state_or_null: ?lua.State) callconv(.c) c_int {
    const state = state_or_null.?;
    const prefix: ?[]const u8 = if (c.lua_isnoneornil(state, 1))
        null
    else if (c.lua_type(state, 1) == c.LUA_TSTRING)
        lua.string(state, 1).?
    else
        lua.raise(state, "jig.store.keys: prefix must be a string or nil", .{});
    const store = storeOf(state);
    const vm = lua.Vm.of(state);

    var scratch: std.heap.ArenaAllocator = .init(vm.allocator());
    const found = store.keys(scratch.allocator(), prefix) catch {
        scratch.deinit();
        return lua.outOfMemory(state);
    };
    if (c.lua_checkstack(state, 3) == 0) {
        scratch.deinit();
        return lua.raise(state, "not enough stack space", .{});
    }
    const Push = struct {
        const Self = @This();
        items: []const []const u8,
        fn run(s: ?lua.State) callconv(.c) c_int {
            const payload: *const Self = @ptrCast(@alignCast(c.lua_touserdata(s, 1).?));
            lua.createArray(s.?, payload.items.len);
            for (payload.items, 1..) |item, idx| {
                lua.pushString(s.?, item);
                c.lua_rawseti(s.?, -2, @intCast(idx));
            }
            return 1;
        }
    };
    var payload: Push = .{ .items = found };
    c.lua_pushcclosure(state, Push.run, 0);
    c.lua_pushlightuserdata(state, &payload);
    const status = c.lua_pcallk(state, 1, 1, 0, 0, null);
    scratch.deinit();
    if (status != c.LUA_OK) return c.lua_error(state);
    return 1;
}

fn luaClear(state_or_null: ?lua.State) callconv(.c) c_int {
    const state = state_or_null.?;
    const store = storeOf(state);
    store.clear() catch |err| switch (err) {
        error.OutOfMemory => return lua.outOfMemory(state),
        error.QuotaExceeded => return lua.raise(state, "jig.store.clear: store byte limit exceeded", .{}),
        error.PersistFailed => return lua.raise(state, "jig.store.clear: failed to persist session store", .{}),
    };
    return 0;
}
