//! Shared Lua parsing and serialization for `jig.ui.surfaces` and `jig.ui.dialog`
//! used by both extension Lua and the sandboxed `lua` tool.

const std = @import("std");
const Allocator = std.mem.Allocator;

const content = @import("../protocol/content.zig");
const dialogs = @import("../protocol/dialog.zig");
const tools = @import("../tools/tools.zig");
const lua = @import("lua.zig");
const c = lua.c;
const State = lua.State;
const lua_parts = @import("parts.zig");

pub const dialog_meta = "jig.dialog";
pub const max_surface_id_bytes = 128;
pub const max_surface_bytes = content.max_image_bytes;
pub const max_surface_actions = 64;
pub const max_action_name_bytes = 128;

/// Parsed dialog spec read from a Lua table passed to `jig.ui.dialog`.
pub const DialogInput = struct {
    activity: []const u8,
    questions: []const dialogs.Question,
    has_fn: bool,
    items_index: c_int,
};

/// Options parsed from the optional third argument of `jig.ui.surfaces.set`.
pub const SurfaceOptions = struct {
    persist: bool = false,
    open: bool = false,
};

/// Parses the optional `opts` table of `jig.ui.surfaces.set(id, surface, opts?)`.
pub fn parseSurfaceOptions(state: State, index: c_int, who: []const u8) SurfaceOptions {
    const kind = c.lua_type(state, index);
    if (kind == c.LUA_TNONE or kind == c.LUA_TNIL) return .{};
    if (kind != c.LUA_TTABLE) lua.raise(state, "{s}: options must be a table", .{who});
    const abs = c.lua_absindex(state, index);
    var opts: SurfaceOptions = .{};
    c.lua_pushnil(state);
    while (c.lua_next(state, abs) != 0) {
        if (c.lua_type(state, -2) != c.LUA_TSTRING) lua.raise(state, "{s}: option key must be a string", .{who});
        const key = lua.string(state, -2) orelse lua.raise(state, "{s}: option key must be a string", .{who});
        if (std.mem.eql(u8, key, "persist")) {
            if (c.lua_type(state, -1) != c.LUA_TBOOLEAN) lua.raise(state, "{s}: persist must be a boolean", .{who});
            opts.persist = c.lua_toboolean(state, -1) != 0;
        } else if (std.mem.eql(u8, key, "open")) {
            if (c.lua_type(state, -1) != c.LUA_TBOOLEAN) lua.raise(state, "{s}: open must be a boolean", .{who});
            opts.open = c.lua_toboolean(state, -1) != 0;
        } else {
            lua.raise(state, "{s}: unknown option {s}", .{ who, key });
        }
        c.lua_settop(state, -2);
    }
    return opts;
}

/// Reads and validates a `jig.SurfaceSpec` table at `index` into `arena`.
pub fn readSurfaceSpec(
    state: State,
    arena: Allocator,
    index: c_int,
    opts: SurfaceOptions,
) tools.Runtime.SurfaceSpec {
    const abs = c.lua_absindex(state, index);
    if (c.lua_type(state, abs) != c.LUA_TTABLE) {
        lua.raise(state, "jig.ui.surfaces.set: surface must be a table or nil", .{});
    }
    const title = optionalTextField(state, arena, abs, "jig.ui.surfaces.set", "title") orelse "";
    if (c.lua_getfield(state, abs, "body") == c.LUA_TNIL) {
        c.lua_settop(state, abs);
        lua.raise(state, "jig.ui.surfaces.set: body is required", .{});
    }
    const parts = readBody(state, arena, c.lua_gettop(state), "jig.ui.surfaces.set");
    if (bodyBytes(parts) > max_surface_bytes) {
        c.lua_settop(state, abs);
        lua.raise(
            state,
            "jig.ui.surfaces.set: body exceeds the {d} MB limit",
            .{max_surface_bytes / (1024 * 1024)},
        );
    }
    c.lua_settop(state, abs);

    const data: []const u8 = blk: {
        if (c.lua_getfield(state, abs, "data") == c.LUA_TNIL) {
            c.lua_settop(state, abs);
            break :blk "";
        }
        var problem: []const u8 = "";
        const encoded = lua.toJson(arena, state, c.lua_gettop(state), &problem) catch |err| switch (err) {
            error.OutOfMemory => lua.outOfMemory(state),
            error.Unsupported => lua.raise(state, "jig.ui.surfaces.set: data: {s}", .{problem}),
        };
        c.lua_settop(state, abs);
        if (encoded.len > max_surface_bytes) {
            lua.raise(
                state,
                "jig.ui.surfaces.set: data exceeds the {d} MB limit",
                .{max_surface_bytes / (1024 * 1024)},
            );
        }
        break :blk encoded;
    };

    const actions = readActionList(state, arena, abs);
    c.lua_settop(state, abs);

    return .{
        .title = title,
        .parts = parts,
        .data = data,
        .actions = actions,
        .persist = opts.persist,
        .open = opts.open,
    };
}

