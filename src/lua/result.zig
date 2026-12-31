//! Converts between `jig.Result` tables and protocol results.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;

const CountingAllocator = @import("../base/CountingAllocator.zig");
const content = @import("../protocol/content.zig");
const protocol = @import("../protocol/protocol.zig");
const results = @import("../protocol/result.zig");
const Presentation = results.Presentation;
const ResultContent = results.ResultContent;
const fixtures = @import("../protocol/testing.zig");
const lua_content = @import("content.zig");
const lua = @import("lua.zig");
const c = lua.c;
const State = lua.State;
const Vm = lua.Vm;
const parts = @import("parts.zig");
const lua_ui = @import("ui.zig");

/// A table with optional `content`, `details`, and `presentation`.
pub const Result = struct {
    result: results.Result,

    pub fn fromLua(reader: *lua.Reader, path: *const lua.Path, index: c_int) Result {
        const kind = c.lua_type(reader.state, index);
        if (kind != c.LUA_TTABLE) {
            reader.fail("{f}: a result must be a table, not a {s}", .{ path.*, c.lua_typename(reader.state, kind) });
        }
        const fields = reader.value(Fields, path, index);
        return .{ .result = .{
            .content = if (fields.content) |value| value.content else null,
            .details = if (fields.details) |value| value.json else null,
            .presentation = if (fields.presentation) |value| value.setting else null,
        } };
    }

    const Fields = struct {
        content: ?Content = null,
        details: ?Json = null,
        presentation: ?Setting = null,
        job: ?lua.Any = null,

        pub fn check(self: Fields) ?[]const u8 {
            return if (self.job != null) "job is reserved for Jig" else null;
        }
    };
};

/// A `jig.Content` value.
pub const Content = struct {
    content: ResultContent,

    pub fn fromLua(reader: *lua.Reader, path: *const lua.Path, index: c_int) Content {
        const value = read(reader, path, index);
        if (value.validate()) |problem| reader.fail("{f}: {s}", .{ path.*, problem });
        return .{ .content = value };
    }

    fn read(reader: *lua.Reader, path: *const lua.Path, index: c_int) ResultContent {
        const state = reader.state;
        if (c.lua_type(state, index) == c.LUA_TSTRING) return .{ .text = reader.value([]const u8, path, index) };
        if (lua_content.Media.at(state, index)) |media| return .{ .image = media.read(reader) };
        if (!lua_content.Sequence.pushItems(state, index)) return .{ .json = reader.value(Json, path, index).json };
        const list = c.lua_gettop(state);
        const items = reader.arena.alloc(ResultContent.Item, c.lua_rawlen(state, list)) catch lua.outOfMemory(state);
        for (items, 1..) |*item, number| {
            _ = c.lua_rawgeti(state, list, @intCast(number));
            const top = c.lua_gettop(state);
            item.* = if (lua_content.Media.at(state, top)) |media|
                .{ .image = media.read(reader) }
            else
                .{ .text = reader.value([]const u8, path, top) };
            c.lua_settop(state, list);
        }
        c.lua_settop(state, list - 1);
        return .{ .sequence = items };
    }
};

/// Any JSON value. `jig.json.null` is an explicit null.
const Json = struct {
    json: protocol.Json,

    pub fn fromLua(reader: *lua.Reader, path: *const lua.Path, index: c_int) Json {
        if (lua.isNull(reader.state, index)) return .{ .json = .{} };
        return .{ .json = .{ .text = reader.value(lua.Json, path, index).text } };
    }
};

/// `false`, or a `jig.Presentation`.
const Setting = struct {
    setting: Presentation.Setting,

    pub fn fromLua(reader: *lua.Reader, path: *const lua.Path, index: c_int) Setting {
        const state = reader.state;
        const kind = c.lua_type(state, index);
        if (kind == c.LUA_TBOOLEAN and c.lua_toboolean(state, index) == 0) return .{ .setting = .hidden };
        if (kind != c.LUA_TTABLE) reader.mustBe(path, "a table or false");
        const fields = reader.value(Fields, path, index);
        return .{ .setting = .{ .shown = .{
            .icon = if (fields.icon) |icon| icon.text else null,
            .summary = if (fields.summary) |summary| summary.block else null,
            .body = if (fields.body) |body| body.parts else null,
        } } };
    }

    const Fields = struct {
        icon: ?lua.NonEmpty = null,
        summary: ?lua_ui.Title = null,
        body: ?parts.Body = null,
    };
};

