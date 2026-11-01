//! Draws the transcript, the prompt editor and the status rows into a window.

const std = @import("std");
const vaxis = @import("vaxis");

const agent = @import("agent.zig");
const editors = @import("editor.zig");
const transcripts = @import("transcript.zig");

const Cell = vaxis.Cell;
const Style = vaxis.Style;

pub const spinner_frames = "⠋⠙⠹⠸⠼⠴⠦⠧⠇⠏";

pub const Status = struct {
    working: bool = false,
    spinner_frame: usize = 0,
    model: []const u8 = "",
    cwd: []const u8 = "",
};

/// Rows scrolled up from the newest output; zero follows new output.
pub const Scroll = struct {
    offset: usize = 0,
    /// Rows rendered last frame, used to keep a scrolled-up view in place.
    last_total: usize = 0,

    pub fn up(self: *Scroll, rows: usize, max_offset: usize) void {
        self.offset = @min(self.offset + rows, max_offset);
    }

    pub fn down(self: *Scroll, rows: usize) void {
        self.offset -|= rows;
    }
};

/// Strings written into cells must outlive the frame, because vaxis cells keep
/// pointers to the graphemes they were given. The caller owns the frame.
pub const Frame = struct {
    arena: std.heap.ArenaAllocator,

    pub fn init(gpa: std.mem.Allocator) Frame {
        return .{ .arena = .init(gpa) };
    }

    pub fn deinit(self: *Frame) void {
        self.arena.deinit();
    }
};

pub fn draw(
    frame: *Frame,
    win: vaxis.Window,
    transcript: *const transcripts.Transcript,
    editor: *editors.Editor,
    status: Status,
    scroll: *Scroll,
) !void {
    _ = frame.arena.reset(.retain_capacity);
    const arena = frame.arena.allocator();

    win.clear();
    if (win.height < 4 or win.width < 2) return;

    const prompt_rows = @min(try editor.height(arena, win.width), win.height - 3);
    const bottom_border: u16 = win.height - 2;
    const editor_top: u16 = bottom_border - @as(u16, @intCast(prompt_rows));
    const top_border: u16 = editor_top - 1;
    const viewport: u16 = top_border;

    const lines = try buildLines(arena, transcript, win.width);
    const total: usize = lines.len;
    const hidden = total -| viewport;
    // A view that the user scrolled up keeps its rows when output arrives.
    if (scroll.offset > 0) scroll.offset = @min(scroll.offset + (total -| scroll.last_total), hidden);
    if (scroll.offset > hidden) scroll.offset = hidden;
    scroll.last_total = total;
    const first = hidden - scroll.offset;
    for (lines[first..@min(total, first + viewport)], 0..) |line, row| {
        try drawLine(win, @intCast(row), line);
    }

    try drawBorders(win, arena, top_border, bottom_border, status);
    try drawEditor(win, editor, arena, editor_top, @intCast(prompt_rows));
    try drawFooter(win, arena, status);
}

const Line = struct {
    /// Drawn in bold before the rest of the line; used for a tool name.
    prefix: []const u8 = "",
    text: []const u8 = "",
    style: Style = .{},
    /// Left inset for blocks that pad their content.
    pad: u16 = 0,
    /// Paints the whole row with the style background.
    full: bool = false,
};

