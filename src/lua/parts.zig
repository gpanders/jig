//! Converts between nested `jig.Part` tables and protocol `content.Body` trees.

const std = @import("std");
const Allocator = std.mem.Allocator;

const content = @import("../protocol/content.zig");
const lua = @import("lua.zig");
const c = lua.c;
const State = lua.State;
const lua_ui = @import("ui.zig");

/// The most levels that parts can nest.
pub const max_levels = content.max_depth;

/// The most actions a single part can declare.
pub const max_actions = 16;
/// Maximum byte length of a part action's optional `label`.
pub const max_action_label_bytes = 128;
/// Maximum byte length of a part action's optional `icon`.
pub const max_action_icon_bytes = 64;
/// Maximum JSON byte size of a single part action's `args`.
pub const max_action_args_bytes = 64 * 1024;
/// Maximum byte length of an input part's optional `placeholder`.
pub const max_input_placeholder_bytes = 256;
/// Maximum byte length of an input part's optional `label`.
pub const max_input_label_bytes = 64;
/// Maximum byte length of an input part's optional `icon`.
pub const max_input_icon_bytes = max_action_icon_bytes;
/// Maximum byte length of an input part's optional `value`.
pub const max_input_value_bytes = 4096;
/// Maximum byte length of an input part's optional `field`.
pub const max_input_field_bytes = 64;

const Part = content.Part;

/// Whether the table at `index` is a list of parts rather than spans.
pub fn isList(state: State, index: c_int) bool {
    const top = c.lua_gettop(state);
    defer c.lua_settop(state, top);
    if (c.lua_rawgeti(state, index, 1) != c.LUA_TTABLE) return false;
    const first = c.lua_gettop(state);
    for ([_][:0]const u8{ "bundle", "title", "parts", "actions", "layout" }) |field| {
        if (c.lua_getfield(state, first, field) != c.LUA_TNIL) return true;
    }
    return false;
}

/// Reads the `jig.Part` list at `index` into `arena`. Raises on an invalid part.
pub fn read(state: State, arena: Allocator, index: c_int, who: []const u8) content.Body {
    return readSiblings(state, arena, c.lua_absindex(state, index), who, 0);
}

/// Pushes `body` as a `jig.Part` list.
pub fn push(state: State, arena: Allocator, body: content.Body) void {
    pushSiblings(state, arena, body, 0);
}

fn readSiblings(
    state: State,
    arena: Allocator,
    list: c_int,
    who: []const u8,
    depth: usize,
) []const Part {
    if (depth == max_levels) {
        lua.raise(state, "{s}: parts are nested more than {d} levels deep", .{ who, max_levels });
    }
    c.luaL_checkstack(state, 8, "parts are nested too deep");
    var ids: std.array_hash_map.String(void) = .empty;
    var out: std.ArrayList(Part) = .empty;
    for (1..c.lua_rawlen(state, list) + 1) |number| {
        if (c.lua_rawgeti(state, list, @intCast(number)) != c.LUA_TTABLE) {
            lua.raise(state, "{s}: a part must be a table", .{who});
        }
        const table = c.lua_gettop(state);
        var part = readContent(state, arena, table, who);
        readHead(state, arena, table, who, &part);
        if (part.id) |id| {
            const entry = ids.getOrPut(arena, id) catch lua.outOfMemory(state);
            if (entry.found_existing) lua.raise(state, "{s}: part id {s} is repeated", .{ who, id });
        }
        switch (c.lua_getfield(state, table, "parts")) {
            c.LUA_TNIL => {},
            c.LUA_TTABLE => part.parts = readSiblings(state, arena, c.lua_gettop(state), who, depth + 1),
            else => lua.raise(state, "{s}: parts must be a list of parts", .{who}),
        }
        if (part.layout == .tabs) {
            if (part.parts.len == 0) {
                lua.raise(state, "{s}: a part with layout \"tabs\" needs at least one child part", .{who});
            }
            for (part.parts) |child| {
                if (child.heading() == null) {
                    lua.raise(state, "{s}: each child of a tabs part needs a title", .{who});
                }
                if (child.fold != null) {
                    lua.raise(state, "{s}: a direct child of a tabs part cannot have fold", .{who});
                }
            }
        }
        out.append(arena, part) catch lua.outOfMemory(state);
        c.lua_settop(state, table - 1);
    }
    return out.items;
}