/// Validates a surface identifier string at `index` for `set`.
pub fn checkSurfaceId(state: State, index: c_int, comptime who: []const u8) []const u8 {
    if (c.lua_type(state, index) != c.LUA_TSTRING) {
        lua.raise(state, who ++ ": id must be a non-empty string", .{});
    }
    const raw = lua.string(state, index).?;
    if (!std.unicode.utf8ValidateSlice(raw)) {
        lua.raise(state, who ++ ": id must be valid UTF-8", .{});
    }
    const id = std.mem.trim(u8, raw, &std.ascii.whitespace);
    if (id.len == 0) lua.raise(state, who ++ ": id must be a non-empty string", .{});
    if (id.len > max_surface_id_bytes) {
        lua.raise(state, who ++ ": id exceeds {d} bytes", .{max_surface_id_bytes});
    }
    for (id) |ch| {
        if (ch < 0x20 or ch == 0x7f) {
            lua.raise(state, who ++ ": id must not contain control characters", .{});
        }
    }
    return id;
}

/// Pushes a slice of `tools.Runtime.SurfaceViewer` entries as a Lua array.
pub fn pushSurfaceViews(state: State, views: []const tools.Runtime.SurfaceViewer) void {
    c.lua_createtable(state, @intCast(views.len), 0);
    for (views, 1..) |view, i| {
        c.lua_createtable(state, 0, 5);
        setString(state, "ui", view.ui);
        if (view.cols) |cols| {
            c.lua_pushinteger(state, @intCast(cols));
            c.lua_setfield(state, -2, "cols");
        }
        if (view.rows) |rows| {
            c.lua_pushinteger(state, @intCast(rows));
            c.lua_setfield(state, -2, "rows");
        }
        if (view.width) |width| {
            c.lua_pushinteger(state, @intCast(width));
            c.lua_setfield(state, -2, "width");
        }
        if (view.height) |height| {
            c.lua_pushinteger(state, @intCast(height));
            c.lua_setfield(state, -2, "height");
        }
        c.lua_rawseti(state, -2, @intCast(i));
    }
}

/// Pushes a `tools.Runtime.Surface` onto the Lua stack as a `jig.Surface` table.
pub fn pushSurface(state: State, arena: Allocator, entry: tools.Runtime.Surface) void {
    const surf = entry.surface;
    c.lua_createtable(state, 0, 8);
    setString(state, "id", surf.id);
    setString(state, "agent", surf.agent);
    setString(state, "title", surf.title);

    if (surf.parts.len == 0) {
        c.lua_createtable(state, 0, 0);
    } else {
        lua_parts.push(state, arena, surf.parts);
    }
    c.lua_setfield(state, -2, "body");

    if (surf.data.text.len > 0) {
        lua.pushJsonText(state, arena, surf.data.text);
        c.lua_setfield(state, -2, "data");
    }

    c.lua_createtable(state, @intCast(surf.actions.len), 0);
    for (surf.actions, 1..) |action, i| {
        lua.pushString(state, action);
        c.lua_rawseti(state, -2, @intCast(i));
    }
    c.lua_setfield(state, -2, "actions");

    c.lua_pushinteger(state, @intCast(surf.version));
    c.lua_setfield(state, -2, "version");

    pushSurfaceViews(state, entry.views);
    c.lua_setfield(state, -2, "views");
}