fn buildLines(arena: std.mem.Allocator, transcript: *const transcripts.Transcript, width: u16) ![]const Line {
    var lines: std.ArrayList(Line) = .empty;
    for (transcript.items.items, 0..) |item, index| {
        if (index > 0) try lines.append(arena, .{});
        switch (item) {
            .user => |text| {
                const style: Style = .{ .bg = .{ .index = 8 } };
                try lines.append(arena, .{ .style = style, .full = true });
                try appendWrapped(arena, &lines, text, style, 1, width -| 2, true);
                try lines.append(arena, .{ .style = style, .full = true });
            },
            .assistant_text => |text| try appendWrapped(arena, &lines, text, .{}, 0, width, false),
            .thinking => |text| try appendWrapped(arena, &lines, text, .{ .italic = true }, 0, width, false),
            .tool => |tool| {
                const style: Style = .{ .bg = .{ .index = switch (tool.state) {
                    .running => 8,
                    .ok => 2,
                    .failed => 1,
                } } };
                try lines.append(arena, .{ .style = style, .full = true });
                const params = try paramsText(arena, tool);
                const first = try joinText(arena, &.{ tool.name, " ", params });
                const elapsed = if (tool.elapsed_ns) |nanos| try elapsedText(arena, nanos) else "";
                try appendWrapped(arena, &lines, first, style, 1, width -| 2, true);
                if (lines.items.len > 0) {
                    const named = &lines.items[lines.items.len - 1];
                    if (std.mem.startsWith(u8, named.text, tool.name)) {
                        named.prefix = named.text[0..tool.name.len];
                        named.text = named.text[tool.name.len..];
                    }
                }
                if (elapsed.len > 0) {
                    // The time sits on the first line of the block, one cell from the right edge.
                    const first_line = &lines.items[lines.items.len -| 1];
                    const used = columns(first_line.prefix) + columns(first_line.text) + first_line.pad;
                    const span = @as(u16, @intCast(elapsed.len));
                    // One padding cell stays free on the right of the block.
                    const edge = width -| 1;
                    if (used + span < edge) {
                        first_line.text = try joinText(arena, &.{ first_line.text, try spaces(arena, edge - used - span), elapsed });
                    }
                }
                if (tool.state != .running and tool.display.len > 0) {
                    try appendWrapped(arena, &lines, firstLines(tool.display, 15), style, 1, width -| 2, true);
                }
                try lines.append(arena, .{ .style = style, .full = true });
            },
            .notice => |notice| {
                const style: Style = .{ .fg = .{ .index = if (notice.level == .err) 1 else 3 } };
                try lines.append(arena, .{ .text = try ellipsize(arena, notice.text, width), .style = style });
            },
        }
    }
    return lines.items;
}

/// Splits text into rows of at most `width` columns, preferring spaces.
fn appendWrapped(
    arena: std.mem.Allocator,
    lines: *std.ArrayList(Line),
    text: []const u8,
    style: Style,
    pad: u16,
    width: u16,
    full: bool,
) !void {
    if (text.len == 0) {
        try lines.append(arena, .{ .style = style, .pad = pad, .full = full });
        return;
    }
    var start: usize = 0;
    while (start <= text.len) {
        const end = rowEnd(text, start, width);
        try lines.append(arena, .{ .text = text[start..end], .style = style, .pad = pad, .full = full });
        if (end >= text.len) break;
        start = if (text[end] == '\n') end + 1 else end;
        if (start >= text.len) {
            try lines.append(arena, .{ .style = style, .pad = pad, .full = full });
            break;
        }
    }
}

fn rowEnd(text: []const u8, start: usize, width: u16) usize {
    var columns_used: usize = 0;
    var offset = start;
    var break_at: ?usize = null;
    var iter = vaxis.unicode.graphemeIterator(text[start..]);
    while (iter.next()) |grapheme| {
        const bytes = grapheme.bytes(text[start..]);
        if (std.mem.eql(u8, bytes, "\n")) return offset;
        const glyph_width = vaxis.gwidth.gwidth(bytes, .wcwidth);
        if (columns_used + glyph_width > width) {
            return break_at orelse if (offset == start) offset + bytes.len else offset;
        }
        columns_used += glyph_width;
        offset += bytes.len;
        if (std.mem.eql(u8, bytes, " ")) break_at = offset;
    }
    return offset;
}

fn columns(text: []const u8) u16 {
    var total: u16 = 0;
    var iter = vaxis.unicode.graphemeIterator(text);
    while (iter.next()) |grapheme| total += vaxis.gwidth.gwidth(grapheme.bytes(text), .wcwidth);
    return total;
}

fn spaces(arena: std.mem.Allocator, count: u16) ![]const u8 {
    const buffer = try arena.alloc(u8, count);
    @memset(buffer, ' ');
    return buffer;
}

