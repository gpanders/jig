//! Reads Lua values into Zig types. The inverse of `lua.push`.

const std = @import("std");
const Allocator = std.mem.Allocator;

const lua = @import("lua.zig");
const c = lua.c;
const State = lua.State;

/// The place of a value, as an error prints it.
pub const Path = union(enum) {
    /// The arguments of a function: `jig.tool: name must be a string`.
    call: []const u8,
    /// A setting: `jig.limits.depth must be a whole number`.
    setting: []const u8,
    field: struct { of: *const Path, name: []const u8 },
    item: struct { of: *const Path, number: usize },

    pub fn format(self: Path, writer: *std.Io.Writer) std.Io.Writer.Error!void {
        switch (self) {
            .call, .setting => |name| try writer.writeAll(name),
            .field => |field| {
                try field.of.format(writer);
                try writer.writeAll(if (field.of.* == .call) ": " else ".");
                try writer.writeAll(field.name);
            },
            .item => |item| {
                try item.of.format(writer);
                try writer.print("[{d}]", .{item.number});
            },
        }
    }
};

/// Reads the value at `index` as a `T`. Memory comes from `arena`. Raises a
/// Lua error with the path of the wrong value.
///
/// - A struct is a table. A field without a default is required, and a field
///   that `T` lacks is an error. `T` can declare
///   `check(self: T) ?[]const u8`, which returns a problem with the values.
/// - A slice is a list, an enum is the name of a member, and null is nil.
/// - A string must be valid UTF-8. See `Bytes` and `Text`.
/// - `T` can declare `fromLua(*Reader, *const Path, c_int) T` for other forms.
pub fn read(state: State, comptime T: type, arena: Allocator, index: c_int, path: Path) T {
    var reader: Reader = .{ .state = state, .arena = arena };
    return reader.value(T, &path, c.lua_absindex(state, index));
}