/// Pushes `result` as a `jig.Result` table.
pub fn push(state: State, arena: Allocator, result: results.Result) void {
    c.luaL_checkstack(state, 8, "not enough stack space for a result");
    c.lua_createtable(state, 0, 3);
    if (result.content) |value| {
        pushContent(state, arena, value);
        c.lua_setfield(state, -2, "content");
    }
    if (result.details) |details| {
        pushJson(state, arena, details);
        c.lua_setfield(state, -2, "details");
    }
    if (result.presentation) |setting| {
        switch (setting) {
            .hidden => c.lua_pushboolean(state, 0),
            .shown => |presentation| pushPresentation(state, arena, presentation),
        }
        c.lua_setfield(state, -2, "presentation");
    }
}

/// Pushes `value` as a `jig.Content` value. Raises for an invalid image.
pub fn pushContent(state: State, arena: Allocator, value: ResultContent) void {
    c.luaL_checkstack(state, 8, "not enough stack space for content");
    switch (value) {
        .text => |text| lua.pushString(state, text),
        .json => |json| pushJson(state, arena, json),
        .image => |image| pushImage(state, image),
        .sequence => |items| {
            c.lua_createtable(state, std.math.lossyCast(c_int, items.len), 0);
            for (items, 1..) |item, number| {
                switch (item) {
                    .text => |text| lua.pushString(state, text),
                    .image => |image| pushImage(state, image),
                }
                c.lua_rawseti(state, -2, @intCast(number));
            }
            lua_content.Sequence.wrap(state);
        },
    }
}

fn pushImage(state: State, image: content.Image) void {
    if (!lua_content.Media.pushBase64(state, image.data)) lua.raise(state, "the result has an invalid image", .{});
}

fn pushJson(state: State, arena: Allocator, json: protocol.Json) void {
    if (json.text.len == 0) lua.pushNull(state) else lua.pushJsonText(state, arena, json.text);
}

fn pushPresentation(state: State, arena: Allocator, presentation: Presentation) void {
    c.lua_createtable(state, 0, 3);
    if (presentation.icon) |icon| {
        lua.pushString(state, icon);
        c.lua_setfield(state, -2, "icon");
    }
    if (presentation.summary) |summary| {
        parts.pushBlock(state, summary);
        c.lua_setfield(state, -2, "summary");
    }
    if (presentation.body) |body| {
        parts.push(state, arena, body);
        c.lua_setfield(state, -2, "body");
    }
}

const testing = std.testing;

/// Pushes a result to the global `value` and reads it back.
const Convert = struct {
    arena: Allocator,
    given: ?results.Result = null,
    result: results.Result = .{},

    fn body(vm: *Vm, self: *Convert) void {
        const state = vm.state;
        if (self.given) |given| {
            push(state, self.arena, given);
            c.lua_setglobal(state, "value");
        }
        _ = c.lua_getglobal(state, "value");
        self.result = lua.read(state, Result, self.arena, -1, .{ .call = "test" }).result;
        std.debug.assert(c.lua_gettop(state) == 1);
    }
};

fn setGlobals(vm: *Vm, _: *Vm) void {
    lua_content.pushTable(vm.state);
    c.lua_setglobal(vm.state, "content");
    lua.pushJsonTable(vm.state);
    c.lua_setglobal(vm.state, "json");
    lua.pushString(vm.state, "\x89PNG\r\n\x1a\n\x00\xff");
    c.lua_setglobal(vm.state, "png");
}

fn createVm(io: Io, limit: usize) !*Vm {
    const vm = try Vm.create(testing.allocator, io, limit);
    errdefer vm.destroy();
    try vm.protect(Vm, setGlobals, vm);
    return vm;
}

fn jsonOf(arena: Allocator, result: results.Result) ![]const u8 {
    return std.json.Stringify.valueAlloc(arena, result, .{});
}

