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
};

/// A `jig.Segment`: a string, a span, or a list of spans.
pub const Segment = struct {
    spans: content.Content,

    pub fn fromLua(reader: *lua.Reader, path: *const lua.Path, index: c_int) Segment {
        const state = reader.state;
        if (!isSpan(state, index)) {
            if (c.lua_type(state, index) != c.LUA_TTABLE) {
                reader.mustBe(path, "a string, a span, or a list of spans");
            }
            const given = reader.value([]const Span, path, index);
            const spans = reader.arena.alloc(content.Span, given.len) catch lua.outOfMemory(state);
            for (spans, given) |*span, item| span.* = item.span;
            return .{ .spans = spans };
        }
        const span = reader.value(Span, path, index).span;
        return .{ .spans = reader.arena.dupe(content.Span, &.{span}) catch lua.outOfMemory(state) };
    }
};

/// A `jig.Segment` as one block of text.
pub const Title = struct {
    block: content.Block = .{},

    pub fn fromLua(reader: *lua.Reader, path: *const lua.Path, index: c_int) Title {
        const spans = reader.value(Segment, path, index).spans;
        return .{ .block = content.Block.init(reader.arena, spans) catch lua.outOfMemory(reader.state) };
    }
};

/// A string, or `{ text, attributes }`.
const Span = struct {
    span: content.Span,

    pub fn fromLua(reader: *lua.Reader, path: *const lua.Path, index: c_int) Span {
        const state = reader.state;
        if (c.lua_type(state, index) != c.LUA_TTABLE) {
            return .{ .span = .{ .text = reader.value(Display, path, index).text } };
        }
        if (c.lua_rawgeti(state, index, 1) != c.LUA_TSTRING) reader.fail("{f}: a span has no text", .{path.*});
        const text = reader.value(lua.Text, path, c.lua_gettop(state)).text;
        _ = c.lua_rawgeti(state, index, 2);
        const at: lua.Path = .{ .item = .{ .of = path, .number = 2 } };
        const style = reader.value(?Attributes, &at, c.lua_gettop(state)) orelse Attributes{};
        c.lua_settop(state, -3);
        return .{ .span = .{ .text = text, .style = .{
            .bold = style.bold,
            .italic = style.italic,
            .prefix = style.prefix,
            .role = style.role.role,
        } } };
    }

    const Attributes = struct {
        bold: bool = false,
        italic: bool = false,
        prefix: bool = false,
        role: Role = .{},
    };

    const Role = struct {
        role: content.Role = .normal,

        pub fn fromLua(reader: *lua.Reader, path: *const lua.Path, index: c_int) Role {
            const name = reader.value([]const u8, path, index);
            const role = content.Role.parse(name) orelse reader.fail("{f}: unknown role {s}", .{ path.*, name });
            return .{ .role = role };
        }
    };
};

/// A string or a number to display.
const Display = struct {
    text: []const u8,

    pub fn fromLua(reader: *lua.Reader, path: *const lua.Path, index: c_int) Display {
        const state = reader.state;
        switch (c.lua_type(state, index)) {
            c.LUA_TSTRING, c.LUA_TNUMBER => {},
            else => reader.mustBe(path, "a string or a span"),
        }
        c.lua_pushvalue(state, index);
        defer c.lua_settop(state, -2);
        const bytes = lua.string(state, -1) orelse "";
        const text = reader.arena.print("{f}", .{std.unicode.fmtUtf8(bytes)});
        return .{ .text = text catch lua.outOfMemory(state) };
    }
};

/// The optional third argument of `jig.ui.surfaces.set`.
const SurfaceOptions = struct { persist: bool = false, open: bool = false };

const SurfaceFields = struct {
    title: ?[]const u8 = null,
    body: lua_parts.Body,
    data: ?lua.Json = null,
    actions: []const ActionName = &.{},

    const limit = std.fmt.comptimePrint("{d} MB", .{max_surface_bytes / (1024 * 1024)});

    pub fn check(self: SurfaceFields) ?[]const u8 {
        if (self.title) |title| {
            if (std.mem.findScalar(u8, title, 0) != null) return "title must be text without NUL bytes";
        }
        if (bodyBytes(self.body.parts) > max_surface_bytes) return "body exceeds the " ++ limit ++ " limit";
        if (self.data) |data| if (data.text.len > max_surface_bytes) return "data exceeds the " ++ limit ++ " limit";
        if (self.actions.len > max_surface_actions) {
            return std.fmt.comptimePrint("actions exceeds {d} entries", .{max_surface_actions});
        }
        return null;
    }

    const ActionName = struct {
        name: []const u8,

        pub fn fromLua(reader: *lua.Reader, path: *const lua.Path, index: c_int) ActionName {
            const name = std.mem.trim(u8, reader.value([]const u8, path, index), &std.ascii.whitespace);
            if (name.len == 0) reader.mustBe(path, "a non-empty string");
            if (name.len > max_action_name_bytes) {
                reader.fail("{f} exceeds {d} bytes", .{ path.*, max_action_name_bytes });
            }
            for (name) |byte| if (byte <= ' ' or byte == 0x7f) {
                reader.fail("{f} contains invalid characters", .{path.*});
            };
            return .{ .name = name };
        }
    };
};