fn drawLine(win: vaxis.Window, row: u16, line: Line) !void {
    if (line.full and line.style.bg != .default) {
        var col: u16 = 0;
        while (col < win.width) : (col += 1) win.writeCell(col, row, .{ .style = line.style });
    }
    var col = line.pad;
    if (line.prefix.len > 0) {
        var bold = line.style;
        bold.bold = true;
        var prefix_segment = [_]vaxis.Segment{.{ .text = line.prefix, .style = bold }};
        _ = win.print(&prefix_segment, .{ .row_offset = row, .col_offset = col, .wrap = .none });
        col += columns(line.prefix);
    }
    if (line.text.len == 0) return;
    var segment = [_]vaxis.Segment{.{ .text = line.text, .style = line.style }};
    _ = win.print(&segment, .{ .row_offset = row, .col_offset = col, .wrap = .none });
}

fn drawBorders(win: vaxis.Window, arena: std.mem.Allocator, top: u16, bottom: u16, status: Status) !void {
    try fillRow(win, bottom, "─", .{});
    if (!status.working) {
        try fillRow(win, top, "─", .{});
        return;
    }
    try fillRow(win, top, "─", .{});
    win.writeCell(1, top, .{ .char = .{ .grapheme = " ", .width = 1 } });
    const frame = spinner_frames[(status.spinner_frame % 10) * 3 ..][0..3];
    const label = try joinText(arena, &.{ frame, " Working " });
    var segment = [_]vaxis.Segment{.{ .text = label }};
    _ = win.print(&segment, .{ .row_offset = top, .col_offset = 2, .wrap = .none });
}

fn fillRow(win: vaxis.Window, row: u16, glyph: []const u8, style: Style) !void {
    var col: u16 = 0;
    while (col < win.width) : (col += 1) {
        win.writeCell(col, row, .{ .char = .{ .grapheme = glyph, .width = 1 }, .style = style });
    }
}

fn drawEditor(win: vaxis.Window, editor: *editors.Editor, arena: std.mem.Allocator, top: u16, height: u16) !void {
    const rows = try editor.rows(arena, win.width);
    const cursor_row = cursorRow(rows, editor.cursor);
    var index: usize = 0;
    var row: u16 = 0;
    while (row < height) : (row += 1) {
        index = editor.scroll + row;
        if (index >= rows.len) break;
        var segment = [_]vaxis.Segment{.{ .text = editor.slice()[rows[index].start..rows[index].end] }};
        _ = win.print(&segment, .{ .row_offset = top + row, .wrap = .none });
    }
    if (cursor_row >= editor.scroll and cursor_row < editor.scroll + height) {
        const cursor_line = rows[cursor_row];
        const column = columns(editor.slice()[cursor_line.start..editor.cursor]);
        win.showCursor(column, top + @as(u16, @intCast(cursor_row - editor.scroll)));
    }
}

fn cursorRow(rows: []const editors.Row, cursor: usize) usize {
    var index: usize = 0;
    for (rows, 0..) |row, i| {
        if (cursor >= row.start) index = i;
    }
    return index;
}

fn drawFooter(win: vaxis.Window, arena: std.mem.Allocator, status: Status) !void {
    const row = win.height - 1;
    const left = try joinText(arena, &.{ status.model, " · ", status.cwd });
    var left_segment = [_]vaxis.Segment{.{ .text = left }};
    _ = win.print(&left_segment, .{ .row_offset = row, .wrap = .none });

    if (!status.working) return;
    const right = "esc to interrupt";
    const width = columns(right);
    if (win.width <= width) return;
    var right_segment = [_]vaxis.Segment{.{ .text = right }};
    _ = win.print(&right_segment, .{ .row_offset = row, .col_offset = win.width - width, .wrap = .none });
}

