//! Converts between nested `jig.Part` tables and protocol `content.Body` trees.

const std = @import("std");
const Allocator = std.mem.Allocator;

const content = @import("../protocol/content.zig");
const protocol = @import("../protocol/protocol.zig");
const lua_content = @import("content.zig");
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

/// Pushes `body` as a `jig.Part` list.
pub fn push(state: State, arena: Allocator, body: content.Body) void {
    pushSiblings(state, arena, body, 0);
}

/// A `jig.Body`: a string, a span, a list of spans, or a list of parts.
pub const Body = struct {
    parts: content.Body,

    pub fn fromLua(reader: *lua.Reader, path: *const lua.Path, index: c_int) Body {
        const state = reader.state;
        const kind = c.lua_type(state, index);
        const is_table = kind == c.LUA_TTABLE;
        if (kind == c.LUA_TSTRING) _ = reader.value([]const u8, path, index);
        if (is_table and isList(state, index)) return .{ .parts = reader.value(Parts, path, index).items };
        const spans = reader.value(lua_ui.Segment, path, index).spans;
        const parts = if (is_table) content.segmentsBody(reader.arena, spans) else plain: {
            if (std.mem.findScalar(u8, spans[0].text, 0) != null) reader.mustBe(path, "text without NUL bytes");
            break :plain content.plainBody(reader.arena, spans[0].text);
        };
        return .{ .parts = parts catch lua.outOfMemory(state) };
    }
};

/// A list of `jig.Part` tables.
pub const Parts = struct {
    items: []const Part = &.{},

    pub fn fromLua(reader: *lua.Reader, path: *const lua.Path, index: c_int) Parts {
        if (depthOf(path) == max_levels) {
            reader.fail("{f} is nested more than {d} levels deep", .{ path.*, max_levels });
        }
        const given = reader.value([]const Fields, path, index);
        const parts = reader.arena.alloc(Part, given.len) catch lua.outOfMemory(reader.state);
        for (parts, given, 0..) |*part, fields, position| {
            part.* = fields.part();
            const id = part.id orelse continue;
            for (parts[0..position]) |earlier| if (std.mem.eql(u8, earlier.id orelse "", id)) {
                reader.fail("{f}[{d}].id is {s}, as in an earlier part", .{ path.*, position + 1, id });
            };
        }
        return .{ .items = parts };
    }

    /// The number of parts that contain the list at `path`.
    fn depthOf(path: *const lua.Path) usize {
        var depth: usize = 0;
        var at = path;
        while (at.* == .field and at.field.of.* == .item) : (at = at.field.of.item.of) depth += 1;
        return depth;
    }

    const Fields = struct {
        title: ?lua_ui.Title = null,
        fold: ?Part.Fold = null,
        id: ?lua.NonEmpty = null,
        layout: Part.Layout = .stack,
        audience: Audience = .{},
        file: ?content.File = null,
        actions: Actions = .{},
        bundle: ?Bundle = null,
        parts: Parts = .{},

        fn part(self: Fields) Part {
            return .{
                .title = self.heading(),
                .fold = self.fold,
                .id = if (self.id) |id| id.text else null,
                .layout = self.layout,
                .audience = self.audience.audience,
                .file = self.file,
                .actions = self.actions.items,
                .bundle = if (self.bundle) |bundle| bundle.bundle else .{},
                .parts = self.parts.items,
            };
        }

        fn heading(self: Fields) ?content.Block {
            const title = self.title orelse return null;
            return if (title.block.text.len > 0) title.block else null;
        }

        pub fn check(self: Fields) ?[]const u8 {
            const titled = self.heading() != null;
            if (self.fold != null and !titled) return "a part with fold needs a title";
            if (self.actions.items.len > max_actions) {
                return std.fmt.comptimePrint("a part may have at most {d} actions", .{max_actions});
            }
            if (self.layout != .tabs) {
                if (titled or self.actions.items.len > 0 or self.bundle != null) return null;
                return "a part needs a title, a bundle, actions, or layout = \"tabs\"";
            }
            if (self.parts.items.len == 0) return "a part with layout \"tabs\" needs at least one child part";
            for (self.parts.items) |child| {
                if (child.heading() == null) return "each child of a tabs part needs a title";
                if (child.fold != null) return "a direct child of a tabs part cannot have fold";
            }
            return null;
        }
    };
};