/// Pushes a slice of `tools.Runtime.Surface` values as a Lua array in creation order.
pub fn pushSurfaceList(state: State, arena: Allocator, list: []const tools.Runtime.Surface) void {
    c.lua_createtable(state, @intCast(list.len), 0);
    for (list, 1..) |surf, i| {
        pushSurface(state, arena, surf);
        c.lua_rawseti(state, -2, @intCast(i));
    }
}

/// Reads a `jig.Body` value at `index`: string/number, span/span list, or `jig.Part[]`.
pub fn readBody(
    state: State,
    arena: Allocator,
    index: c_int,
    who: []const u8,
) content.Body {
    const abs = c.lua_absindex(state, index);
    switch (c.lua_type(state, abs)) {
        c.LUA_TSTRING, c.LUA_TNUMBER => {
            const raw = lua.string(state, abs).?;
            if (!isValidText(raw)) {
                lua.raise(state, "{s}: body must be valid UTF-8 without NUL bytes", .{who});
            }
            if (raw.len > max_surface_bytes) {
                lua.raise(
                    state,
                    "{s}: body exceeds the {d} MB limit",
                    .{ who, max_surface_bytes / (1024 * 1024) },
                );
            }
            const text = arena.dupe(u8, raw) catch lua.outOfMemory(state);
            return content.plainBody(arena, text) catch lua.outOfMemory(state);
        },
        c.LUA_TTABLE => {
            if (lua_parts.isList(state, abs)) return lua_parts.read(state, arena, abs, who);
            const spans = readTextSegment(state, arena, abs, who);
            return content.segmentsBody(arena, spans) catch lua.outOfMemory(state);
        },
        else => lua.raise(state, "{s}: body must be text, spans, or a list of parts", .{who}),
    }
}

/// Reads a `jig.Segment` (string, span, or list of spans) at `at`.
pub fn readTextSegment(state: State, arena: Allocator, at: c_int, who: []const u8) content.Content {
    if (isSpan(state, at)) {
        return arena.dupe(content.Span, &.{readTextSpan(state, arena, at, who)}) catch lua.outOfMemory(state);
    }
    if (c.lua_type(state, at) != c.LUA_TTABLE) {
        lua.raise(state, "{s}: a text must be a string, a span or a list of spans", .{who});
    }
    const spans = arena.alloc(content.Span, c.lua_rawlen(state, at)) catch lua.outOfMemory(state);
    for (spans, 1..) |*piece, number| {
        _ = c.lua_rawgeti(state, at, @intCast(number));
        piece.* = readTextSpan(state, arena, -1, who);
        c.lua_settop(state, -2);
    }
    return spans;
}

/// Reads a `jig.DialogSpec` table at index 1. Leaves `execute` at slot 2 and `items` at slot 3.
pub fn readDialogSpec(state: State, arena: Allocator) DialogInput {
    c.luaL_checktype(state, 1, c.LUA_TTABLE);
    c.lua_settop(state, 1);
    const activity = textField(state, arena, 1, "jig.ui.dialog", "activity", false) orelse "";
    const execute = c.lua_getfield(state, 1, "execute");
    const has_fn = execute == c.LUA_TFUNCTION;
    if (!has_fn and execute != c.LUA_TNIL) {
        lua.raise(state, "jig.ui.dialog: execute must be a function", .{});
    }
    if (c.lua_getfield(state, 1, "items") != c.LUA_TTABLE) {
        lua.raise(state, "jig.ui.dialog: items must be a list", .{});
    }
    const list = c.lua_gettop(state);
    const questions = arena.alloc(dialogs.Question, c.lua_rawlen(state, list)) catch lua.outOfMemory(state);
    if (questions.len == 0) lua.raise(state, "jig.ui.dialog: a dialog needs an item", .{});
    for (questions, 1..) |*question, number| {
        if (c.lua_rawgeti(state, list, @intCast(number)) != c.LUA_TTABLE) {
            lua.raise(state, "jig.ui.dialog: item {d} must be a table", .{number});
        }
        question.* = readQuestion(state, arena, c.lua_gettop(state), number);
        c.lua_settop(state, list);
    }
    return .{
        .activity = activity,
        .questions = questions,
        .has_fn = has_fn,
        .items_index = list,
    };
}

