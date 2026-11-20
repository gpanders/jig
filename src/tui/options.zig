//! The options of the TUI, which `ui_attach` hooks in Lua change, and the
//! look they give the view.

const std = @import("std");
const vaxis = @import("vaxis");

const content = @import("../ui/content.zig");
const gutters = @import("view/gutter.zig");
const themes = @import("view/theme.zig");

/// The name of the TUI, which Lua code compares with `ui.name`.
pub const name = "tui";

pub const Options = struct {
    marks: Marks = .{},
    cursor: Cursor = .{},
    /// Whether the tool calls of one reply that follow each other share a row.
    group_tool_calls: bool = true,
    /// The most rows that the open body of a tool call shows. 0 shows all.
    open_call_rows: u16 = 20,
};

/// The marks in the gutter, each one cell wide.
pub const Marks = struct {
    user: Mark = .{ .span = .{ .text = "\u{25b6}" } },
    assistant: Mark = .{ .span = .{ .text = "\u{25b6}" } },
    /// Something that happened, which the model hears.
    event: Mark = .{ .span = .{ .text = "\u{25c6}" } },
    /// A tool call that runs. A spinner turns.
    running: Mark = .{ .span = content.spinner("\u{25d0}\n\u{25d3}\n\u{25d1}\n\u{25d2}", 100) },
    done: Mark = .{ .span = .{ .text = "\u{2713}" } },
    failed: Mark = .{ .span = .{ .text = "\u{2717}" } },
};

pub const Cursor = struct {
    style: enum { block, beam, underline } = .beam,
    blink: bool = true,

    fn shape(self: Cursor) vaxis.Cell.CursorShape {
        return switch (self.style) {
            .block => if (self.blink) .block_blink else .block,
            .beam => if (self.blink) .beam_blink else .beam,
            .underline => if (self.blink) .underline_blink else .underline,
        };
    }
};

/// A span as Lua code writes it: a string, or `[text, attrs]` with `role`,
/// `bold`, `italic` and `spinner` seconds.
pub const Mark = struct {
    span: content.Span,

    pub fn jsonStringify(self: Mark, jws: anytype) !void {
        const style = self.span.style;
        if (std.meta.eql(style, content.Style{})) return jws.write(self.span.text);
        try jws.beginArray();
        try jws.write(self.span.text);
        try jws.beginObject();
        if (style.role != .normal) {
            try jws.objectField("role");
            try jws.write(style.role.name());
        }
        inline for (.{ "bold", "italic" }) |field| if (@field(style, field)) {
            try jws.objectField(field);
            try jws.write(true);
        };
        if (style.spinner) |spin| {
            try jws.objectField("spinner");
            try jws.write(@as(f64, @floatFromInt(spin.interval_ms)) / std.time.ms_per_s);
        }
        try jws.endObject();
        try jws.endArray();
    }
};

/// Reads options from JSON into `arena`. An option that is left out keeps
/// its default, and one the TUI does not have is skipped. Sets `problem` to
/// what is wrong when the options cannot be read.
pub fn read(arena: std.mem.Allocator, json: []const u8, problem: *[]const u8) error{ Invalid, OutOfMemory }!Options {
    const value = std.json.parseFromSliceLeaky(std.json.Value, arena, json, .{ .allocate = .alloc_always }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {
            problem.* = "the options are not JSON";
            return error.Invalid;
        },
    };
    var options: Options = .{};
    try readInto(Options, arena, &options, value, "", problem);
    return options;
}