/// Reads the parts of one value for `read`.
pub const Reader = struct {
    state: State,
    arena: Allocator,
    /// The largest `Json` value in bytes, or null for no limit.
    max_json_bytes: ?usize = null,
    functions: std.ArrayList(c_int) = .empty,
    /// The size of the images that were read, in bytes.
    image_bytes: usize = 0,

    /// Raises a Lua error and releases the functions that were read.
    pub fn fail(self: *Reader, comptime format: []const u8, args: anytype) noreturn {
        for (self.functions.items) |ref| c.luaL_unref(self.state, c.LUA_REGISTRYINDEX, ref);
        lua.raise(self.state, format, args);
    }

    /// Raises an error for a value that is not `expected`, such as `a string`.
    pub fn mustBe(self: *Reader, path: *const Path, expected: []const u8) noreturn {
        switch (path.*) {
            .call => |name| self.fail("{s}: options must be {s}", .{ name, expected }),
            else => self.fail("{f} must be {s}", .{ path.*, expected }),
        }
    }

    /// Reads the value at the absolute `index`. Leaves the stack as it was.
    pub fn value(self: *Reader, comptime T: type, path: *const Path, index: c_int) T {
        const state = self.state;
        const kind = c.lua_type(state, index);
        switch (@typeInfo(T)) {
            .optional => |info| {
                if (kind == c.LUA_TNIL or kind == c.LUA_TNONE) return null;
                return self.value(info.child, path, index);
            },
            .bool => {
                if (kind != c.LUA_TBOOLEAN) self.mustBe(path, "a boolean");
                return c.lua_toboolean(state, index) != 0;
            },
            .int => {
                var whole: c_int = 0;
                const number = if (kind == c.LUA_TNUMBER) c.lua_tointegerx(state, index, &whole) else 0;
                if (whole == 0) self.mustBe(path, "a whole number");
                return std.math.cast(T, number) orelse self.mustBe(path, std.fmt.comptimePrint(
                    "a whole number from {d} to {d}",
                    .{ std.math.minInt(T), std.math.maxInt(T) },
                ));
            },
            .float => {
                const number = if (kind == c.LUA_TNUMBER) c.lua_tonumberx(state, index, null) else std.math.nan(f64);
                if (!std.math.isFinite(number)) self.mustBe(path, "a number");
                return @floatCast(number);
            },
            .@"enum" => {
                const name = if (kind == c.LUA_TSTRING) lua.string(state, index) orelse "" else "";
                return std.meta.stringToEnum(T, name) orelse self.mustBe(path, comptime oneOf(T));
            },
            .pointer => |info| {
                if (info.size != .slice) @compileError("lua.read does not support " ++ @typeName(T));
                if (info.child != u8) return self.list(info.child, path, index);
                const bytes = self.bytesAt(path, index);
                if (!std.unicode.utf8ValidateSlice(bytes)) self.mustBe(path, "valid UTF-8");
                return self.arena.dupe(u8, bytes) catch lua.outOfMemory(state);
            },
            .@"struct" => {
                if (@hasDecl(T, "fromLua")) return T.fromLua(self, path, index);
                return self.table(T, path, index);
            },
            .@"union" => return T.fromLua(self, path, index),
            else => @compileError("lua.read does not support " ++ @typeName(T)),
        }
    }

    fn table(self: *Reader, comptime T: type, path: *const Path, index: c_int) T {
        const state = self.state;
        const info = @typeInfo(T).@"struct";
        self.enter(path, index);
        c.lua_pushnil(state);
        while (c.lua_next(state, index) != 0) {
            c.lua_settop(state, -2);
            const key = self.keyAt(path);
            const known = inline for (info.field_names) |name| {
                if (std.mem.eql(u8, key, name)) break true;
            } else false;
            if (!known) self.fail("{f}: unknown field {s}", .{ path.*, key });
        }
        var result: T = undefined;
        inline for (info.field_names, info.field_types, info.field_attrs) |name, Field, attrs| {
            const at: Path = .{ .field = .{ .of = path, .name = name } };
            const kind = c.lua_getfield(state, index, name);
            const given = kind != c.LUA_TNIL;
            const default = comptime attrs.defaultValue(Field);
            @field(result, name) = if (given)
                self.value(Field, &at, c.lua_gettop(state))
            else if (default) |omitted|
                omitted
            else if (@typeInfo(Field) == .optional)
                null
            else
                self.fail("{f} is required", .{at});
            c.lua_settop(state, -2);
        }
        if (@hasDecl(T, "check")) {
            if (result.check()) |problem| self.fail("{f}: {s}", .{ path.*, problem });
        }
        return result;
    }

    /// Reads a list. A name or a gap in it is an error.
    pub fn list(self: *Reader, comptime T: type, path: *const Path, index: c_int) []const T {
        const state = self.state;
        const expected = "a list" ++ if (T == []const u8) " of strings" else "";
        if (c.lua_type(state, index) != c.LUA_TTABLE) self.mustBe(path, expected);
        self.enter(path, index);
        const count = c.lua_rawlen(state, index);
        c.lua_pushnil(state);
        while (c.lua_next(state, index) != 0) {
            c.lua_settop(state, -2);
            const number = if (c.lua_isinteger(state, -1) != 0) c.lua_tointegerx(state, -1, null) else 0;
            if (number < 1 or number > count) self.mustBe(path, expected ++ " without names or gaps");
        }
        const items = self.arena.alloc(T, count) catch lua.outOfMemory(state);
        for (items, 1..) |*item, number| {
            const at: Path = .{ .item = .{ .of = path, .number = number } };
            _ = c.lua_rawgeti(state, index, @intCast(number));
            item.* = self.value(T, &at, c.lua_gettop(state));
            c.lua_settop(state, -2);
        }
        return items;
    }

    fn enter(self: *Reader, path: *const Path, index: c_int) void {
        if (c.lua_type(self.state, index) != c.LUA_TTABLE) self.mustBe(path, "a table");
        if (c.lua_checkstack(self.state, 8) == 0) self.fail("{f} is nested too deep", .{path.*});
    }

    /// The key on top of the stack, valid while the table holds it.
    fn keyAt(self: *Reader, path: *const Path) []const u8 {
        const key = if (c.lua_type(self.state, -1) == c.LUA_TSTRING) lua.string(self.state, -1) else null;
        const name = key orelse self.fail("{f}: a name must be a string", .{path.*});
        if (!std.unicode.utf8ValidateSlice(name)) self.fail("{f}: a name must be valid UTF-8", .{path.*});
        return name;
    }

    fn bytesAt(self: *Reader, path: *const Path, index: c_int) []const u8 {
        const bytes = if (c.lua_type(self.state, index) == c.LUA_TSTRING) lua.string(self.state, index) else null;
        return bytes orelse self.mustBe(path, "a string");
    }
};