/// Validates and extracts the numeric dialog id from a handle table at `index`.
pub fn handleId(state: State, index: c_int) u32 {
    if (c.lua_type(state, index) != c.LUA_TTABLE or c.lua_getfield(state, index, "id") != c.LUA_TNUMBER) {
        lua.raise(state, "the handle of a dialog is needed, as in dialog:close()", .{});
    }
    var is_int: c_int = 0;
    const raw = c.lua_tointegerx(state, -1, &is_int);
    c.lua_settop(state, -2);
    if (is_int == 0 or raw < 0 or raw > std.math.maxInt(u32)) {
        lua.raise(state, "the handle of a dialog is needed, as in dialog:close()", .{});
    }
    return @intCast(raw);
}

/// Pushes the Lua answer value for `answer` using the stored dialog entry table at `entry`.
pub fn pushDialogAnswer(state: State, entry: c_int, answer: dialogs.Answer) void {
    const chosen = switch (answer) {
        .chosen => |chosen| chosen,
        .cancel => return c.lua_pushnil(state),
    };
    _ = c.lua_getfield(state, entry, "items");
    const items = c.lua_gettop(state);
    const count = c.lua_rawlen(state, items);
    c.lua_createtable(state, @intCast(count), 0);
    for (0..count) |index| {
        _ = c.lua_rawgeti(state, items, @intCast(index + 1));
        pushQuestionAnswer(state, if (index < chosen.len) chosen[index] else &.{});
        dropSecond(state);
        c.lua_rawseti(state, -2, @intCast(index + 1));
    }
    dropSecond(state);
}

fn readActionList(state: State, arena: Allocator, abs: c_int) []const []const u8 {
    switch (c.lua_getfield(state, abs, "actions")) {
        c.LUA_TNIL => return &.{},
        c.LUA_TTABLE => {},
        else => lua.raise(state, "jig.ui.surfaces.set: actions must be a list of strings", .{}),
    }
    const count = c.lua_rawlen(state, -1);
    if (count > max_surface_actions) {
        lua.raise(state, "jig.ui.surfaces.set: actions exceeds {d} entries", .{max_surface_actions});
    }
    var out: std.ArrayList([]const u8) = .empty;
    for (1..count + 1) |i| {
        if (c.lua_rawgeti(state, -1, @intCast(i)) != c.LUA_TSTRING) {
            lua.raise(state, "jig.ui.surfaces.set: action {d} must be a non-empty string", .{i});
        }
        const name = std.mem.trim(u8, lua.string(state, -1).?, &std.ascii.whitespace);
        if (name.len == 0 or name.len > max_action_name_bytes) {
            lua.raise(state, "jig.ui.surfaces.set: action {d} must be a non-empty string", .{i});
        }
        for (name) |ch| {
            if (ch <= 0x20 or ch == 0x7f) {
                lua.raise(state, "jig.ui.surfaces.set: action {d} contains invalid characters", .{i});
            }
        }
        const dup = for (out.items) |existing| {
            if (std.mem.eql(u8, existing, name)) break true;
        } else false;
        if (!dup) {
            const copy = arena.dupe(u8, name) catch lua.outOfMemory(state);
            out.append(arena, copy) catch lua.outOfMemory(state);
        }
        c.lua_settop(state, -2);
    }
    return out.items;
}