fn readInto(comptime T: type, arena: std.mem.Allocator, out: *T, value: std.json.Value, path: []const u8, problem: *[]const u8) error{ Invalid, OutOfMemory }!void {
    const bad = struct {
        fn at(gpa: std.mem.Allocator, slot: *[]const u8, where: []const u8, comptime what: []const u8) error{ Invalid, OutOfMemory } {
            slot.* = try std.fmt.allocPrint(gpa, "{s} must be {s}", .{ if (where.len == 0) "the options" else where, what });
            return error.Invalid;
        }
    };
    switch (T) {
        Mark => {
            out.* = .{ .span = try readSpan(value) orelse return bad.at(arena, problem, path, "a string or a span such as { \"x\", { role = \"accent\" } }") };
            for (try frames(arena, out.span)) |frame| {
                if (vaxis.gwidth.gwidth(frame, .unicode) != 1) return bad.at(arena, problem, path, "one cell wide");
            }
        },
        bool => out.* = switch (value) {
            .bool => |flag| flag,
            else => return bad.at(arena, problem, path, "true or false"),
        },
        else => switch (@typeInfo(T)) {
            .int => {
                const number = if (value == .integer) std.math.cast(T, value.integer) else null;
                out.* = number orelse return bad.at(arena, problem, path, std.fmt.comptimePrint(
                    "a whole number from {d} to {d}",
                    .{ std.math.minInt(T), std.math.maxInt(T) },
                ));
            },
            .@"enum" => |info| {
                const text = if (value == .string) value.string else "";
                out.* = std.meta.stringToEnum(T, text) orelse
                    return bad.at(arena, problem, path, comptime choices(info.field_names));
            },
            .@"struct" => |info| {
                if (value != .object) return bad.at(arena, problem, path, "a table");
                inline for (info.field_names, info.field_types) |field, Field| if (value.object.get(field)) |inner| {
                    const at = if (path.len == 0) field else try std.fmt.allocPrint(arena, "{s}.{s}", .{ path, field });
                    try readInto(Field, arena, &@field(out, field), inner, at, problem);
                };
            },
            else => comptime unreachable,
        },
    }
}

fn choices(comptime names: []const [:0]const u8) []const u8 {
    var text: []const u8 = "";
    for (names, 0..) |field, index| {
        const join = if (index == 0) "" else if (index == names.len - 1) " or " else ", ";
        text = text ++ join ++ "\"" ++ field ++ "\"";
    }
    return text;
}

fn readSpan(value: std.json.Value) error{OutOfMemory}!?content.Span {
    switch (value) {
        .string => |text| return .{ .text = text },
        .array => |array| {
            if (array.items.len == 0 or array.items.len > 2 or array.items[0] != .string) return null;
            var span: content.Span = .{ .text = array.items[0].string };
            if (array.items.len == 1) return span;
            const attrs = switch (array.items[1]) {
                .object => |object| object,
                else => return null,
            };
            var fields = attrs.iterator();
            while (fields.next()) |field| {
                const key = field.key_ptr.*;
                const inner = field.value_ptr.*;
                if (std.mem.eql(u8, key, "role")) {
                    span.style.role = content.Role.parse(if (inner == .string) inner.string else "") orelse return null;
                } else if (std.mem.eql(u8, key, "bold") or std.mem.eql(u8, key, "italic")) {
                    if (inner != .bool) return null;
                    if (key[0] == 'b') span.style.bold = inner.bool else span.style.italic = inner.bool;
                } else if (std.mem.eql(u8, key, "spinner")) {
                    const seconds: f64 = switch (inner) {
                        .float => |number| number,
                        .integer => |number| @floatFromInt(number),
                        else => return null,
                    };
                    if (!(seconds >= 0.05 and seconds <= 60)) return null;
                    span.style.spinner = .{ .interval_ms = @intFromFloat(@round(seconds * std.time.ms_per_s)) };
                } else return null;
            }
            return span;
        },
        else => return null,
    }
}

/// The frames of a span: its lines when it spins, else its text.
fn frames(arena: std.mem.Allocator, span: content.Span) error{OutOfMemory}![]const []const u8 {
    if (span.style.spinner == null) return arena.dupe([]const u8, &.{span.text});
    var list: std.ArrayList([]const u8) = .empty;
    var lines = std.mem.splitScalar(u8, span.text, '\n');
    while (lines.next()) |line| try list.append(arena, line);
    return list.items;
}