/// Parameters shown on the first line of a tool block.
fn paramsText(arena: std.mem.Allocator, tool: transcripts.Tool) ![]const u8 {
    const parsed = std.json.parseFromSlice(std.json.Value, arena, tool.args_json, .{}) catch return "";
    const object = switch (parsed.value) {
        .object => |map| map,
        else => return "",
    };

    if (std.mem.eql(u8, tool.name, "bash")) {
        const command = jsonString(object, "command") orelse "";
        const cwd = jsonString(object, "cwd") orelse "";
        return joinText(arena, &.{ command, " (", cwd, ")" });
    }
    if (std.mem.eql(u8, tool.name, "write")) return jsonString(object, "path") orelse "";

    var names: std.ArrayList(u8) = .empty;
    var changes: usize = 0;
    if (object.get("files")) |files| switch (files) {
        .array => |list| for (list.items, 0..) |entry, index| {
            const file = switch (entry) {
                .object => |map| map,
                else => continue,
            };
            if (index > 0) try names.appendSlice(arena, ", ");
            try names.appendSlice(arena, jsonString(file, "path") orelse "");
            if (file.get("changes")) |change_list| switch (change_list) {
                .array => |array| changes += array.items.len,
                else => {},
            };
        },
        else => {},
    };
    if (changes > 0) {
        var digits: [20]u8 = undefined;
        return joinText(arena, &.{ names.items, " (", decimal(&digits, changes), " change(s))" });
    }
    return names.items;
}

fn jsonString(object: std.json.ObjectMap, name: []const u8) ?[]const u8 {
    const value = object.get(name) orelse return null;
    return switch (value) {
        .string => |text| text,
        else => null,
    };
}

const testing = std.testing;

const Fixture = struct {
    screen: vaxis.Screen,
    win: vaxis.Window,

    fn init(self: *Fixture, rows: u16, cols: u16) !void {
        self.screen = try vaxis.Screen.init(testing.allocator, .{ .rows = rows, .cols = cols, .x_pixel = 0, .y_pixel = 0 });
        self.win = .{
            .x_off = 0,
            .y_off = 0,
            .parent_x_off = 0,
            .parent_y_off = 0,
            .width = cols,
            .height = rows,
            .screen = &self.screen,
        };
    }

    fn deinit(self: *Fixture) void {
        self.screen.deinit(testing.allocator);
    }

    fn row(self: *Fixture, line: u16, arena: std.mem.Allocator) ![]const u8 {
        var text: std.ArrayList(u8) = .empty;
        var col: u16 = 0;
        while (col < self.win.width) : (col += 1) {
            const cell = self.screen.readCell(col, line).?;
            try text.appendSlice(arena, cell.char.grapheme);
        }
        return text.items;
    }

    fn style(self: *Fixture, col: u16, line: u16) Style {
        return self.screen.readCell(col, line).?.style;
    }
};

const Draw = struct {
    frame: Frame,
    fixture: Fixture,
    transcript: transcripts.Transcript,
    editor: editors.Editor,
    scroll: Scroll = .{},
    status: Status = .{ .model = "fake", .cwd = "/tmp" },

    fn init(self: *Draw, rows: u16, cols: u16) !void {
        self.frame = Frame.init(testing.allocator);
        self.scroll = .{};
        self.status = .{ .model = "fake", .cwd = "/tmp" };
        self.transcript = transcripts.Transcript.init(testing.allocator);
        self.editor = editors.Editor.init(testing.allocator);
        try self.fixture.init(rows, cols);
    }

    fn deinit(self: *Draw) void {
        self.frame.deinit();
        self.transcript.deinit();
        self.editor.deinit();
        self.fixture.deinit();
    }

    fn redraw(self: *Draw) !void {
        try draw(&self.frame, self.fixture.win, &self.transcript, &self.editor, self.status, &self.scroll);
    }

    fn user(self: *Draw, text: []const u8) void {
        const copy = testing.allocator.dupe(u8, text) catch unreachable;
        self.transcript.items.append(testing.allocator, .{ .user = copy }) catch unreachable;
    }

    fn assistant(self: *Draw, text: []const u8) void {
        const copy = testing.allocator.dupe(u8, text) catch unreachable;
        self.transcript.items.append(testing.allocator, .{ .assistant_text = copy }) catch unreachable;
    }

    fn thinking(self: *Draw, text: []const u8) void {
        const copy = testing.allocator.dupe(u8, text) catch unreachable;
        self.transcript.items.append(testing.allocator, .{ .thinking = copy }) catch unreachable;
    }

    fn tool(self: *Draw, name: []const u8, args_json: []const u8, state: transcripts.State, display: []const u8, elapsed_ns: ?u64) void {
        const tool_item: transcripts.Tool = .{
            .id = testing.allocator.dupe(u8, "call") catch unreachable,
            .name = testing.allocator.dupe(u8, name) catch unreachable,
            .args_json = testing.allocator.dupe(u8, args_json) catch unreachable,
            .state = state,
            .display = testing.allocator.dupe(u8, display) catch unreachable,
            .elapsed_ns = elapsed_ns,
        };
        self.transcript.items.append(testing.allocator, .{ .tool = tool_item }) catch unreachable;
    }

    fn notice(self: *Draw, level: agent.NoticeLevel, text: []const u8) void {
        const copy = testing.allocator.dupe(u8, text) catch unreachable;
        self.transcript.items.append(testing.allocator, .{ .notice = .{ .level = level, .text = copy } }) catch unreachable;
    }
};