/// Pushes a span as Lua code writes it: a string, or `{ text, attrs }`.
pub fn pushSpan(state: State, span: content.Span) void {
    if (std.meta.eql(span.style, .{})) {
        return lua.pushString(state, span.text);
    }
    c.lua_createtable(state, 2, 0);
    lua.pushString(state, span.text);
    c.lua_rawseti(state, -2, 1);
    c.lua_createtable(state, 0, 3);
    if (span.style.role != .normal) setString(state, "role", span.style.role.name());
    inline for (.{ "bold", "italic", "prefix" }) |name| if (@field(span.style, name)) {
        c.lua_pushboolean(state, 1);
        c.lua_setfield(state, -2, name);
    };
    c.lua_rawseti(state, -2, 2);
}

/// Whether the value at `index` is one span rather than a segment list.
pub fn isSpan(state: State, index: c_int) bool {
    switch (c.lua_type(state, index)) {
        c.LUA_TSTRING, c.LUA_TNUMBER => return true,
        c.LUA_TTABLE => {},
        else => return false,
    }
    defer c.lua_settop(state, -3);
    if (c.lua_rawgeti(state, index, 1) != c.LUA_TSTRING) {
        _ = c.lua_rawgeti(state, index, 2);
        return false;
    }
    return switch (c.lua_rawgeti(state, index, 2)) {
        c.LUA_TNIL => true,
        c.LUA_TTABLE => attrs: {
            const first = c.lua_rawgeti(state, -1, 1);
            c.lua_settop(state, -2);
            break :attrs first == c.LUA_TNIL;
        },
        else => false,
    };
}

fn readUtf8Text(state: State, arena: Allocator, index: c_int) []const u8 {
    return arena.print("{f}", .{std.unicode.fmtUtf8(lua.string(state, index).?)}) catch lua.outOfMemory(state);
}

/// Reads a single `jig.Span` at `index`.
pub fn readTextSpan(state: State, arena: Allocator, index: c_int, who: []const u8) content.Span {
    const at = c.lua_absindex(state, index);
    switch (c.lua_type(state, at)) {
        c.LUA_TSTRING, c.LUA_TNUMBER => return .{ .text = readUtf8Text(state, arena, at) },
        c.LUA_TTABLE => {},
        else => lua.raise(state, "{s}: a text must be a string, a span or a list of spans", .{who}),
    }
    if (c.lua_rawgeti(state, at, 1) != c.LUA_TSTRING) lua.raise(state, "{s}: a span has no text", .{who});
    var result: content.Span = .{ .text = readUtf8Text(state, arena, -1) };
    c.lua_settop(state, -2);
    if (c.lua_rawgeti(state, at, 2) == c.LUA_TTABLE) {
        result.style = readStyle(state, who);
    }
    c.lua_settop(state, -2);
    return result;
}

/// Reads a span attribute table at the top of the Lua stack.
pub fn readStyle(state: State, who: []const u8) content.Style {
    var style: content.Style = .{};
    c.lua_pushnil(state);
    while (c.lua_next(state, -2) != 0) : (c.lua_settop(state, -2)) {
        const key = if (c.lua_type(state, -2) == c.LUA_TSTRING) lua.string(state, -2).? else "";
        if (std.mem.eql(u8, key, "role")) {
            if (c.lua_type(state, -1) != c.LUA_TSTRING) lua.raise(state, "{s}: a role must be a string", .{who});
            const name = lua.string(state, -1).?;
            style.role = content.Role.parse(name) orelse
                lua.raise(state, "{s}: unknown role {s}", .{ who, name });
        } else if (std.mem.eql(u8, key, "bold")) {
            style.bold = c.lua_toboolean(state, -1) != 0;
        } else if (std.mem.eql(u8, key, "italic")) {
            style.italic = c.lua_toboolean(state, -1) != 0;
        } else if (std.mem.eql(u8, key, "prefix")) {
            style.prefix = c.lua_toboolean(state, -1) != 0;
        } else {
            lua.raise(state, "{s}: a span has an unknown attribute {s}", .{ who, key });
        }
    }
    return style;
}