/// How the view draws what the options set.
pub const Look = struct {
    user: gutters.Mark,
    assistant: gutters.Mark,
    event: gutters.Mark,
    done: gutters.Mark,
    failed: gutters.Mark,
    /// The frames of the mark of a running call, one per line, and how often
    /// it is drawn again. A mark that does not spin is drawn each second for
    /// the time the call has run.
    running: struct { text: []const u8, interval_ms: u16, style: vaxis.Style },
    cursor: vaxis.Cell.CursorShape,
    open_call_rows: u16,

    pub const default: Look = of(.{}, &themes.default);

    /// Each mark has the style of its kind in `theme`, with the role and the
    /// attributes of its span over it.
    pub fn of(options: Options, theme: *const themes.Theme) Look {
        const marks = options.marks;
        const spin = marks.running.span.style.spinner;
        return .{
            .user = mark(marks.user, theme.user_mark, theme),
            .assistant = mark(marks.assistant, theme.assistant_mark, theme),
            .event = mark(marks.event, theme.event, theme),
            .done = mark(marks.done, theme.done, theme),
            .failed = mark(marks.failed, theme.failed, theme),
            .running = .{
                .text = if (spin != null) marks.running.span.text else firstLine(marks.running.span.text),
                .interval_ms = if (spin) |found| found.interval_ms else std.time.ms_per_s,
                .style = style(marks.running.span.style, theme.running, theme),
            },
            .cursor = options.cursor.shape(),
            .open_call_rows = options.open_call_rows,
        };
    }

    fn mark(given: Mark, base: vaxis.Style, theme: *const themes.Theme) gutters.Mark {
        return .{ .glyph = firstLine(given.span.text), .style = style(given.span.style, base, theme) };
    }

    fn style(given: content.Style, base: vaxis.Style, theme: *const themes.Theme) vaxis.Style {
        var over = if (given.role == .normal) vaxis.Style{} else theme.role(given.role);
        over.bold = over.bold or given.bold;
        over.italic = over.italic or given.italic;
        return themes.merge(base, over);
    }

    fn firstLine(text: []const u8) []const u8 {
        return text[0 .. std.mem.indexOfScalar(u8, text, '\n') orelse text.len];
    }
};

const testing = std.testing;

test "the Lua annotations name each option" {
    const annotations = @embedFile("options.lua");
    inline for (.{ .{ Options, "jig.ui.TuiOptions" }, .{ Marks, "jig.ui.TuiMarks" }, .{ Cursor, "jig.ui.TuiCursor" } }) |pair| {
        const start = std.mem.indexOf(u8, annotations, "---@class " ++ pair[1]) orelse return error.TestUnexpectedResult;
        const rest = annotations[start..];
        const block = rest[0 .. std.mem.indexOf(u8, rest, "\n\n") orelse rest.len];
        const names = @typeInfo(pair[0]).@"struct".field_names;
        inline for (names) |field| {
            try testing.expect(std.mem.indexOf(u8, block, "\n---@field " ++ field ++ " ") != null);
        }
        try testing.expectEqual(names.len, std.mem.count(u8, block, "\n---@field "));
    }
    const styles = comptime blk: {
        var text: []const u8 = "";
        for (@typeInfo(@FieldType(Cursor, "style")).@"enum".field_names, 0..) |style, index| {
            text = text ++ (if (index == 0) "" else "|") ++ "\"" ++ style ++ "\"";
        }
        break :blk text;
    };
    try testing.expect(std.mem.indexOf(u8, annotations, "---@field style " ++ styles ++ "\n") != null);
}

test "the defaults written as JSON read back as the defaults" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const json = try std.json.Stringify.valueAlloc(arena, Options{}, .{});
    var problem: []const u8 = "";
    try testing.expectEqualDeep(Options{}, try read(arena, json, &problem));
}

