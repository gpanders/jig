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
const staged = @import("../tools/staged.zig");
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
pub const Json = struct {
    json: protocol.Json,

    pub fn fromLua(reader: *lua.Reader, path: *const lua.Path, index: c_int) Json {
        if (lua.isNull(reader.state, index)) return .{ .json = .{} };
        return .{ .json = .{ .text = reader.value(lua.Json, path, index).text } };
    }
};

/// `false`, or a `jig.Presentation`.
pub const Setting = struct {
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
    if (result.job) |id| {
        c.lua_pushinteger(state, id);
        c.lua_setfield(state, -2, "job");
    }
    if (result.content) |value| {
        pushContent(state, arena, value);
        c.lua_setfield(state, -2, "content");
    }
    if (result.details) |details| {
        pushJson(state, arena, details);
        c.lua_setfield(state, -2, "details");
    }
    if (result.presentation) |setting| {
        pushSetting(state, arena, setting);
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

/// Pushes `false` or a `jig.Presentation` table.
pub fn pushSetting(state: State, arena: Allocator, setting: Presentation.Setting) void {
    switch (setting) {
        .hidden => c.lua_pushboolean(state, 0),
        .shown => |presentation| pushPresentation(state, arena, presentation),
    }
}

/// Pushes `json` as a Lua value. Null is `jig.json.null`.
pub fn pushJson(state: State, arena: Allocator, json: protocol.Json) void {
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

/// Pushes the table that a callback receives for `update`.
pub fn pushUpdate(state: State, arena: Allocator, update: staged.Update) void {
    push(state, arena, .{ .content = update.content, .details = update.details });
    switch (update.progress) {
        .unchanged => return,
        .cleared => c.lua_pushboolean(state, 0),
        .set => |line| parts.pushBlock(state, line),
    }
    c.lua_setfield(state, -2, "progress");
}

/// Pushes the result, the error, and the next state of a call. Returns how
/// many values it pushed, without the state of a call that completed.
pub fn pushEnded(state: State, arena: Allocator, ended: staged.Ended) c_int {
    c.luaL_checkstack(state, 8, "not enough stack space for a result");
    switch (ended) {
        .completed => |completed| {
            switch (completed.outcome) {
                .success => |result| {
                    push(state, arena, result);
                    c.lua_pushnil(state);
                },
                .failure => |result| {
                    c.lua_pushnil(state);
                    pushError(state, arena, result);
                },
            }
            return 2;
        },
        .paused => |paused| {
            if (paused.offer) |offer| push(state, arena, offer) else c.lua_pushnil(state);
            c.lua_pushnil(state);
            lua.pushJsonText(state, arena, paused.state);
            return 3;
        },
    }
}

const error_meta = "jig.ToolError";

/// Pushes `result` as a `jig.ToolError` table.
pub fn pushError(state: State, arena: Allocator, result: results.Result) void {
    push(state, arena, result);
    markError(state);
}

/// Makes the result table on top of the stack a `jig.ToolError`, which
/// converts to text. Replaces its metatable.
pub fn markError(state: State) void {
    if (c.luaL_newmetatable(state, error_meta) != 0) {
        c.lua_pushcclosure(state, errorToString, 0);
        c.lua_setfield(state, -2, "__tostring");
        c.lua_pushcclosure(state, concatError, 0);
        c.lua_setfield(state, -2, "__concat");
        c.lua_pushboolean(state, 0);
        c.lua_setfield(state, -2, "__metatable");
    }
    _ = c.lua_setmetatable(state, -2);
}

/// Whether the value at `index` is a `jig.ToolError`.
pub fn isError(state: State, index: c_int) bool {
    if (c.lua_type(state, index) != c.LUA_TTABLE or c.lua_getmetatable(state, index) == 0) return false;
    defer c.lua_settop(state, -3);
    _ = c.lua_getfield(state, c.LUA_REGISTRYINDEX, error_meta);
    return c.lua_rawequal(state, -1, -2) != 0;
}

fn errorToString(state_or_null: ?State) callconv(.c) c_int {
    const state = state_or_null orelse return 0;
    c.luaL_checktype(state, 1, c.LUA_TTABLE);
    lua.pushString(state, "content");
    switch (c.lua_rawget(state, 1)) {
        c.LUA_TNIL => lua.pushString(state, "the tool failed without a message"),
        c.LUA_TSTRING => {},
        c.LUA_TUSERDATA => _ = c.luaL_tolstring(state, -1, null),
        else => {
            c.lua_pushcclosure(state, lua.jsonEncode, 0);
            c.lua_rotate(state, -2, 1);
            if (c.lua_pcallk(state, 1, 1, 0, 0, null) != c.LUA_OK) {
                lua.pushString(state, "the tool failed with a message that has no text form");
            }
        },
    }
    return 1;
}

fn concatError(state_or_null: ?State) callconv(.c) c_int {
    const state = state_or_null orelse return 0;
    c.lua_settop(state, 2);
    for ([_]c_int{ 1, 2 }) |index| {
        if (c.lua_type(state, index) == c.LUA_TSTRING or isError(state, index)) continue;
        return lua.raise(
            state,
            "a tool error can only be joined with strings and tool errors, not a {s}",
            .{c.lua_typename(state, c.lua_type(state, index))},
        );
    }
    _ = c.luaL_tolstring(state, 1, null);
    _ = c.luaL_tolstring(state, 2, null);
    c.lua_concat(state, 2);
    return 1;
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

/// Sets the global `name` to a tool error.
const SetError = struct {
    arena: Allocator,
    name: [:0]const u8,
    result: results.Result,

    fn body(vm: *Vm, self: *SetError) void {
        pushError(vm.state, self.arena, self.result);
        c.lua_setglobal(vm.state, self.name);
    }
};

/// Runs `source` in an extension VM and in a script VM, with tool errors as globals.
fn runWithErrors(io: Io, source: []const u8) !void {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const image: ResultContent.Item = .{ .image = .{ .media_type = "image/png", .data = fixtures.result_png } };
    const errors = [_]struct { [:0]const u8, results.Result }{
        .{ "denied", .{ .content = .{ .text = "denied" } } },
        .{ "structured", .{ .content = .{ .json = .{ .text = "{\"code\":2}" } }, .details = .{ .text = "1" } } },
        .{ "no", .{ .content = .{ .json = .{ .text = "false" } } } },
        .{ "null", .{ .content = .{ .json = .{} } } },
        .{ "absent", .{ .details = .{ .text = "\"hidden\"" } } },
        .{ "picture", .{ .content = .{ .image = image.image } } },
        .{ "mixed", .{ .content = .{ .sequence = &.{ .{ .text = "see " }, image } } } },
    };
    for ([_]bool{ false, true }) |sandboxed| {
        const vm = if (sandboxed)
            try Vm.createSandboxed(testing.allocator, io, 1024 * 1024, 1000)
        else
            try Vm.create(testing.allocator, io, 1024 * 1024);
        defer vm.destroy();
        try vm.protect(Vm, setGlobals, vm);
        for (errors) |entry| {
            var set: SetError = .{ .arena = arena_state.allocator(), .name = entry[0], .result = entry[1] };
            try vm.protect(SetError, SetError.body, &set);
        }
        vm.run(source, "=test") catch try testing.expectEqualStrings("", vm.takeError());
    }
}

test "a tool error converts to the text of its content" {
    try runWithErrors(testing.io,
        \\assert(tostring(denied) == "denied")
        \\assert(tostring(structured) == '{"code":2}')
        \\assert(tostring(no) == "false")
        \\assert(tostring(null) == "null")
        \\assert(tostring(absent) == "the tool failed without a message")
        \\assert(tostring(picture) == "[image/png, 10 bytes]")
        \\assert(tostring(mixed) == "see [image/png, 10 bytes]")
        \\denied.content = "changed"
        \\assert(tostring(denied) == "changed")
        \\denied.content = { print }
        \\assert(tostring(denied) == "the tool failed with a message that has no text form")
    );
}

test "a tool error joins with strings and tool errors into text" {
    try runWithErrors(testing.io,
        \\assert("failed: " .. denied == "failed: denied")
        \\assert(denied .. "!" == "denied!")
        \\assert("a " .. denied .. " b" == "a denied b")
        \\assert(denied .. structured == 'denied{"code":2}')
        \\assert(absent .. "" == "the tool failed without a message")
        \\local image = content.image(png)
        \\for _, value in ipairs({ image, "a" .. image, 1, true, {}, json.null }) do
        \\  assert(not pcall(function() return denied .. value end))
        \\  assert(not pcall(function() return value .. denied end))
        \\end
        \\local ok, err = pcall(function() return denied .. image end)
        \\assert(err:find("a tool error can only be joined with strings and tool errors, not a userdata", 1, true), err)
    );
}

test "a tool error stays a table with its fields when it is returned or raised" {
    try runWithErrors(testing.io,
        \\local function fail() return nil, structured end
        \\local result, err = fail()
        \\assert(result == nil and type(err) == "table" and err.content.code == 2 and err.details == 1)
        \\for _, raise in ipairs({ function() assert(fail()) end, function() error(err) end }) do
        \\  local ok, caught = pcall(raise)
        \\  assert(not ok and rawequal(caught, structured))
        \\end
        \\assert(null.content == json.null and no.content == false and absent.content == nil)
        \\assert(getmetatable(structured) == false)
        \\assert(json.encode({ content = structured.content }) == '{"content":{"code":2}}')
        \\assert(json.encode(denied) == '{"content":"denied"}')
    );
}

test "a success table has no text form" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const vm = try createVm(testing.io, 1024 * 1024);
    defer vm.destroy();
    var convert: Convert = .{ .arena = arena_state.allocator(), .given = .{ .content = .{ .text = "a" } } };
    try vm.protect(Convert, Convert.body, &convert);
    try vm.run(
        \\assert(getmetatable(value) == nil and tostring(value):find("^table: "))
        \\assert(not pcall(function() return "a" .. value end))
    , "=test");
}

test "an uncaught tool error reads as its text with a traceback" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const vm = try createVm(testing.io, 1024 * 1024);
    defer vm.destroy();
    var set: SetError = .{
        .arena = arena_state.allocator(),
        .name = "denied",
        .result = .{ .content = .{ .text = "denied" } },
    };
    try vm.protect(SetError, SetError.body, &set);
    try testing.expectError(error.Lua, vm.run("assert(nil, denied)", "=test"));
    try testing.expectStringStartsWith(vm.takeError(), "denied\nstack traceback:");
}