/// Reads the surface and the options of `jig.ui.surfaces.set(id, surface, opts?)`
/// into `arena`. Returns null when the surface is nil.
pub fn readSurfaceSpec(state: State, arena: Allocator) ?tools.Runtime.SurfaceSpec {
    const path: lua.Path = .{ .call = "jig.ui.surfaces.set" };
    c.lua_settop(state, 3);
    const options = lua.read(state, ?SurfaceOptions, arena, 3, path) orelse SurfaceOptions{};
    if (c.lua_type(state, 2) == c.LUA_TNIL) return null;
    const surface = lua.read(state, SurfaceFields, arena, 2, path);

    var actions: std.array_hash_map.String(void) = .empty;
    for (surface.actions) |action| actions.put(arena, action.name, {}) catch lua.outOfMemory(state);
    return .{
        .title = surface.title orelse "",
        .parts = surface.body.parts,
        .data = if (surface.data) |data| data.text else "",
        .actions = actions.keys(),
        .persist = options.persist,
        .open = options.open,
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

/// Reads the `jig.DialogSpec` table at index 1. Leaves `execute` at index 2
/// and `items` at index 3.
pub fn readDialogSpec(state: State, arena: Allocator) DialogInput {
    c.lua_settop(state, 1);
    const fields = lua.read(state, DialogFields, arena, 1, .{ .call = "jig.ui.dialog" });
    const questions = arena.alloc(dialogs.Question, fields.items.len) catch lua.outOfMemory(state);
    for (questions, fields.items) |*question, item| question.* = item.question(state, arena);
    _ = c.lua_getfield(state, 1, "execute");
    _ = c.lua_getfield(state, 1, "items");
    return .{
        .activity = fields.activity.text,
        .questions = questions,
        .has_fn = fields.execute != null,
    };
}

const DialogFields = struct {
    activity: lua.Text = .{},
    items: []const Item,
    execute: ?lua.Callable = null,

    pub fn check(self: DialogFields) ?[]const u8 {
        return if (self.items.len == 0) "items must not be empty" else null;
    }

    const Item = struct {
        header: lua.Text = .{},
        text: Title = .{},
        options: []const Option,
        multiple: bool = false,
        selected: lua.OneOrMany(u32) = .{},

        pub fn check(self: Item) ?[]const u8 {
            for (self.selected.items) |number| {
                if (number < 1 or number > self.options.len) return "selected must be the number of an option";
            }
            return null;
        }

        fn question(self: Item, state: State, arena: Allocator) dialogs.Question {
            const options = arena.alloc(dialogs.Option, self.options.len) catch lua.outOfMemory(state);
            for (options, self.options) |*option, given| option.* = given.option;
            const selected = arena.alloc(u32, self.selected.items.len) catch lua.outOfMemory(state);
            for (selected, self.selected.items) |*index, number| index.* = number - 1;
            return .{
                .header = self.header.text,
                .text = self.text.block,
                .options = options,
                .multiple = self.multiple,
                .selected = selected,
            };
        }
    };

    const Option = struct {
        option: dialogs.Option,

        pub fn fromLua(reader: *lua.Reader, path: *const lua.Path, index: c_int) Option {
            const Fields = struct {
                label: lua.Text,
                detail: lua.Text = .{},
                value: lua.Any = .{},
                input: Input = .{},
            };
            switch (c.lua_type(reader.state, index)) {
                c.LUA_TSTRING, c.LUA_TNUMBER => {
                    return .{ .option = .{ .label = reader.value(Display, path, index).text } };
                },
                c.LUA_TTABLE => {},
                else => reader.mustBe(path, "a string or a table"),
            }
            const fields = reader.value(Fields, path, index);
            return .{ .option = .{
                .label = fields.label.text,
                .detail = fields.detail.text,
                .input = fields.input.input,
            } };
        }
    };

    const Input = struct {
        input: @FieldType(dialogs.Option, "input") = null,

        pub fn fromLua(reader: *lua.Reader, path: *const lua.Path, index: c_int) Input {
            const Fields = struct { value: lua.Text = .{}, placeholder: lua.Text = .{} };
            switch (c.lua_type(reader.state, index)) {
                c.LUA_TBOOLEAN => return .{ .input = if (reader.value(bool, path, index)) .{} else null },
                c.LUA_TTABLE => {},
                else => reader.mustBe(path, "a boolean or a table"),
            }
            const fields = reader.value(Fields, path, index);
            return .{ .input = .{ .value = fields.value.text, .placeholder = fields.placeholder.text } };
        }
    };
};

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

fn setString(state: State, name: [:0]const u8, value: []const u8) void {
    lua.pushString(state, value);
    c.lua_setfield(state, -2, name);
}

fn dropSecond(state: State) void {
    c.lua_rotate(state, -2, 1);
    c.lua_settop(state, -2);
}