fn oneOf(comptime T: type) []const u8 {
    comptime var text: []const u8 = "one of ";
    inline for (@typeInfo(T).@"enum".field_names, 0..) |name, index| {
        text = text ++ (if (index > 0) ", " else "") ++ name;
    }
    return text;
}

/// A table with a value for each name, sorted by name.
pub fn Named(comptime T: type) type {
    return struct {
        items: []const Item = &.{},

        const Self = @This();

        pub const Item = struct { name: []const u8, value: T };

        pub fn fromLua(reader: *Reader, path: *const Path, index: c_int) Self {
            const state = reader.state;
            reader.enter(path, index);
            var items: std.ArrayList(Item) = .empty;
            c.lua_pushnil(state);
            while (c.lua_next(state, index) != 0) : (c.lua_settop(state, -2)) {
                c.lua_pushvalue(state, -2);
                const key = reader.keyAt(path);
                if (key.len == 0) reader.fail("{f}: a name must not be empty", .{path.*});
                const name = reader.arena.dupe(u8, key) catch lua.outOfMemory(state);
                c.lua_settop(state, -2);
                const at: Path = .{ .field = .{ .of = path, .name = name } };
                const item: Item = .{ .name = name, .value = reader.value(T, &at, c.lua_gettop(state)) };
                items.append(reader.arena, item) catch lua.outOfMemory(state);
            }
            std.sort.heap(Item, items.items, {}, struct {
                fn lessThan(_: void, a: Item, b: Item) bool {
                    return std.mem.lessThan(u8, a.name, b.name);
                }
            }.lessThan);
            return .{ .items = items.items };
        }
    };
}

/// A Lua function in the registry. The caller releases it with `luaL_unref`.
pub const Function = struct {
    ref: c_int,

    pub fn fromLua(reader: *Reader, path: *const Path, index: c_int) Function {
        const state = reader.state;
        if (c.lua_type(state, index) != c.LUA_TFUNCTION) reader.mustBe(path, "a function");
        reader.functions.ensureUnusedCapacity(reader.arena, 1) catch lua.outOfMemory(state);
        c.lua_pushvalue(state, index);
        const ref = c.luaL_ref(state, c.LUA_REGISTRYINDEX);
        reader.functions.appendAssumeCapacity(ref);
        return .{ .ref = ref };
    }
};

/// A Lua function that stays in its table. The caller gets it from there.
pub const Callable = struct {
    pub fn fromLua(reader: *Reader, path: *const Path, index: c_int) Callable {
        if (c.lua_type(reader.state, index) != c.LUA_TFUNCTION) reader.mustBe(path, "a function");
        return .{};
    }
};

/// Any value, which stays in its table.
pub const Any = struct {
    pub fn fromLua(_: *Reader, _: *const Path, _: c_int) Any {
        return .{};
    }
};

/// A string with any bytes, such as a path or binary data.
pub const Bytes = struct {
    bytes: []const u8,

    pub fn fromLua(reader: *Reader, path: *const Path, index: c_int) Bytes {
        const bytes = reader.bytesAt(path, index);
        return .{ .bytes = reader.arena.dupe(u8, bytes) catch lua.outOfMemory(reader.state) };
    }
};

/// A string to display. Bytes that are not UTF-8 become U+FFFD.
pub const Text = struct {
    text: []const u8 = "",

    pub fn fromLua(reader: *Reader, path: *const Path, index: c_int) Text {
        const bytes = reader.bytesAt(path, index);
        const text = if (std.unicode.utf8ValidateSlice(bytes))
            reader.arena.dupe(u8, bytes)
        else
            reader.arena.print("{f}", .{std.unicode.fmtUtf8(bytes)});
        return .{ .text = text catch lua.outOfMemory(reader.state) };
    }
};