test "a user message fills the row with palette color 8" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var draw_state: Draw = undefined;
    try draw_state.init(12, 20);
    defer draw_state.deinit();
    draw_state.user("hi");

    try draw_state.redraw();

    // rows: 0 blank padding, 1 text, 2 blank padding, then footer rows
    try testing.expectEqual(@as(u8, 8), draw_state.fixture.style(0, 0).bg.index);
    try testing.expectEqual(@as(u8, 8), draw_state.fixture.style(19, 2).bg.index);
    try testing.expect(std.mem.startsWith(u8, try draw_state.fixture.row(1, arena), " hi"));
}

test "assistant text is plain and thinking is italic" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var draw_state: Draw = undefined;
    try draw_state.init(12, 20);
    defer draw_state.deinit();
    draw_state.assistant("pong");
    draw_state.thinking("hm");

    try draw_state.redraw();

    try testing.expect(std.mem.startsWith(u8, try draw_state.fixture.row(0, arena), "pong"));
    try testing.expect(!draw_state.fixture.style(0, 0).bold);
    try testing.expectEqual(vaxis.Color.default, draw_state.fixture.style(0, 0).bg);
    // the thinking item starts after a separator row
    try testing.expect(std.mem.startsWith(u8, try draw_state.fixture.row(2, arena), "hm"));
    try testing.expect(draw_state.fixture.style(0, 2).italic);
}

test "tool blocks use the state color and a bold name" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var draw_state: Draw = undefined;
    try draw_state.init(24, 30);
    defer draw_state.deinit();
    draw_state.tool("read", "{\"files\":[{\"path\":\"a.txt\"}]}", .running, "", null);
    draw_state.tool("read", "{\"files\":[{\"path\":\"b.txt\"}]}", .ok, "read 1 file(s), 2 lines", null);
    draw_state.tool("bash", "{\"command\":\"false\",\"timeout\":10,\"cwd\":\".\"}", .failed, "boom", null);

    try draw_state.redraw();

    try testing.expectEqual(@as(u8, 8), draw_state.fixture.style(0, 1).bg.index);
    try testing.expectEqual(@as(u8, 2), draw_state.fixture.style(0, 6).bg.index);
    try testing.expectEqual(@as(u8, 1), draw_state.fixture.style(0, 12).bg.index);
    try testing.expect(draw_state.fixture.style(1, 1).bold);
    try testing.expect(std.mem.startsWith(u8, try draw_state.fixture.row(1, arena), " read a.txt"));
}

test "the elapsed time is right aligned on the bash first line" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var draw_state: Draw = undefined;
    try draw_state.init(12, 30);
    defer draw_state.deinit();
    draw_state.tool("bash", "{\"command\":\"echo hi\",\"timeout\":10,\"cwd\":\".\"}", .ok, "hi", 1_234_000_000);

    try draw_state.redraw();

    const first = try draw_state.fixture.row(1, arena);
    try testing.expect(std.mem.startsWith(u8, first, " bash echo hi (.)"));
    try testing.expect(std.mem.endsWith(u8, first, "1.23s "));
}