test "a result keeps its JSON form through Lua" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const vm = try createVm(testing.io, 1024 * 1024);
    defer vm.destroy();
    for (fixtures.results) |line| {
        var convert: Convert = .{
            .arena = arena,
            .given = try std.json.parseFromSliceLeaky(results.Result, arena, line, .{}),
        };
        try vm.protect(Convert, Convert.body, &convert);
        try testing.expectEqualStrings(line, try jsonOf(arena, convert.result));
    }
}

test "a result table reads as content, details, and presentation" {
    const image = "{\"media_type\":\"image/png\",\"data\":\"" ++ fixtures.result_png ++ "\"}";
    const cases = [_]struct { []const u8, []const u8 }{
        .{ "{}", "{}" },
        .{ "{ content = 'a' }", "{\"content\":{\"text\":\"a\"}}" },
        .{ "{ content = '' }", "{\"content\":{\"text\":\"\"}}" },
        .{ "{ content = false }", "{\"content\":{\"json\":false}}" },
        .{ "{ content = json.null }", "{\"content\":{\"json\":null}}" },
        .{ "{ content = { 'a', 'b' } }", "{\"content\":{\"json\":[\"a\",\"b\"]}}" },
        .{ "{ content = { image = 'nginx' } }", "{\"content\":{\"json\":{\"image\":\"nginx\"}}}" },
        .{ "{ content = content.image(png) }", "{\"content\":{\"image\":" ++ image ++ "}}" },
        .{
            "{ content = 'a' .. content.image(png) .. 'b' }",
            "{\"content\":{\"sequence\":[{\"text\":\"a\"},{\"image\":" ++ image ++ "},{\"text\":\"b\"}]}}",
        },
        .{ "{ details = json.null }", "{\"details\":null}" },
        .{ "{ details = false }", "{\"details\":false}" },
        .{ "{ details = 0 }", "{\"details\":0}" },
        .{ "{ details = '' }", "{\"details\":\"\"}" },
        .{ "{ details = {} }", "{\"details\":{}}" },
        .{ "{ details = json.array() }", "{\"details\":[]}" },
        .{ "{ presentation = false }", "{\"presentation\":false}" },
        .{ "{ presentation = {} }", "{\"presentation\":{}}" },
        .{
            "{ presentation = { body = 'a' } }",
            "{\"presentation\":{\"body\":[{\"bundle\":{\"text/plain\":\"a\"}}]}}",
        },
    };
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const vm = try createVm(testing.io, 1024 * 1024);
    defer vm.destroy();
    for (cases) |case| {
        try vm.run(try arena.print("value = {s}", .{case[0]}), "=test");
        var convert: Convert = .{ .arena = arena };
        try vm.protect(Convert, Convert.body, &convert);
        try testing.expectEqualStrings(case[1], try jsonOf(arena, convert.result));
    }
}

test "a result table with a wrong shape is refused" {
    const cases = [_]struct { []const u8, []const u8 }{
        .{ "'text'", "test: a result must be a table, not a string" },
        .{ "content.image(png)", "test: a result must be a table, not a userdata" },
        .{ "{ 'a' }", "test: a name must be a string" },
        .{ "{ output = 'a' }", "test: unknown field output" },
        .{ "{ content = 'a', job = 'job-1' }", "test: job is reserved for Jig" },
        .{ "{ content = '\\xff' }", "test: content must be valid UTF-8" },
        .{ "{ content = '\\xff' .. content.image(png) }", "test: content must be valid UTF-8" },
        .{ "{ content = print }", "test: content: a function, a thread or a userdata has no JSON form" },
        .{ "{ content = { content.image(png) } }", "test: content: jig.Media has no JSON form" },
        .{ "{ details = print }", "test: details: a function, a thread or a userdata has no JSON form" },
        .{ "{ details = 0/0 }", "test: details: a number that is not finite has no JSON form" },
        .{ "{ details = content.image(png) }", "test: details: jig.Media has no JSON form" },
        .{ "{ details = { content.image(png) } }", "test: details: jig.Media has no JSON form" },
        .{ "{ details = 'a' .. content.image(png) }", "test: details: jig.ContentSequence has no JSON form" },
        .{ "{ presentation = true }", "test: presentation must be a table or false" },
        .{ "{ presentation = 'a' }", "test: presentation must be a table or false" },
        .{ "{ presentation = json.null }", "test: presentation must be a table or false" },
        .{ "{ presentation = { body = false } }", "test: presentation.body must be" },
        .{ "{ presentation = { details = 1 } }", "test: presentation: unknown field details" },
        .{ "{ content = content.image(png .. ('a'):rep(5 << 20)) }", "test: content: image exceeds maximum size" },
    };
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const vm = try createVm(testing.io, 64 * 1024 * 1024);
    defer vm.destroy();
    for (cases) |case| {
        try vm.run(try arena.print("value = {s}", .{case[0]}), "=test");
        var convert: Convert = .{ .arena = arena };
        try testing.expectError(error.Lua, vm.protect(Convert, Convert.body, &convert));
        try testing.expectStringStartsWith(vm.takeError(), case[1]);
    }
}