/// Reads the title, layout, fold, id, and actions of the part at `table`.
fn readHead(state: State, arena: Allocator, table: c_int, who: []const u8, part: *Part) void {
    defer c.lua_settop(state, table);
    const layout_type = c.lua_getfield(state, table, "layout");
    if (layout_type != c.LUA_TNIL) {
        const name = if (layout_type == c.LUA_TSTRING) lua.string(state, -1) orelse "" else "";
        part.layout = std.meta.stringToEnum(Part.Layout, name) orelse
            lua.raise(state, "{s}: layout must be \"stack\" or \"tabs\"", .{who});
    }
    c.lua_settop(state, table);
    if (c.lua_getfield(state, table, "title") != c.LUA_TNIL) {
        const spans = lua_ui.readTextSegment(state, arena, c.lua_gettop(state), who);
        const title: content.Block = content.Block.init(arena, spans) catch lua.outOfMemory(state);
        if (title.text.len > 0) part.title = title;
    }
    part.actions = readActions(state, arena, table, who);
    if (part.layout != .tabs and
        part.title == null and
        part.actions.len == 0 and
        c.lua_getfield(state, table, "bundle") == c.LUA_TNIL)
    {
        lua.raise(state, "{s}: a part needs a title, a bundle, actions, or layout = \"tabs\"", .{who});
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

fn hasControlChar(bytes: []const u8, allow_newlines: bool) bool {
    for (bytes) |ch| {
        if (allow_newlines and (ch == '\n' or ch == '\r')) continue;
        if (ch < 0x20 or ch == 0x7f) return true;
    }
    return false;
}

fn readActionText(
    state: State,
    arena: Allocator,
    table: c_int,
    who: []const u8,
    index: usize,
    field: [:0]const u8,
    max_bytes: ?usize,
) ?[]const u8 {
    defer c.lua_settop(state, table);
    return switch (c.lua_getfield(state, table, field)) {
        c.LUA_TNIL => null,
        c.LUA_TSTRING => blk: {
            const raw = lua.string(state, -1) orelse "";
            if (!std.unicode.utf8ValidateSlice(raw) or hasControlChar(raw, false)) {
                lua.raise(
                    state,
                    "{s}: part action {d} {s} must be valid UTF-8 without control characters",
                    .{ who, index, field },
                );
            }
            if (raw.len == 0) break :blk null;
            if (max_bytes) |limit| {
                if (raw.len > limit) {
                    lua.raise(state, "{s}: part action {d} {s} exceeds {d} bytes", .{ who, index, field, limit });
                }
            }
            break :blk arena.dupe(u8, raw) catch lua.outOfMemory(state);
        },
        else => lua.raise(state, "{s}: part action {d} {s} must be a string", .{ who, index, field }),
    };
}

fn readActionItem(state: State, arena: Allocator, item: c_int, who: []const u8, index: usize) Part.Action {
    defer c.lua_settop(state, item);
    c.lua_pushnil(state);
    while (c.lua_next(state, item) != 0) : (c.lua_settop(state, -2)) {
        if (c.lua_type(state, -2) != c.LUA_TSTRING) {
            lua.raise(state, "{s}: part action {d} field name must be a string", .{ who, index });
        }
        const key = lua.string(state, -2) orelse "";
        if (!std.mem.eql(u8, key, "name") and
            !std.mem.eql(u8, key, "label") and
            !std.mem.eql(u8, key, "icon") and
            !std.mem.eql(u8, key, "args"))
        {
            lua.raise(state, "{s}: part action {d} has unknown field {s}", .{ who, index, key });
        }
    }

    const raw_name = readActionText(state, arena, item, who, index, "name", null) orelse
        lua.raise(state, "{s}: part action {d} name must be a non-empty string", .{ who, index });
    const trimmed_name = std.mem.trim(u8, raw_name, &std.ascii.whitespace);
    if (trimmed_name.len == 0) {
        lua.raise(state, "{s}: part action {d} name must be a non-empty string", .{ who, index });
    }
    if (trimmed_name.len > lua_ui.max_action_name_bytes) {
        lua.raise(
            state,
            "{s}: part action {d} name exceeds {d} bytes",
            .{ who, index, lua_ui.max_action_name_bytes },
        );
    }

    const label = readActionText(state, arena, item, who, index, "label", max_action_label_bytes);
    const icon = readActionText(state, arena, item, who, index, "icon", max_action_icon_bytes);

    const args_json: []const u8 = blk: {
        defer c.lua_settop(state, item);
        switch (c.lua_getfield(state, item, "args")) {
            c.LUA_TNIL => break :blk "",
            c.LUA_TTABLE => {},
            else => lua.raise(state, "{s}: part action {d} args must be a table", .{ who, index }),
        }
        var problem: []const u8 = "";
        break :blk lua.toJsonLimited(
            arena,
            state,
            c.lua_gettop(state),
            max_action_args_bytes,
            &problem,
        ) catch |err| switch (err) {
            error.OutOfMemory => lua.outOfMemory(state),
            error.LimitExceeded => lua.raise(
                state,
                "{s}: part action {d} args exceeds {d} KB",
                .{ who, index, max_action_args_bytes / 1024 },
            ),
            error.Unsupported => lua.raise(state, "{s}: part action {d} args: {s}", .{ who, index, problem }),
        };
    };

    return .{
        .name = trimmed_name,
        .label = label,
        .icon = icon,
        .args = .{ .text = args_json },
    };
}

fn readActions(state: State, arena: Allocator, table: c_int, who: []const u8) []const Part.Action {
    defer c.lua_settop(state, table);
    switch (c.lua_getfield(state, table, "actions")) {
        c.LUA_TNIL => return &.{},
        c.LUA_TTABLE => {},
        else => lua.raise(state, "{s}: actions must be a list of tables", .{who}),
    }
    const list = c.lua_gettop(state);
    const count = c.lua_rawlen(state, list);
    var entries: usize = 0;
    c.lua_pushnil(state);
    while (c.lua_next(state, list) != 0) : (c.lua_settop(state, -2)) {
        if (c.lua_type(state, -2) != c.LUA_TNUMBER or c.lua_isinteger(state, -2) == 0) {
            lua.raise(state, "{s}: actions must be a list of tables", .{who});
        }
        const idx = c.lua_tointegerx(state, -2, null);
        if (idx < 1 or idx > @as(c.lua_Integer, @intCast(count))) {
            lua.raise(state, "{s}: actions must be a list of tables", .{who});
        }
        entries += 1;
    }
    if (entries != count) {
        lua.raise(state, "{s}: actions must be a list of tables", .{who});
    }
    if (count > max_actions) {
        lua.raise(state, "{s}: a part may have at most {d} actions", .{ who, max_actions });
    }
    if (count == 0) return &.{};
    const out = arena.alloc(Part.Action, count) catch lua.outOfMemory(state);
    for (1..count + 1) |i| {
        if (c.lua_rawgeti(state, list, @intCast(i)) != c.LUA_TTABLE) {
            lua.raise(state, "{s}: part action {d} must be a table", .{ who, i });
        }
        out[i - 1] = readActionItem(state, arena, c.lua_gettop(state), who, i);
        c.lua_settop(state, list);
    }
    return out;
}

fn checkInputKeys(state: State, item: c_int, who: []const u8) void {
    defer c.lua_settop(state, item);
    c.lua_pushnil(state);
    while (c.lua_next(state, item) != 0) : (c.lua_settop(state, -2)) {
        if (c.lua_type(state, -2) != c.LUA_TSTRING) {
            lua.raise(state, "{s}: input part field name must be a string", .{who});
        }
        const key = lua.string(state, -2) orelse "";
        if (!std.mem.eql(u8, key, "action") and
            !std.mem.eql(u8, key, "placeholder") and
            !std.mem.eql(u8, key, "label") and
            !std.mem.eql(u8, key, "icon") and
            !std.mem.eql(u8, key, "value") and
            !std.mem.eql(u8, key, "field") and
            !std.mem.eql(u8, key, "args"))
        {
            lua.raise(state, "{s}: input part has unknown field {s}", .{ who, key });
        }
    }
}

const InputTextOpts = struct {
    max_bytes: usize,
    reject_controls: bool = true,
    allow_newlines: bool = false,
    keep_empty: bool = false,
};

fn readInputText(
    state: State,
    arena: Allocator,
    item: c_int,
    who: []const u8,
    field: [:0]const u8,
    opts: InputTextOpts,
) ?[]const u8 {
    defer c.lua_settop(state, item);
    return switch (c.lua_getfield(state, item, field)) {
        c.LUA_TNIL => null,
        c.LUA_TSTRING => blk: {
            const raw = lua.string(state, -1) orelse "";
            if (!std.unicode.utf8ValidateSlice(raw)) {
                if (opts.reject_controls) {
                    lua.raise(state, "{s}: input {s} must be valid UTF-8 without control characters", .{ who, field });
                }
                lua.raise(state, "{s}: input {s} must be valid UTF-8", .{ who, field });
            }
            if (opts.reject_controls and hasControlChar(raw, opts.allow_newlines)) {
                lua.raise(state, "{s}: input {s} must be valid UTF-8 without control characters", .{ who, field });
            }
            if (raw.len > opts.max_bytes) {
                lua.raise(state, "{s}: input {s} exceeds {d} bytes", .{ who, field, opts.max_bytes });
            }
            if (raw.len == 0 and !opts.keep_empty) break :blk null;
            break :blk arena.dupe(u8, raw) catch lua.outOfMemory(state);
        },
        else => lua.raise(state, "{s}: input {s} must be a string", .{ who, field }),
    };
}

fn readInputArgs(state: State, arena: Allocator, item: c_int, who: []const u8) []const u8 {
    defer c.lua_settop(state, item);
    switch (c.lua_getfield(state, item, "args")) {
        c.LUA_TNIL => return "",
        c.LUA_TTABLE => {},
        else => lua.raise(state, "{s}: input args must be a table", .{who}),
    }
    var problem: []const u8 = "";
    const encoded = lua.toJsonLimited(
        arena,
        state,
        c.lua_gettop(state),
        max_action_args_bytes,
        &problem,
    ) catch |err| switch (err) {
        error.OutOfMemory => lua.outOfMemory(state),
        error.LimitExceeded => lua.raise(
            state,
            "{s}: input args exceeds {d} KB",
            .{ who, max_action_args_bytes / 1024 },
        ),
        error.Unsupported => lua.raise(state, "{s}: input args: {s}", .{ who, problem }),
    };
    if (encoded.len == 0 or encoded[0] != '{') {
        lua.raise(state, "{s}: input args must be a JSON object", .{who});
    }
    return encoded;
}

fn readInputEntry(state: State, arena: Allocator, index: c_int, who: []const u8) []const u8 {
    const item = c.lua_absindex(state, index);
    if (c.lua_type(state, item) != c.LUA_TTABLE) {
        lua.raise(state, "{s}: input part must be a table", .{who});
    }
    checkInputKeys(state, item, who);

    const raw_action = readInputText(state, arena, item, who, "action", .{
        .max_bytes = lua_ui.max_action_name_bytes,
    }) orelse lua.raise(state, "{s}: input action must be a non-empty string", .{who});
    const action = std.mem.trim(u8, raw_action, &std.ascii.whitespace);
    if (action.len == 0) {
        lua.raise(state, "{s}: input action must be a non-empty string", .{who});
    }

    const placeholder = readInputText(state, arena, item, who, "placeholder", .{
        .max_bytes = max_input_placeholder_bytes,
    });
    const label = readInputText(state, arena, item, who, "label", .{
        .max_bytes = max_input_label_bytes,
    });
    const icon = readInputText(state, arena, item, who, "icon", .{
        .max_bytes = max_input_icon_bytes,
    });
    const value = readInputText(state, arena, item, who, "value", .{
        .max_bytes = max_input_value_bytes,
        .allow_newlines = true,
        .keep_empty = true,
    });
    const field_raw = readInputText(state, arena, item, who, "field", .{
        .max_bytes = max_input_field_bytes,
        .keep_empty = true,
    });
    const field: ?[]const u8 = if (field_raw) |f| blk: {
        const trimmed = std.mem.trim(u8, f, &std.ascii.whitespace);
        if (trimmed.len == 0) lua.raise(state, "{s}: input field must be a non-empty string", .{who});
        break :blk trimmed;
    } else null;
    const args_json = readInputArgs(state, arena, item, who);

    const spec: content.PartInput = .{
        .action = action,
        .placeholder = placeholder,
        .label = label,
        .icon = icon,
        .value = value,
        .field = field,
        .args = .{ .text = args_json },
    };
    return std.json.Stringify.valueAlloc(arena, spec, .{}) catch lua.outOfMemory(state);
}

fn splitInputBundle(state: State, arena: Allocator, fields: c_int, who: []const u8) ?[]const u8 {
    defer c.lua_settop(state, fields);
    if (c.lua_getfield(state, fields, "bundle") != c.LUA_TTABLE) return null;
    const bundle = c.lua_gettop(state);
    const has_input = c.lua_getfield(state, bundle, content.mime_input) != c.LUA_TNIL;
    if (!has_input) {
        c.lua_settop(state, bundle);
        c.lua_pushnil(state);
        if (c.lua_next(state, bundle) == 0) {
            c.lua_pushnil(state);
            c.lua_setfield(state, fields, "bundle");
        }
        return null;
    }
    const encoded = readInputEntry(state, arena, c.lua_gettop(state), who);
    c.lua_settop(state, bundle);
    c.lua_createtable(state, 0, 2);
    const rest = c.lua_gettop(state);
    var kept: usize = 0;
    c.lua_pushnil(state);
    while (c.lua_next(state, bundle) != 0) {
        const is_input = c.lua_type(state, -2) == c.LUA_TSTRING and
            std.mem.eql(u8, lua.string(state, -2) orelse "", content.mime_input);
        if (is_input) {
            c.lua_settop(state, -2);
            continue;
        }
        c.lua_pushvalue(state, -2);
        c.lua_insert(state, -2);
        c.lua_rawset(state, rest);
        kept += 1;
    }
    if (kept > 0) {
        c.lua_setfield(state, fields, "bundle");
    } else {
        c.lua_pushnil(state);
        c.lua_setfield(state, fields, "bundle");
    }
    return encoded;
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
    const input_json = splitInputBundle(state, arena, fields, who);
    c.lua_settop(state, fields);
    c.lua_pushnil(state);
    var part: Part = if (c.lua_next(state, fields) == 0) .{} else blk: {
        c.lua_settop(state, fields);
        var problem: []const u8 = "";
        const encoded = lua.toJson(arena, state, fields, &problem) catch |err| switch (err) {
            error.OutOfMemory => lua.outOfMemory(state),
            error.Unsupported => lua.raise(state, "{s}: body: {s}", .{ who, problem }),
        };
        break :blk std.json.parseFromSliceLeaky(Part, arena, encoded, .{}) catch |err| switch (err) {
            error.OutOfMemory => lua.outOfMemory(state),
            else => lua.raise(state, "{s}: invalid body part", .{who}),
        };
    };
    if (input_json) |raw| {
        const old = part.bundle.entries;
        const entries = arena.alloc(content.Bundle.Entry, old.len + 1) catch lua.outOfMemory(state);
        @memcpy(entries[0..old.len], old);
        entries[old.len] = .{ .mime = content.mime_input, .value = .{ .json = raw } };
        part.bundle.entries = entries;
    }
    return part;
}

fn pushSiblings(state: State, arena: Allocator, body: content.Body, depth: usize) void {
    c.luaL_checkstack(state, 8, "parts are nested too deep");
    c.lua_createtable(state, @intCast(body.len), 0);
    if (depth >= max_levels) return;
    const list = c.lua_gettop(state);
    for (body, 1..) |part, index| {
        pushPart(state, arena, part);
        if (part.parts.len > 0 and depth + 1 < max_levels) {
            pushSiblings(state, arena, part.parts, depth + 1);
            c.lua_setfield(state, -2, "parts");
        }
        c.lua_rawseti(state, list, @intCast(index));
    }
}

fn pushPart(state: State, arena: Allocator, part: Part) void {
    var rest = part;
    rest.title = null;
    rest.parts = &.{};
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