/// The list of readers that `push` writes, such as `{ "model" }`.
const Audience = struct {
    audience: content.Audience = .both,

    pub fn fromLua(reader: *lua.Reader, path: *const lua.Path, index: c_int) Audience {
        const json = reader.value(lua.Json, path, index).text;
        const audience = std.json.parseFromSliceLeaky(content.Audience, reader.arena, json, .{}) catch |err| {
            if (err == error.OutOfMemory) lua.outOfMemory(reader.state);
            reader.mustBe(path, "a list of \"model\" and \"ui\"");
        };
        return .{ .audience = audience };
    }
};

const TextRules = struct { max: usize, newlines: bool = false, name: bool = false };

/// Text without control characters. A name is trimmed and not empty.
fn Plain(comptime rules: TextRules) type {
    return struct {
        text: []const u8,

        const Self = @This();

        pub fn fromLua(reader: *lua.Reader, path: *const lua.Path, index: c_int) Self {
            const text = reader.value([]const u8, path, index);
            for (text) |byte| {
                if (rules.newlines and (byte == '\n' or byte == '\r')) continue;
                if (std.ascii.isControl(byte)) reader.fail("{f} must not contain control characters", .{path.*});
            }
            const kept = if (rules.name) std.mem.trim(u8, text, &std.ascii.whitespace) else text;
            if (rules.name and kept.len == 0) reader.mustBe(path, "a non-empty string");
            if (kept.len > rules.max) reader.fail("{f} exceeds {d} bytes", .{ path.*, rules.max });
            return .{ .text = kept };
        }

        /// The text, or null when it is missing or empty.
        fn orNull(self: ?Self) ?[]const u8 {
            const given = self orelse return null;
            return if (given.text.len > 0) given.text else null;
        }
    };
}

/// The arguments of an action, as JSON.
const Args = struct {
    json: protocol.Json = .{},

    pub fn fromLua(reader: *lua.Reader, path: *const lua.Path, index: c_int) Args {
        if (c.lua_type(reader.state, index) != c.LUA_TTABLE) reader.mustBe(path, "a table");
        var problem: []const u8 = "";
        const text = lua.toJsonLimited(
            reader.arena,
            reader.state,
            index,
            max_action_args_bytes,
            &problem,
        ) catch |err| switch (err) {
            error.OutOfMemory => lua.outOfMemory(reader.state),
            error.LimitExceeded => reader.fail("{f} exceeds {d} KB", .{ path.*, max_action_args_bytes / 1024 }),
            error.Unsupported => reader.fail("{f}: {s}", .{ path.*, problem }),
        };
        return .{ .json = .{ .text = text } };
    }
};

const Actions = struct {
    items: []const Part.Action = &.{},

    pub fn fromLua(reader: *lua.Reader, path: *const lua.Path, index: c_int) Actions {
        const given = reader.value([]const Action, path, index);
        const items = reader.arena.alloc(Part.Action, given.len) catch lua.outOfMemory(reader.state);
        for (items, given) |*item, action| item.* = action.action();
        return .{ .items = items };
    }
};

const Action = struct {
    name: Plain(.{ .max = lua_ui.max_action_name_bytes, .name = true }),
    label: ?Label = null,
    icon: ?Icon = null,
    args: Args = .{},

    const Label = Plain(.{ .max = max_action_label_bytes });
    const Icon = Plain(.{ .max = max_action_icon_bytes });

    fn action(self: Action) Part.Action {
        return .{
            .name = self.name.text,
            .label = Label.orNull(self.label),
            .icon = Icon.orNull(self.icon),
            .args = self.args.json,
        };
    }
};

const Input = struct {
    action: Plain(.{ .max = lua_ui.max_action_name_bytes, .name = true }),
    placeholder: ?Placeholder = null,
    label: ?Label = null,
    icon: ?Icon = null,
    value: ?Plain(.{ .max = max_input_value_bytes, .newlines = true }) = null,
    field: ?Plain(.{ .max = max_input_field_bytes, .name = true }) = null,
    args: Args = .{},

    const Placeholder = Plain(.{ .max = max_input_placeholder_bytes });
    const Label = Plain(.{ .max = max_input_label_bytes });
    const Icon = Plain(.{ .max = max_input_icon_bytes });

    pub fn check(self: Input) ?[]const u8 {
        const args = self.args.json.text;
        return if (args.len > 0 and args[0] != '{') "args must be a JSON object" else null;
    }

    fn json(self: Input, reader: *lua.Reader) []const u8 {
        const input: content.PartInput = .{
            .action = self.action.text,
            .placeholder = Placeholder.orNull(self.placeholder),
            .label = Label.orNull(self.label),
            .icon = Icon.orNull(self.icon),
            .value = if (self.value) |value| value.text else null,
            .field = if (self.field) |field| field.text else null,
            .args = self.args.json,
        };
        return std.json.Stringify.valueAlloc(reader.arena, input, .{}) catch lua.outOfMemory(reader.state);
    }
};