test "notices are red for errors and yellow when interrupted" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var draw_state: Draw = undefined;
    try draw_state.init(12, 20);
    defer draw_state.deinit();
    draw_state.notice(.err, "bad");
    draw_state.notice(.interrupted, "stop");

    try draw_state.redraw();

    try testing.expect(std.mem.startsWith(u8, try draw_state.fixture.row(0, arena), "bad"));
    try testing.expectEqual(@as(u8, 1), draw_state.fixture.style(0, 0).fg.index);
    try testing.expectEqual(@as(u8, 3), draw_state.fixture.style(0, 2).fg.index);
}

test "text wraps by display width and wide characters take two cells" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var draw_state: Draw = undefined;
    try draw_state.init(12, 10);
    defer draw_state.deinit();
    draw_state.assistant("\u{4f60}\u{597d}\u{4e16}\u{754c}\u{4f60}\u{597d}");

    try draw_state.redraw();

    const first = try draw_state.fixture.row(0, arena);
    try testing.expect(std.mem.startsWith(u8, first, "\u{4f60}"));
    try testing.expectEqual(@as(u8, 2), draw_state.fixture.win.readCell(0, 0).?.char.width);
    // five wide glyphs per ten column row
    const second = try draw_state.fixture.row(1, arena);
    try testing.expect(std.mem.startsWith(u8, second, "\u{597d}"));
}

test "the status rows show borders, the spinner and the footer" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var draw_state: Draw = undefined;
    try draw_state.init(10, 40);
    defer draw_state.deinit();
    draw_state.editor.insert("hi") catch unreachable;
    draw_state.status.working = true;
    draw_state.status.spinner_frame = 0;

    try draw_state.redraw();

    // footer, prompt bottom border, prompt row, prompt top border
    try testing.expect(std.mem.startsWith(u8, try draw_state.fixture.row(9, arena), "fake · /tmp"));
    try testing.expect(std.mem.endsWith(u8, try draw_state.fixture.row(9, arena), "esc to interrupt"));
    try testing.expect(std.mem.startsWith(u8, try draw_state.fixture.row(8, arena), "────"));
    try testing.expect(std.mem.startsWith(u8, try draw_state.fixture.row(7, arena), "hi"));
    const top = try draw_state.fixture.row(6, arena);
    try testing.expect(std.mem.startsWith(u8, top, "─ ⠋ Working"));
    try testing.expect(std.mem.endsWith(u8, top, "────"));
}

test "scrolling shows older rows and offset zero follows the newest" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var draw_state: Draw = undefined;
    try draw_state.init(8, 20);
    defer draw_state.deinit();
    draw_state.assistant("one");
    draw_state.assistant("two");
    draw_state.assistant("three");

    try draw_state.redraw();
    // viewport is 3 rows here; the newest item is visible at the bottom
    try testing.expect(std.mem.startsWith(u8, try draw_state.fixture.row(3, arena), "three"));

    draw_state.scroll.up(2, 10);
    try draw_state.redraw();
    try testing.expect(std.mem.startsWith(u8, try draw_state.fixture.row(2, arena), "two"));

    draw_state.scroll.down(2);
    try draw_state.redraw();
    try testing.expect(std.mem.startsWith(u8, try draw_state.fixture.row(3, arena), "three"));
}

fn joinText(arena: std.mem.Allocator, parts: []const []const u8) ![]const u8 {
    return std.mem.concat(arena, u8, parts);
}

/// Seconds with two decimals, formatted by hand so no formatting writer runs
/// while cells are being drawn.
fn elapsedText(arena: std.mem.Allocator, nanos: u64) ![]const u8 {
    const centis = (nanos + 5_000_000) / 10_000_000;
    var whole: [20]u8 = undefined;
    var fraction: [2]u8 = undefined;
    fraction[0] = '0' + @as(u8, @intCast((centis / 10) % 10));
    fraction[1] = '0' + @as(u8, @intCast(centis % 10));
    return joinText(arena, &.{ decimal(&whole, centis / 100), ".", &fraction, "s" });
}

fn decimal(buffer: []u8, value: u64) []const u8 {
    var index = buffer.len;
    var remaining = value;
    if (remaining == 0) {
        buffer[index - 1] = '0';
        return buffer[index - 1 ..];
    }
    while (remaining > 0) {
        index -= 1;
        buffer[index] = '0' + @as(u8, @intCast(remaining % 10));
        remaining /= 10;
    }
    return buffer[index..];
}