test "a mark reads from a string or a span as Lua writes it, and options left out keep their defaults" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var problem: []const u8 = "";
    const options = try read(arena,
        \\{"marks":{"user":">","done":["+",{"role":"added","bold":true}],"failed":["!",{"role":"error"}],"running":["a\nb",{"spinner":0.2}]},
        \\ "cursor":{"style":"block","blink":false},"unknown":1,"group_tool_calls":false,"open_call_rows":8}
    , &problem);
    try testing.expect(!options.group_tool_calls);
    try testing.expectEqual(@as(u16, 8), options.open_call_rows);
    try testing.expectEqualStrings(">", options.marks.user.span.text);
    try testing.expectEqual(content.Role.added, options.marks.done.span.style.role);
    try testing.expect(options.marks.done.span.style.bold);
    try testing.expectEqual(content.Role.err, options.marks.failed.span.style.role);
    try testing.expectEqualStrings("\u{25c6}", options.marks.event.span.text);
    try testing.expectEqual(@as(u16, 200), options.marks.running.span.style.spinner.?.interval_ms);
    const written = try std.json.Stringify.valueAlloc(arena, options, .{});
    try testing.expect(std.mem.indexOf(u8, written, "\"role\":\"error\"") != null);
    try testing.expectEqualDeep(options, try read(arena, written, &problem));

    const look: Look = .of(options, &themes.default);
    try testing.expectEqualStrings("+", look.done.glyph);
    try testing.expectEqual(themes.default.role(.added).fg, look.done.style.fg);
    try testing.expect(look.done.style.bold);
    // Without a role, a mark keeps the style of its kind.
    try testing.expectEqual(themes.default.user_mark.fg, look.user.style.fg);
    try testing.expectEqualStrings("a\nb", look.running.text);
    try testing.expectEqual(@as(u16, 200), look.running.interval_ms);
    try testing.expectEqual(vaxis.Cell.CursorShape.block, look.cursor);
    try testing.expectEqual(@as(u16, 8), look.open_call_rows);
}

test "the interval of a spinner reads back as the milliseconds it was written from" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var problem: []const u8 = "";
    var options: Options = .{};
    options.marks.running.span.style.spinner = .{ .interval_ms = 1001 };
    const written = try std.json.Stringify.valueAlloc(arena, options, .{});
    const back = try read(arena, written, &problem);
    try testing.expectEqual(@as(u16, 1001), back.marks.running.span.style.spinner.?.interval_ms);
}

test "an option of the wrong kind or a mark that is not one cell wide names the option" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const cases = [_]struct { []const u8, []const u8 }{
        .{ "{\"cursor\":{\"style\":\"square\"}}", "cursor.style must be \"block\", \"beam\" or \"underline\"" },
        .{ "{\"cursor\":{\"blink\":1}}", "cursor.blink must be true or false" },
        .{ "{\"marks\":{\"done\":\"ok\"}}", "marks.done must be one cell wide" },
        .{ "{\"marks\":{\"running\":[\"a\\nbc\",{\"spinner\":0.1}]}}", "marks.running must be one cell wide" },
        .{ "{\"marks\":{\"failed\":[\"x\",{\"role\":\"loud\"}]}}", "marks.failed must be a string or a span such as { \"x\", { role = \"accent\" } }" },
        .{ "{\"marks\":{\"failed\":[\"x\",{\"role\":\"err\"}]}}", "marks.failed must be a string or a span such as { \"x\", { role = \"accent\" } }" },
        .{ "{\"marks\":3}", "marks must be a table" },
        .{ "{\"group_tool_calls\":1}", "group_tool_calls must be true or false" },
        .{ "{\"open_call_rows\":-1}", "open_call_rows must be a whole number from 0 to 65535" },
        .{ "{\"open_call_rows\":2.5}", "open_call_rows must be a whole number from 0 to 65535" },
        .{ "[", "the options are not JSON" },
    };
    for (cases) |case| {
        var problem: []const u8 = "";
        try testing.expectError(error.Invalid, read(arena, case[0], &problem));
        try testing.expectEqualStrings(case[1], problem);
    }
}