fn readQuestion(state: State, arena: Allocator, at: c_int, number: usize) dialogs.Question {
    const who = "jig.ui.dialog: an item";
    var question: dialogs.Question = .{
        .header = textField(state, arena, at, who, "header", false) orelse "",
        .multiple = boolField(state, at, who, "multiple") orelse false,
    };
    if (c.lua_getfield(state, at, "text") != c.LUA_TNIL) {
        const spans = readTextSegment(state, arena, c.lua_gettop(state), "jig.ui.dialog");
        question.text = content.Block.init(arena, spans) catch lua.outOfMemory(state);
    }
    c.lua_settop(state, at);

    if (c.lua_getfield(state, at, "options") != c.LUA_TTABLE) {
        lua.raise(state, "jig.ui.dialog: item {d} needs a list of options", .{number});
    }
    const options = arena.alloc(dialogs.Option, c.lua_rawlen(state, -1)) catch lua.outOfMemory(state);
    for (options, 1..) |*option, place| {
        switch (c.lua_rawgeti(state, -1, @intCast(place))) {
            c.LUA_TSTRING, c.LUA_TNUMBER => option.* = .{ .label = readUtf8Text(state, arena, -1) },
            c.LUA_TTABLE => option.* = readOption(state, arena, c.lua_gettop(state)),
            else => lua.raise(
                state,
                "jig.ui.dialog: option {d} of item {d} must be a string or a table with label",
                .{ place, number },
            ),
        }
        c.lua_settop(state, -2);
    }
    question.options = options;
    c.lua_settop(state, at);

    var selected: std.ArrayList(u32) = .empty;
    switch (c.lua_getfield(state, at, "selected")) {
        c.LUA_TNIL => {},
        c.LUA_TNUMBER => if (optionIndex(state, -1, options.len)) |index| {
            selected.append(arena, index) catch lua.outOfMemory(state);
        },
        c.LUA_TTABLE => for (1..c.lua_rawlen(state, -1) + 1) |place| {
            _ = c.lua_rawgeti(state, -1, @intCast(place));
            if (optionIndex(state, -1, options.len)) |index| {
                selected.append(arena, index) catch lua.outOfMemory(state);
            }
            c.lua_settop(state, -2);
        },
        else => lua.raise(state, "jig.ui.dialog: selected must be a number or a list of numbers", .{}),
    }
    question.selected = selected.items;
    c.lua_settop(state, at);
    return question;
}

fn readOption(state: State, arena: Allocator, at: c_int) dialogs.Option {
    const who = "jig.ui.dialog: an option";
    var option: dialogs.Option = .{
        .label = textField(state, arena, at, who, "label", true).?,
        .detail = textField(state, arena, at, who, "detail", false) orelse "",
    };
    switch (c.lua_getfield(state, at, "input")) {
        c.LUA_TNIL => {},
        c.LUA_TBOOLEAN => if (c.lua_toboolean(state, -1) != 0) {
            option.input = .{};
        },
        c.LUA_TTABLE => {
            const input = c.lua_gettop(state);
            option.input = .{
                .value = textField(state, arena, input, who, "value", false) orelse "",
                .placeholder = textField(state, arena, input, who, "placeholder", false) orelse "",
            };
        },
        else => lua.raise(state, "{s}: input must be a boolean or a table", .{who}),
    }
    c.lua_settop(state, at);
    return option;
}

fn optionIndex(state: State, at: c_int, count: usize) ?u32 {
    var is_int: c_int = 0;
    const raw = c.lua_tointegerx(state, at, &is_int);
    if (is_int == 0 or raw < 1 or raw > @as(i64, @intCast(count))) return null;
    return @intCast(raw - 1);
}

fn pushQuestionAnswer(state: State, choices: []const dialogs.Choice) void {
    _ = c.lua_getfield(state, -1, "multiple");
    const multiple = c.lua_toboolean(state, -1) != 0;
    c.lua_settop(state, -2);
    _ = c.lua_getfield(state, -1, "options");
    const options = c.lua_gettop(state);
    if (multiple) {
        c.lua_createtable(state, @intCast(choices.len), 0);
        var count: c.lua_Integer = 0;
        for (choices) |choice| if (pushChoice(state, options, choice)) {
            count += 1;
            c.lua_rawseti(state, -2, count);
        };
    } else if (choices.len == 0 or !pushChoice(state, options, choices[0])) {
        c.lua_pushnil(state);
    }
    dropSecond(state);
}