/// A string with at least one character.
pub const NonEmpty = struct {
    text: []const u8,

    pub fn fromLua(reader: *Reader, path: *const Path, index: c_int) NonEmpty {
        const bytes = if (c.lua_type(reader.state, index) == c.LUA_TSTRING) reader.bytesAt(path, index) else "";
        if (bytes.len == 0) reader.mustBe(path, "a non-empty string");
        return .{ .text = reader.value([]const u8, path, index) };
    }
};

/// One value or a list of values. `T` must not be a table.
pub fn OneOrMany(comptime T: type) type {
    return struct {
        items: []const T = &.{},

        const Self = @This();

        pub fn fromLua(reader: *Reader, path: *const Path, index: c_int) Self {
            if (c.lua_type(reader.state, index) == c.LUA_TTABLE) return .{ .items = reader.list(T, path, index) };
            const items = reader.arena.alloc(T, 1) catch lua.outOfMemory(reader.state);
            items[0] = reader.value(T, path, index);
            return .{ .items = items };
        }
    };
}

/// Any value with a JSON form, as JSON text.
pub const Json = struct {
    text: []const u8,

    pub fn fromLua(reader: *Reader, path: *const Path, index: c_int) Json {
        var problem: []const u8 = "";
        const limit = reader.max_json_bytes orelse std.math.maxInt(usize);
        const text = lua.toJsonLimited(reader.arena, reader.state, index, limit, &problem) catch |err| switch (err) {
            error.OutOfMemory => lua.outOfMemory(reader.state),
            error.LimitExceeded => reader.fail("{f} exceeds the size limit", .{path.*}),
            error.Unsupported => reader.fail("{f}: {s}", .{ path.*, problem }),
        };
        return .{ .text = text };
    }
};

const testing = std.testing;

fn Read(comptime T: type) type {
    return struct {
        arena: Allocator,
        path: Path,
        result: T = undefined,

        const Self = @This();

        fn body(vm: *lua.Vm, self: *Self) void {
            _ = c.lua_getglobal(vm.state, "value");
            self.result = read(vm.state, T, self.arena, -1, self.path);
            std.debug.assert(c.lua_gettop(vm.state) == 1);
        }
    };
}

fn readSource(vm: *lua.Vm, comptime T: type, arena: Allocator, source: []const u8, path: Path) !T {
    try vm.run(try arena.print("value = {s}", .{source}), "=test");
    var request: Read(T) = .{ .arena = arena, .path = path };
    try vm.protect(Read(T), Read(T).body, &request);
    return request.result;
}

const Example = struct {
    name: []const u8,
    level: enum { low, high } = .low,
    count: ?u8 = null,
    ratio: f64 = 0.5,
    tags: []const []const u8 = &.{"default"},
    inner: Inner = .{},
    limits: Named(u32) = .{},

    const Inner = struct {
        on: bool = false,

        pub fn check(self: Inner) ?[]const u8 {
            return if (self.on) "on is not supported" else null;
        }
    };
};

test "a table is read into a struct with the defaults of the omitted fields" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const vm = try lua.Vm.create(testing.allocator, testing.io, 16 << 20);
    defer vm.destroy();

    const few = try readSource(vm, Example, arena, "{ name = 'a' }", .{ .call = "f" });
    try testing.expectEqualDeep(Example{ .name = "a" }, few);

    const all = try readSource(
        vm,
        Example,
        arena,
        "{ name = 'a', level = 'high', count = 3.0, ratio = 2, tags = {}, limits = { b = 2, a = 1 } }",
        .{ .call = "f" },
    );
    try testing.expectEqualDeep(Example{
        .name = "a",
        .level = .high,
        .count = 3,
        .ratio = 2,
        .tags = &.{},
        .limits = .{ .items = &.{ .{ .name = "a", .value = 1 }, .{ .name = "b", .value = 2 } } },
    }, all);
    try testing.expectEqual(null, try readSource(vm, ?Example, arena, "nil", .{ .call = "f" }));
}

