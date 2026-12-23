//! Converts between nested `jig.Part` tables and the flat parts of a body.

const std = @import("std");
const Allocator = std.mem.Allocator;

const content = @import("../protocol/content.zig");
const lua = @import("lua.zig");
const c = lua.c;
const State = lua.State;
const lua_ui = @import("ui.zig");

/// The most levels that parts can nest.
pub const max_levels = 16;

const Part = content.Part;

/// Whether the table at `index` is a list of parts rather than spans.
pub fn isList(state: State, index: c_int) bool {
    const top = c.lua_gettop(state);
    defer c.lua_settop(state, top);
    if (c.lua_rawgeti(state, index, 1) != c.LUA_TTABLE) return false;
    const first = c.lua_gettop(state);
    for ([_][:0]const u8{ "bundle", "title", "parts" }) |field| {
        if (c.lua_getfield(state, first, field) != c.LUA_TNIL) return true;
    }
    return false;
}

/// Reads the `jig.Part` list at `index` into `arena`. Raises on an invalid part.
pub fn read(state: State, arena: Allocator, index: c_int, who: []const u8) content.Body {
    var out: std.ArrayList(Part) = .empty;
    readSiblings(state, arena, c.lua_absindex(state, index), who, 0, &out);
    return out.items;
}

/// Pushes `body` as a `jig.Part` list.
pub fn push(state: State, arena: Allocator, body: content.Body) void {
    var next: usize = 0;
    pushSiblings(state, arena, body, &next, null);
    std.debug.assert(next == body.len);
}

fn readSiblings(
    state: State,
    arena: Allocator,
    list: c_int,
    who: []const u8,
    level: u8,
    out: *std.ArrayList(Part),
) void {
    if (level == max_levels) {
        lua.raise(state, "{s}: parts are nested more than {d} levels deep", .{ who, max_levels });
    }
    c.luaL_checkstack(state, 8, "parts are nested too deep");
    var ids: std.array_hash_map.String(void) = .empty;
    for (1..c.lua_rawlen(state, list) + 1) |number| {
        if (c.lua_rawgeti(state, list, @intCast(number)) != c.LUA_TTABLE) {
            lua.raise(state, "{s}: a part must be a table", .{who});
        }
        const table = c.lua_gettop(state);
        var part = readContent(state, arena, table, who);
        part.level = level;
        readHead(state, arena, table, who, &part);
        if (part.id) |id| {
            const entry = ids.getOrPut(arena, id) catch lua.outOfMemory(state);
            if (entry.found_existing) lua.raise(state, "{s}: part id {s} is repeated", .{ who, id });
        }
        out.append(arena, part) catch lua.outOfMemory(state);
        switch (c.lua_getfield(state, table, "parts")) {
            c.LUA_TNIL => {},
            c.LUA_TTABLE => readSiblings(state, arena, c.lua_gettop(state), who, level + 1, out),
            else => lua.raise(state, "{s}: parts must be a list of parts", .{who}),
        }
        c.lua_settop(state, table - 1);
    }
}

/// Reads the title, the fold and the id of the part at `table`.
fn readHead(state: State, arena: Allocator, table: c_int, who: []const u8, part: *Part) void {
    defer c.lua_settop(state, table);
    if (c.lua_getfield(state, table, "title") != c.LUA_TNIL) {
        const spans = lua_ui.readTextSegment(state, arena, c.lua_gettop(state), who);
        const title: content.Block = content.Block.init(arena, spans) catch lua.outOfMemory(state);
        if (title.text.len > 0) part.title = title;
    }
    if (part.title == null and c.lua_getfield(state, table, "bundle") == c.LUA_TNIL) {
        lua.raise(state, "{s}: a part needs a title or a bundle", .{who});
    }
    const fold_type = c.lua_getfield(state, table, "fold");
    if (fold_type != c.LUA_TNIL) {
        const name = if (fold_type == c.LUA_TSTRING) lua.string(state, -1) orelse "" else "";
        part.fold = std.meta.stringToEnum(Part.Fold, name) orelse
            lua.raise(state, "{s}: fold must be \"collapsed\" or \"expanded\"", .{who});
        if (part.title == null) lua.raise(state, "{s}: a part with fold needs a title", .{who});
    }
    const id_type = c.lua_getfield(state, table, "id");
    if (id_type != c.LUA_TNIL) {
        const id = if (id_type == c.LUA_TSTRING) lua.string(state, -1) orelse "" else "";
        if (id.len == 0 or !std.unicode.utf8ValidateSlice(id)) {
            lua.raise(state, "{s}: a part id must be a non-empty string of valid UTF-8", .{who});
        }
        part.id = arena.dupe(u8, id) catch lua.outOfMemory(state);
    }
}