const Bundle = struct {
    bundle: content.Bundle,

    pub fn fromLua(reader: *lua.Reader, path: *const lua.Path, index: c_int) Bundle {
        const given = reader.value(lua.Named(Value), path, index).items;
        const entries = reader.arena.alloc(content.Bundle.Entry, given.len) catch lua.outOfMemory(reader.state);
        for (entries, given) |*entry, item| entry.* = .{ .mime = item.name, .value = item.value.value };
        return .{ .bundle = .{ .entries = entries } };
    }

    const Value = struct {
        value: @FieldType(content.Bundle.Entry, "value"),

        /// The name in `path` is the MIME type.
        pub fn fromLua(reader: *lua.Reader, path: *const lua.Path, index: c_int) Value {
            const mime = path.field.name;
            if (lua_content.Media.at(reader.state, index)) |media| {
                if (!std.mem.eql(u8, mime, media.mime)) {
                    reader.fail("{f} has an image of type {s}", .{ path.*, media.mime });
                }
                return .{ .value = .{ .text = media.read(reader).data } };
            }
            if (std.mem.eql(u8, mime, content.mime_input)) {
                return .{ .value = .{ .json = reader.value(Input, path, index).json(reader) } };
            }
            if (std.mem.eql(u8, mime, content.mime_segments)) {
                const json = reader.value(lua.Json, path, index).text;
                const entry = reader.arena.print("{{\"{s}\":{s}}}", .{ mime, json }) catch
                    lua.outOfMemory(reader.state);
                const bundle = std.json.parseFromSliceLeaky(content.Bundle, reader.arena, entry, .{}) catch |err| {
                    if (err == error.OutOfMemory) lua.outOfMemory(reader.state);
                    reader.mustBe(path, "styled text");
                };
                return .{ .value = bundle.entries[0].value };
            }
            if (c.lua_type(reader.state, index) == c.LUA_TSTRING) {
                return .{ .value = .{ .text = reader.value([]const u8, path, index) } };
            }
            return .{ .value = .{ .json = reader.value(lua.Json, path, index).text } };
        }
    };
};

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
    rest.deferred = null;
    rest.bundle = .{};
    const encoded = std.json.Stringify.valueAlloc(arena, rest, .{ .emit_null_optional_fields = false }) catch
        lua.outOfMemory(state);
    lua.pushJsonText(state, arena, encoded);
    if (part.bundle.entries.len == 0) {
        c.lua_pushnil(state);
    } else {
        c.lua_createtable(state, 0, @intCast(part.bundle.entries.len));
        for (part.bundle.entries) |entry| {
            lua.pushString(state, entry.mime);
            switch (entry.value) {
                .text => |text| lua.pushString(state, text),
                else => {
                    const value = std.json.Stringify.valueAlloc(arena, entry.value, .{}) catch lua.outOfMemory(state);
                    lua.pushJsonText(state, arena, value);
                },
            }
            c.lua_rawset(state, -3);
        }
    }
    c.lua_setfield(state, -2, "bundle");
    if (part.heading()) |title| {
        pushBlock(state, title);
        c.lua_setfield(state, -2, "title");
    }
}

/// Pushes `block` as a `jig.Segment`: a string, or a list of spans.
pub fn pushBlock(state: State, block: content.Block) void {
    const plain = for (block.runs) |run| {
        if (!std.meta.eql(run.style, .{})) break false;
    } else true;
    if (plain) return lua.pushString(state, block.text);
    c.lua_createtable(state, @intCast(block.runs.len), 0);
    for (block.runs, 1..) |run, number| {
        lua_ui.pushSpan(state, .{ .text = block.slice(run), .style = run.style });
        c.lua_rawseti(state, -2, @intCast(number));
    }
}