fn pushChoice(state: State, options: c_int, choice: dialogs.Choice) bool {
    if (choice.text) |text| {
        lua.pushString(state, text);
        return true;
    }
    switch (c.lua_rawgeti(state, options, @as(c.lua_Integer, choice.index) + 1)) {
        c.LUA_TSTRING, c.LUA_TNUMBER => return true,
        c.LUA_TTABLE => {
            if (c.lua_getfield(state, -1, "value") == c.LUA_TNIL) {
                c.lua_settop(state, -2);
                _ = c.lua_getfield(state, -1, "label");
            }
            dropSecond(state);
            return true;
        },
        else => {
            c.lua_settop(state, -2);
            return false;
        },
    }
}

fn isValidText(bytes: []const u8) bool {
    return std.unicode.utf8ValidateSlice(bytes) and std.mem.findScalar(u8, bytes, 0) == null;
}

fn bodyBytes(body: content.Body) usize {
    return bodyBytesDepth(body, 0);
}

fn bodyBytesDepth(body: content.Body, depth: usize) usize {
    if (depth >= content.max_depth) return 0;
    var total: usize = 0;
    for (body) |part| {
        if (part.title) |title| total +|= title.text.len;
        for (part.actions) |action| {
            total +|= action.name.len;
            if (action.label) |label| total +|= label.len;
            if (action.icon) |icon| total +|= icon.len;
            total +|= action.args.text.len;
        }
        for (part.bundle.entries) |entry| {
            total +|= switch (entry.value) {
                .text => |t| t.len,
                .json => |j| j.len,
                .segments => |b| b.text.len,
            };
        }
        if (part.parts.len > 0) total +|= bodyBytesDepth(part.parts, depth + 1);
    }
    return total;
}

fn optionalTextField(
    state: State,
    arena: Allocator,
    table: c_int,
    who: []const u8,
    field: [:0]const u8,
) ?[]const u8 {
    defer c.lua_settop(state, -2);
    return switch (c.lua_getfield(state, table, field)) {
        c.LUA_TNIL => null,
        c.LUA_TSTRING => blk: {
            const raw = lua.string(state, -1).?;
            if (!isValidText(raw)) {
                lua.raise(state, "{s}: {s} must be valid UTF-8 without NUL bytes", .{ who, field });
            }
            break :blk arena.dupe(u8, raw) catch lua.outOfMemory(state);
        },
        else => lua.raise(state, "{s}: {s} must be a string", .{ who, field }),
    };
}

fn textField(
    state: State,
    arena: Allocator,
    table: c_int,
    who: []const u8,
    field: [:0]const u8,
    required: bool,
) ?[]const u8 {
    defer c.lua_settop(state, -2);
    return switch (c.lua_getfield(state, table, field)) {
        c.LUA_TNIL => if (required) lua.raise(state, "{s}: {s} must be a string", .{ who, field }) else null,
        c.LUA_TSTRING => readUtf8Text(state, arena, -1),
        else => lua.raise(state, "{s}: {s} must be a string", .{ who, field }),
    };
}

fn boolField(state: State, table: c_int, who: []const u8, field: [:0]const u8) ?bool {
    defer c.lua_settop(state, -2);
    return switch (c.lua_getfield(state, table, field)) {
        c.LUA_TNIL => null,
        c.LUA_TBOOLEAN => c.lua_toboolean(state, -1) != 0,
        else => lua.raise(state, "{s}: {s} must be a boolean", .{ who, field }),
    };
}

fn setString(state: State, name: [:0]const u8, value: []const u8) void {
    lua.pushString(state, value);
    c.lua_setfield(state, -2, name);
}

fn dropSecond(state: State) void {
    c.lua_rotate(state, -2, 1);
    c.lua_settop(state, -2);
}