test "the images in one result can hold as many bytes as the VM" {
    const cases = [_]struct { value: []const u8, fits: bool }{
        .{ .value = "{ content = repeated(4) }", .fits = true },
        .{ .value = "{ content = repeated(64) }", .fits = false },
        .{ .value = "{ content = repeated(4), presentation = { body = body(4) } }", .fits = false },
    };
    var counting: CountingAllocator = .init(testing.allocator);
    var arena_state: std.heap.ArenaAllocator = .init(counting.allocator());
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const vm = try createVm(testing.io, 1024 * 1024);
    defer vm.destroy();
    try vm.run(
        \\local image = content.image(png .. ("a"):rep(200 * 1024))
        \\function repeated(count)
        \\  local value = ""
        \\  for _ = 1, count do value = value .. image end
        \\  return value
        \\end
        \\function body(count)
        \\  local list = {}
        \\  for i = 1, count do list[i] = { bundle = { [image.mime] = image } } end
        \\  return list
        \\end
    , "=test");
    for (cases) |case| {
        _ = arena_state.reset(.free_all);
        counting.reset();
        try vm.run(try arena.print("value = {s}", .{case.value}), "=test");
        var convert: Convert = .{ .arena = arena };
        if (case.fits) {
            try vm.protect(Convert, Convert.body, &convert);
        } else {
            try testing.expectError(error.Lua, vm.protect(Convert, Convert.body, &convert));
            try testing.expectStringStartsWith(vm.takeError(), "the images hold more than 1048576 bytes");
        }
        try testing.expect(counting.counts().peak < 4 * 1024 * 1024);
    }
}

test "a result that Lua returned stays valid after the VM is destroyed" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var convert: Convert = .{ .arena = arena };
    {
        const vm = try createVm(testing.io, 1024 * 1024);
        defer vm.destroy();
        try vm.run(
            \\value = { content = "a" .. content.image(png), details = { key = "value" },
            \\  presentation = { icon = "search", summary = "3 matches", body = "text" } }
        , "=test");
        try vm.protect(Convert, Convert.body, &convert);
    }
    try testing.expectEqualStrings(
        "{\"content\":{\"sequence\":[{\"text\":\"a\"},{\"image\":{\"media_type\":\"image/png\",\"data\":\"" ++
            fixtures.result_png ++ "\"}}]},\"details\":{\"key\":\"value\"},\"presentation\":{\"icon\":\"search\"," ++
            "\"summary\":{\"text\":\"3 matches\",\"runs\":[{\"start\":0,\"len\":9}]}," ++
            "\"body\":[{\"bundle\":{\"text/plain\":\"text\"}}]}}",
        try jsonOf(arena, convert.result),
    );
}

test "a result with an invalid image raises an error in Lua" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const vm = try createVm(testing.io, 1024 * 1024);
    defer vm.destroy();
    var convert: Convert = .{
        .arena = arena_state.allocator(),
        .given = .{ .content = .{ .image = .{ .media_type = "image/png", .data = "aGVsbG8=" } } },
    };
    try testing.expectError(error.Lua, vm.protect(Convert, Convert.body, &convert));
    try testing.expectStringStartsWith(vm.takeError(), "the result has an invalid image");
}