/// Reads the bundle, the file and the audience of the part at `table`.
fn readContent(state: State, arena: Allocator, table: c_int, who: []const u8) Part {
    defer c.lua_settop(state, table);
    c.lua_createtable(state, 0, 3);
    const fields = c.lua_gettop(state);
    for ([_][:0]const u8{ "bundle", "file", "audience" }) |field| {
        _ = c.lua_getfield(state, table, field);
        c.lua_setfield(state, fields, field);
    }
    if (c.lua_getfield(state, fields, "bundle") == c.LUA_TTABLE) {
        c.lua_pushnil(state);
        if (c.lua_next(state, -2) == 0) {
            c.lua_pushnil(state);
            c.lua_setfield(state, fields, "bundle");
        }
        c.lua_settop(state, fields);
    }
    c.lua_settop(state, fields);
    c.lua_pushnil(state);
    if (c.lua_next(state, fields) == 0) return .{};
    c.lua_settop(state, fields);
    var problem: []const u8 = "";
    const encoded = lua.toJson(arena, state, fields, &problem) catch |err| switch (err) {
        error.OutOfMemory => lua.outOfMemory(state),
        error.Unsupported => lua.raise(state, "{s}: body: {s}", .{ who, problem }),
    };
    return std.json.parseFromSliceLeaky(Part, arena, encoded, .{}) catch |err| switch (err) {
        error.OutOfMemory => lua.outOfMemory(state),
        else => lua.raise(state, "{s}: invalid body part", .{who}),
    };
}

fn pushSiblings(state: State, arena: Allocator, body: content.Body, next: *usize, parent: ?u8) void {
    c.luaL_checkstack(state, 8, "parts are nested too deep");
    c.lua_createtable(state, 0, 0);
    const list = c.lua_gettop(state);
    var count: c.lua_Integer = 0;
    while (next.* < body.len) {
        const part = body[next.*];
        if (parent) |level| if (part.level <= level) return;
        next.* += 1;
        pushPart(state, arena, part);
        if (next.* < body.len and body[next.*].level > part.level) {
            pushSiblings(state, arena, body, next, part.level);
            c.lua_setfield(state, -2, "parts");
        }
        count += 1;
        c.lua_rawseti(state, list, count);
    }
}

fn pushPart(state: State, arena: Allocator, part: Part) void {
    var rest = part;
    rest.title = null;
    rest.level = 0;
    const encoded = std.json.Stringify.valueAlloc(arena, rest, .{}) catch lua.outOfMemory(state);
    lua.pushJsonText(state, arena, encoded);
    if (part.bundle.entries.len == 0) {
        c.lua_pushnil(state);
        c.lua_setfield(state, -2, "bundle");
    }
    if (part.heading()) |title| {
        pushTitle(state, title);
        c.lua_setfield(state, -2, "title");
    }
}

fn pushTitle(state: State, title: content.Block) void {
    const plain = for (title.runs) |run| {
        if (!std.meta.eql(run.style, .{})) break false;
    } else true;
    if (plain) return lua.pushString(state, title.text);
    c.lua_createtable(state, @intCast(title.runs.len), 0);
    for (title.runs, 1..) |run, number| {
        lua_ui.pushSpan(state, .{ .text = title.slice(run), .style = run.style });
        c.lua_rawseti(state, -2, @intCast(number));
    }
}