test "a wrong value is an error with the path of the value" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const vm = try lua.Vm.create(testing.allocator, testing.io, 16 << 20);
    defer vm.destroy();

    const cases = [_]struct { []const u8, []const u8, []const u8 }{
        .{ "nil", "f: options must be a table", "s must be a table" },
        .{ "{}", "f: name is required", "s.name is required" },
        .{ "{ name = 1 }", "f: name must be a string", "s.name must be a string" },
        .{ "{ name = '\\255' }", "f: name must be valid UTF-8", "s.name must be valid UTF-8" },
        .{ "{ nmae = 'a' }", "f: unknown field nmae", "s: unknown field nmae" },
        .{ "{ 'a' }", "f: a name must be a string", "s: a name must be a string" },
        .{ "{ name = 'a', level = 'mid' }", "f: level must be one of low, high", "s.level must be one of low, high" },
        .{ "{ name = 'a', count = '3' }", "f: count must be a whole number", "s.count must be a whole number" },
        .{
            "{ name = 'a', count = 256 }",
            "f: count must be a whole number from 0 to 255",
            "s.count must be a whole number from 0 to 255",
        },
        .{ "{ name = 'a', ratio = 1/0 }", "f: ratio must be a number", "s.ratio must be a number" },
        .{ "{ name = 'a', tags = 'x' }", "f: tags must be a list of strings", "s.tags must be a list of strings" },
        .{ "{ name = 'a', tags = { 'x', 2 } }", "f: tags[2] must be a string", "s.tags[2] must be a string" },
        .{
            "{ name = 'a', tags = { 'x', y = 'z' } }",
            "f: tags must be a list of strings without names or gaps",
            "s.tags must be a list of strings without names or gaps",
        },
        .{ "{ name = 'a', inner = { on = 1 } }", "f: inner.on must be a boolean", "s.inner.on must be a boolean" },
        .{ "{ name = 'a', inner = { on = true } }", "f: inner: on is not supported", "s.inner: on is not supported" },
        .{
            "{ name = 'a', limits = { b = true } }",
            "f: limits.b must be a whole number",
            "s.limits.b must be a whole number",
        },
    };
    for (cases) |case| {
        const paths = [_]Path{ .{ .call = "f" }, .{ .setting = "s" } };
        for (paths, [_][]const u8{ case[1], case[2] }) |path, expected| {
            try testing.expectError(error.Lua, readSource(vm, Example, arena, case[0], path));
            try testing.expectEqualStrings(expected, vm.takeMessage());
        }
    }
}

test "display text, bytes and JSON are read in their own forms" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const vm = try lua.Vm.create(testing.allocator, testing.io, 16 << 20);
    defer vm.destroy();

    const Forms = struct { text: Text = .{}, bytes: ?Bytes = null, json: ?Json = null };
    const forms = try readSource(
        vm,
        Forms,
        arena,
        "{ text = 'a\\255', bytes = 'a\\255', json = { x = { 1, 2 } } }",
        .{ .call = "f" },
    );
    try testing.expectEqualStrings("a\u{fffd}", forms.text.text);
    try testing.expectEqualStrings("a\xff", (forms.bytes orelse return error.TestUnexpectedResult).bytes);
    try testing.expectEqualStrings("{\"x\":[1,2]}", (forms.json orelse return error.TestUnexpectedResult).text);
    try testing.expectError(error.Lua, readSource(vm, Forms, arena, "{ json = { print } }", .{ .call = "f" }));
    try testing.expectEqualStrings(
        "f: json: a function, a thread or a userdata has no JSON form",
        vm.takeMessage(),
    );
}

test "a failed read releases the functions that it read" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const vm = try lua.Vm.create(testing.allocator, testing.io, 16 << 20);
    defer vm.destroy();

    const Callback = struct { run: Function, name: []const u8 = "" };
    try vm.run("seen = setmetatable({}, { __mode = 'k' }); function make() local n = {}; local f = function() " ++
        "return n end; seen[f] = true; return f end", "=test");
    const kept = try readSource(vm, Callback, arena, "{ run = make() }", .{ .call = "f" });
    try vm.run("value = nil; collectgarbage(); collectgarbage(); assert(next(seen))", "=test");
    c.luaL_unref(vm.state, c.LUA_REGISTRYINDEX, kept.run.ref);

    try testing.expectError(error.Lua, readSource(vm, Callback, arena, "{ run = make(), name = 1 }", .{ .call = "f" }));
    _ = vm.takeMessage();
    try vm.run("value = nil; collectgarbage(); collectgarbage(); assert(next(seen) == nil)", "=test");
}
