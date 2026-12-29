const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;

const Store = @import("../session/Store.zig");
const tools = @import("../tools/tools.zig");
const StoreError = tools.Runtime.StoreError;
const ReadError = tools.Runtime.StoreReadError;
const lua = @import("lua.zig");
const c = lua.c;

pub const functions = Binding(?*Store).entries;

pub fn pushTable(state: lua.State, store_slot: *const ?*Store) void {
    Binding(?*Store).push(state, store_slot);
}

pub fn pushRuntimeTable(state: lua.State, runtime_slot: *const ?tools.Runtime) void {
    Binding(?tools.Runtime).push(state, runtime_slot);
}

fn Binding(comptime Slot: type) type {
    const is_store = Slot == ?*Store;
    comptime std.debug.assert(is_store or Slot == ?tools.Runtime);
    return struct {
        const entries = .{
            .{ "get", luaGet },
            .{ "set", luaSet },
            .{ "delete", luaDelete },
            .{ "keys", luaKeys },
            .{ "clear", luaClear },
        };

        fn push(state: lua.State, slot: *const Slot) void {
            c.lua_createtable(state, 0, entries.len);
            inline for (entries) |entry| {
                c.lua_pushlightuserdata(state, @ptrCast(@constCast(slot)));
                c.lua_pushcclosure(state, entry[1], 1);
                c.lua_setfield(state, -2, entry[0]);
            }
        }

        fn target(state: lua.State) error{Unavailable}!@typeInfo(Slot).optional.child {
            const ptr: *const Slot = @ptrCast(@alignCast(c.lua_touserdata(state, c.lua_upvalueindex(1)).?));
            return ptr.* orelse error.Unavailable;
        }

        fn get(state: lua.State, arena: Allocator, key: []const u8) ReadError!?[]const u8 {
            const found = try target(state);
            return if (is_store) found.get(arena, key) else found.storeGet(arena, key);
        }

        fn set(state: lua.State, key: []const u8, value_json: []const u8) StoreError!void {
            const found = try target(state);
            return if (is_store) found.set(key, value_json) else found.storeSet(key, value_json);
        }

        fn delete(state: lua.State, key: []const u8) StoreError!bool {
            const found = try target(state);
            return if (is_store) found.delete(key) else found.storeDelete(key);
        }

        fn keys(state: lua.State, arena: Allocator, prefix: ?[]const u8) ReadError![]const []const u8 {
            const found = try target(state);
            return if (is_store) found.keys(arena, prefix) else found.storeKeys(arena, prefix);
        }

        fn clear(state: lua.State) StoreError!void {
            const found = try target(state);
            return if (is_store) found.clear() else found.storeClear();
        }

        fn luaGet(state_or_null: ?lua.State) callconv(.c) c_int {
            const state = state_or_null.?;
            const key = checkKey(state, "get");
            const vm = lua.Vm.of(state);

            var scratch: std.heap.ArenaAllocator = .init(vm.allocator());
            const raw = (get(state, scratch.allocator(), key) catch |err| {
                scratch.deinit();
                return switch (err) {
                    error.Unavailable => lua.raise(state, "jig.store: session store is not available", .{}),
                    error.OutOfMemory => lua.outOfMemory(state),
                };
            }) orelse {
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

            if (c.lua_isnoneornil(state, 2)) {
                _ = delete(state, key) catch |err| return raiseStoreError(state, "set", err);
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
            const set_result = set(state, key, out.written());
            out.deinit();
            set_result catch |err| return raiseStoreError(state, "set", err);
            c.lua_pushboolean(state, 1);
            return 1;
        }

        fn luaDelete(state_or_null: ?lua.State) callconv(.c) c_int {
            const state = state_or_null.?;
            const key = checkKey(state, "delete");
            const removed = delete(state, key) catch |err| return raiseStoreError(state, "delete", err);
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
            const vm = lua.Vm.of(state);

            var scratch: std.heap.ArenaAllocator = .init(vm.allocator());
            const found = keys(state, scratch.allocator(), prefix) catch |err| {
                scratch.deinit();
                return switch (err) {
                    error.Unavailable => lua.raise(state, "jig.store: session store is not available", .{}),
                    error.OutOfMemory => lua.outOfMemory(state),
                };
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
            clear(state) catch |err| return raiseStoreError(state, "clear", err);
            return 0;
        }
    };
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

fn raiseStoreError(state: lua.State, fn_name: []const u8, err: StoreError) c_int {
    return switch (err) {
        error.Unavailable => lua.raise(state, "jig.store: session store is not available", .{}),
        error.OutOfMemory => lua.outOfMemory(state),
        error.Unreadable => lua.raise(
            state,
            "jig.store.{s}: cannot read store.json of this session. jig.store.clear() deletes it",
            .{fn_name},
        ),
        error.QuotaExceeded => lua.raise(state, "jig.store.{s}: store byte limit exceeded", .{fn_name}),
        error.PersistFailed => lua.raise(state, "jig.store.{s}: failed to persist session store", .{fn_name}),
    };
}