/// Rows the transcript can scroll up, given the current window and prompt height.
pub fn maxScroll(frame: *Frame, win: vaxis.Window, transcript: *const transcripts.Transcript, editor: *editors.Editor) usize {
    _ = frame.arena.reset(.retain_capacity);
    const arena = frame.arena.allocator();
    const prompt_rows = editor.height(arena, win.width) catch 1;
    const viewport = win.height -| (3 + @as(u16, @intCast(prompt_rows)));
    const lines = buildLines(arena, transcript, win.width) catch return 0;
    return lines.len -| viewport;
}

/// Visible transcript rows for the current window and prompt height.
pub fn viewportRows(editor: *editors.Editor, win: vaxis.Window) u16 {
    var arena_state = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena_state.deinit();
    const prompt_rows = @min(editor.height(arena_state.allocator(), win.width) catch 1, win.height -| 3);
    return win.height -| (3 + prompt_rows);
}

/// First `max` lines of a text, so a long tool output cannot fill the transcript.
fn firstLines(text: []const u8, max: usize) []const u8 {
    var seen: usize = 0;
    for (text, 0..) |byte, index| {
        if (byte == '\n') {
            seen += 1;
            if (seen == max) return text[0..index];
        }
    }
    return text;
}

/// One line of at most `width` columns, ending in an ellipsis when cut.
fn ellipsize(arena: std.mem.Allocator, text: []const u8, width: u16) ![]const u8 {
    const single = std.mem.indexOfScalar(u8, text, '\n') orelse text.len;
    const line = text[0..single];
    if (columns(line) <= width) return line;
    var cut: usize = 0;
    var used: u16 = 0;
    var iter = vaxis.unicode.graphemeIterator(line);
    while (iter.next()) |grapheme| {
        const bytes = grapheme.bytes(line);
        const glyph_width = vaxis.gwidth.gwidth(bytes, .wcwidth);
        if (used + glyph_width + 1 > width) break;
        used += glyph_width;
        cut += bytes.len;
    }
    return joinText(arena, &.{ line[0..cut], "…" });
}

test "a long tool display is capped at fifteen lines" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var draw_state: Draw = undefined;
    try draw_state.init(30, 20);
    defer draw_state.deinit();
    var display: std.ArrayList(u8) = .empty;
    for (0..20) |line| {
        try display.print(arena, "line {d}\n", .{line});
    }
    draw_state.tool("bash", "{\"command\":\"seq 20\",\"timeout\":10,\"cwd\":\".\"}", .ok, display.items, null);

    try draw_state.redraw();

    var seen: usize = 0;
    var row: u16 = 0;
    while (row < 30) : (row += 1) {
        const text = try draw_state.fixture.row(row, arena);
        if (std.mem.indexOf(u8, text, "line ") != null) seen += 1;
    }
    try testing.expectEqual(@as(usize, 15), seen);
}

test "a notice stays on one line and ends in an ellipsis" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var draw_state: Draw = undefined;
    try draw_state.init(12, 20);
    defer draw_state.deinit();
    draw_state.notice(.err, "a very long error message that will not fit\nand a second line");

    try draw_state.redraw();

    const row = try draw_state.fixture.row(0, arena);
    try testing.expect(std.mem.endsWith(u8, row, "…"));
    try testing.expect(std.mem.indexOf(u8, try draw_state.fixture.row(1, arena), "second") == null);
}

test "a scrolled up view keeps its rows when new output arrives" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var draw_state: Draw = undefined;
    try draw_state.init(8, 20);
    defer draw_state.deinit();
    draw_state.assistant("one");
    draw_state.assistant("two");
    draw_state.assistant("three");
    try draw_state.redraw();

    draw_state.scroll.up(1, 10);
    try draw_state.redraw();
    const before = draw_state.scroll.offset;
    try testing.expectEqual(@as(usize, 1), before);

    draw_state.assistant("four");
    try draw_state.redraw();
    try testing.expect(draw_state.scroll.offset > before);
    try testing.expect(std.mem.startsWith(u8, try draw_state.fixture.row(0, arena), "one"));
}
