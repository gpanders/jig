//! Prompt editor model: a text buffer with a grapheme-aligned cursor and word wrapping.

const std = @import("std");
const vaxis = @import("vaxis");

/// Maximum number of visible prompt rows.
pub const max_rows = 8;

/// Maximum number of pasted lines before using a paste marker.
pub const max_paste_lines = 10;

/// Maximum number of bytes in a paste before using a paste marker.
pub const max_paste_chars = 1000;

pub const Row = struct {
    /// Byte range of the row in the text buffer; the newline is not included.
    start: usize,
    end: usize,
};

pub const Paste = struct {
    id: usize,
    label: []const u8,
    content: []const u8,
};

pub const Editor = struct {
    gpa: std.mem.Allocator,
    /// Scratch space for the wrapping done while a key moves the cursor; reset per key.
    arena: std.heap.ArenaAllocator,
    text: std.ArrayList(u8) = .empty,
    pastes: std.ArrayList(Paste) = .empty,
    next_paste_id: usize = 1,
    /// Byte offset of the cursor; always on a grapheme boundary.
    cursor: usize = 0,
    /// First visible row when the wrapped text is taller than `max_rows`.
    scroll: usize = 0,
    /// How the terminal measures the display width of a grapheme.
    width_method: vaxis.gwidth.Method = .wcwidth,

    pub fn init(gpa: std.mem.Allocator) Editor {
        return .{ .gpa = gpa, .arena = std.heap.ArenaAllocator.init(gpa) };
    }

    pub fn deinit(self: *Editor) void {
        self.arena.deinit();
        self.text.deinit(self.gpa);
        for (self.pastes.items) |paste| {
            self.gpa.free(paste.label);
            self.gpa.free(paste.content);
        }
        self.pastes.deinit(self.gpa);
    }

    pub fn pasteCount(self: *const Editor) usize {
        return self.pastes.items.len;
    }

    pub fn handleKey(self: *Editor, key: vaxis.Key, width: u16) !void {
        _ = self.arena.reset(.retain_capacity);
        const arena = self.arena.allocator();

        if (key.matches(vaxis.Key.backspace, .{})) {
            return self.backspace();
        }

        if (key.matches(vaxis.Key.delete, .{})) {
            return self.delete();
        }

        if (key.matches(vaxis.Key.left, .{})) {
            return self.left();
        }

        if (key.matches(vaxis.Key.right, .{})) {
            return self.right();
        }

        if (key.matches(vaxis.Key.home, .{})) {
            return self.home(arena, width);
        }

        if (key.matches(vaxis.Key.end, .{})) {
            return self.endOfLine(arena, width);
        }

        if (key.matches(vaxis.Key.up, .{})) {
            return self.up(arena, width);
        }

        if (key.matches(vaxis.Key.down, .{})) {
            return self.down(arena, width);
        }

        if (key.text) |text| {
            try self.insert(text);
        }
    }

    /// Inserts pasted text: normalizes newlines and tabs, and stores large pastes
    /// behind a marker that behaves as one unit.
    pub fn insertPaste(self: *Editor, raw: []const u8) !void {
        var normalized: std.ArrayList(u8) = .empty;
        defer normalized.deinit(self.gpa);
        var index: usize = 0;
        while (index < raw.len) : (index += 1) {
            switch (raw[index]) {
                '\r' => {
                    try normalized.append(self.gpa, '\n');
                    if (index + 1 < raw.len and raw[index + 1] == '\n') {
                        index += 1;
                    }
                },
                '\t' => try normalized.appendSlice(self.gpa, "    "),
                else => try normalized.append(self.gpa, raw[index]),
            }
        }
        const text = normalized.items;
        const lines = std.mem.countScalar(u8, text, '\n') + @intFromBool(!std.mem.endsWith(u8, text, "\n"));
        if (lines <= max_paste_lines and text.len <= max_paste_chars) {
            return self.insert(text);
        }
        const id = self.next_paste_id;
        const label = if (lines > max_paste_lines)
            try std.fmt.allocPrint(self.gpa, "[paste #{d} +{d} lines]", .{ id, lines })
        else
            try std.fmt.allocPrint(self.gpa, "[paste #{d} {d} chars]", .{ id, text.len });
        errdefer self.gpa.free(label);
        try self.pastes.ensureUnusedCapacity(self.gpa, 1);
        try self.text.ensureUnusedCapacity(self.gpa, label.len);
        const content = try normalized.toOwnedSlice(self.gpa);
        self.pastes.appendAssumeCapacity(.{ .id = id, .label = label, .content = content });
        self.text.insertSliceAssumeCapacity(self.cursor, label);
        self.cursor += label.len;
        self.next_paste_id += 1;
    }

    /// Like `expand`, then clears the buffer.
    pub fn take(self: *Editor) ![]const u8 {
        const owned = try self.expand();
        self.clear();
        return owned;
    }

    /// The text with each paste label replaced by its content. The caller owns it.
    pub fn expand(self: *const Editor) ![]const u8 {
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(self.gpa);
        const text = self.text.items;
        var offset: usize = 0;
        while (offset < text.len) {
            if (self.pasteStartingAt(offset)) |paste| {
                try out.appendSlice(self.gpa, paste.content);
                offset += paste.label.len;
            } else {
                const next = self.nextPasteOffset(offset);
                try out.appendSlice(self.gpa, text[offset..next]);
                offset = next;
            }
        }
        return out.toOwnedSlice(self.gpa);
    }

    /// Byte offset of the first live paste label at or after `offset`.
    fn nextPasteOffset(self: *const Editor, offset: usize) usize {
        var next = self.text.items.len;
        for (self.pastes.items) |paste| {
            if (std.mem.indexOfPos(u8, self.text.items, offset, paste.label)) |index| {
                next = @min(next, index);
            }
        }
        return next;
    }

    fn pasteStartingAt(self: *const Editor, offset: usize) ?Paste {
        for (self.pastes.items) |paste| {
            if (std.mem.startsWith(u8, self.text.items[offset..], paste.label)) {
                return paste;
            }
        }
        return null;
    }

    fn pasteEndingAt(self: *const Editor, offset: usize) ?Paste {
        for (self.pastes.items) |paste| {
            if (offset >= paste.label.len and std.mem.endsWith(u8, self.text.items[0..offset], paste.label)) {
                return paste;
            }
        }
        return null;
    }

    fn dropPaste(self: *Editor, paste: Paste) void {
        for (self.pastes.items, 0..) |item, index| {
            if (item.id == paste.id) {
                self.gpa.free(item.label);
                self.gpa.free(item.content);
                _ = self.pastes.orderedRemove(index);
                return;
            }
        }
    }

    pub fn slice(self: *const Editor) []const u8 {
        return self.text.items;
    }

    pub fn isEmpty(self: *const Editor) bool {
        return self.text.items.len == 0;
    }

    pub fn clear(self: *Editor) void {
        self.text.clearRetainingCapacity();
        for (self.pastes.items) |paste| {
            self.gpa.free(paste.label);
            self.gpa.free(paste.content);
        }
        self.pastes.clearRetainingCapacity();
        self.next_paste_id = 1;
        self.cursor = 0;
        self.scroll = 0;
    }

    /// Inserts text at the cursor and moves the cursor after it.
    pub fn insert(self: *Editor, bytes: []const u8) !void {
        try self.text.insertSlice(self.gpa, self.cursor, bytes);
        self.cursor += bytes.len;
    }

    pub fn newline(self: *Editor) !void {
        try self.insert("\n");
    }

    pub fn backspace(self: *Editor) void {
        if (self.cursor == 0) {
            return;
        }
        if (self.pasteEndingAt(self.cursor)) |paste| {
            const start = self.cursor - paste.label.len;
            self.text.replaceRange(self.gpa, start, paste.label.len, &.{}) catch return;
            self.dropPaste(paste);
            self.cursor = start;
            return;
        }
        const start = previousBoundary(self.text.items, self.cursor);
        self.text.replaceRange(self.gpa, start, self.cursor - start, &.{}) catch return;
        self.cursor = start;
    }

    pub fn delete(self: *Editor) void {
        if (self.cursor >= self.text.items.len) {
            return;
        }
        if (self.pasteStartingAt(self.cursor)) |paste| {
            self.text.replaceRange(self.gpa, self.cursor, paste.label.len, &.{}) catch return;
            self.dropPaste(paste);
            return;
        }
        const limit = nextBoundary(self.text.items, self.cursor);
        self.text.replaceRange(self.gpa, self.cursor, limit - self.cursor, &.{}) catch return;
    }

    pub fn left(self: *Editor) void {
        if (self.pasteEndingAt(self.cursor)) |paste| {
            self.cursor -= paste.label.len;
            return;
        }
        self.cursor = previousBoundary(self.text.items, self.cursor);
    }

    pub fn right(self: *Editor) void {
        if (self.pasteStartingAt(self.cursor)) |paste| {
            self.cursor += paste.label.len;
            return;
        }
        self.cursor = nextBoundary(self.text.items, self.cursor);
    }

    pub fn home(self: *Editor, arena: std.mem.Allocator, width: usize) !void {
        const wrapped = try self.rows(arena, width);
        const row = rowOf(wrapped, self.cursor);
        self.cursor = wrapped[row].start;
        self.leavePaste(false);
    }

    pub fn endOfLine(self: *Editor, arena: std.mem.Allocator, width: usize) !void {
        const wrapped = try self.rows(arena, width);
        const row = rowOf(wrapped, self.cursor);
        const line = wrapped[row];
        // A soft-wrapped row ends where the next row starts, so stop on its last grapheme.
        const soft = row + 1 < wrapped.len and wrapped[row + 1].start == line.end;
        self.cursor = if (soft) previousBoundary(self.text.items, line.end) else line.end;
        self.leavePaste(true);
    }

    pub fn up(self: *Editor, arena: std.mem.Allocator, width: usize) !void {
        try self.moveRow(arena, width, -1);
        self.leavePaste(false);
    }

    pub fn down(self: *Editor, arena: std.mem.Allocator, width: usize) !void {
        try self.moveRow(arena, width, 1);
        self.leavePaste(true);
    }

    /// Moves a cursor inside a live paste label to the label's end, or to its start when not `forward`.
    fn leavePaste(self: *Editor, forward: bool) void {
        const text = self.text.items;
        for (self.pastes.items) |paste| {
            var start = std.mem.indexOf(u8, text, paste.label);
            while (start) |index| : (start = std.mem.indexOfPos(u8, text, index + 1, paste.label)) {
                const end = index + paste.label.len;
                if (self.cursor > index and self.cursor < end) {
                    self.cursor = if (forward) end else index;
                    return;
                }
            }
        }
    }

    /// Wrapped rows of the buffer at `width` columns.
    pub fn rows(self: *const Editor, arena: std.mem.Allocator, width: usize) ![]Row {
        return wrap(arena, self.text.items, width, self.width_method);
    }

    /// Visible height, 1 to `max_rows`, keeping the cursor row in view.
    pub fn height(self: *Editor, arena: std.mem.Allocator, width: usize) !usize {
        const wrapped = try self.rows(arena, width);
        const rows_count = wrapped.len;
        const cursor_row = rowOf(wrapped, self.cursor);
        if (cursor_row < self.scroll) {
            self.scroll = cursor_row;
        }
        if (cursor_row >= self.scroll + max_rows) {
            self.scroll = cursor_row + 1 - max_rows;
        }
        const visible = @min(rows_count, max_rows);
        if (self.scroll > rows_count -| visible) {
            self.scroll = rows_count -| visible;
        }
        return visible;
    }

    fn moveRow(self: *Editor, arena: std.mem.Allocator, width: usize, delta: i8) !void {
        const wrapped = try self.rows(arena, width);
        const current = rowOf(wrapped, self.cursor);
        const column = vaxis.gwidth.gwidth(self.text.items[wrapped[current].start..self.cursor], self.width_method);
        const target: isize = @as(isize, @intCast(current)) + delta;
        if (target < 0 or target >= @as(isize, @intCast(wrapped.len))) {
            return;
        }
        const row = wrapped[@intCast(target)];
        self.cursor = offsetAtColumn(self.text.items[row.start..row.end], column, self.width_method) + row.start;
    }
};

/// Wrapped rows of `text` at `width` columns: newlines, spaces, and hard breaks.
pub fn wrap(arena: std.mem.Allocator, text: []const u8, width: usize, method: vaxis.gwidth.Method) ![]Row {
    var list: std.ArrayList(Row) = .empty;
    const columns = @max(width, 1);
    var start: usize = 0;
    while (true) {
        const limit = rowEnd(text, start, columns, method);
        try list.append(arena, .{ .start = start, .end = limit });
        if (limit >= text.len) {
            // The cursor after a full row would sit past the right edge.
            if (limit > start and vaxis.gwidth.gwidth(text[start..limit], method) >= columns) {
                try list.append(arena, .{ .start = text.len, .end = text.len });
            }
            break;
        }
        start = if (text[limit] == 0x0a) limit + 1 else limit;
        if (start >= text.len) {
            try list.append(arena, .{ .start = text.len, .end = text.len });
            break;
        }
    }
    return list.items;
}

pub fn rowOf(wrapped: []const Row, cursor: usize) usize {
    var index: usize = 0;
    for (wrapped, 0..) |row, i| {
        if (cursor >= row.start) {
            index = i;
        }
    }
    return index;
}

/// Byte offset in `text` whose column is closest to `column` without passing it.
fn offsetAtColumn(text: []const u8, column: usize, method: vaxis.gwidth.Method) usize {
    var columns: usize = 0;
    var offset: usize = 0;
    var iter = vaxis.unicode.graphemeIterator(text);
    while (iter.next()) |grapheme| {
        const bytes = grapheme.bytes(text);
        const width = vaxis.gwidth.gwidth(bytes, method);
        if (columns + width > column) {
            return offset;
        }
        columns += width;
        offset += bytes.len;
    }
    return offset;
}

/// End of the row that starts at `start`: the next newline, the last space that
/// fits, or a hard break when a single grapheme is wider than the row.
fn rowEnd(text: []const u8, start: usize, width: usize, method: vaxis.gwidth.Method) usize {
    var columns: usize = 0;
    var offset = start;
    var break_at: ?usize = null;
    var iter = vaxis.unicode.graphemeIterator(text[start..]);
    while (iter.next()) |grapheme| {
        const bytes = grapheme.bytes(text[start..]);
        if (std.mem.eql(u8, bytes, "\n")) {
            return offset;
        }
        const glyph_width = vaxis.gwidth.gwidth(bytes, method);
        if (columns + glyph_width > width) {
            return break_at orelse if (offset == start) offset + bytes.len else offset;
        }
        columns += glyph_width;
        offset += bytes.len;
        if (std.mem.eql(u8, bytes, " ")) {
            break_at = offset;
        }
    }
    return offset;
}

fn previousBoundary(text: []const u8, from: usize) usize {
    if (from == 0) {
        return 0;
    }
    var last_start: usize = 0;
    var offset: usize = 0;
    var iter = vaxis.unicode.graphemeIterator(text[0..from]);
    while (iter.next()) |grapheme| {
        last_start = offset;
        offset += grapheme.bytes(text[0..from]).len;
    }
    return last_start;
}

fn nextBoundary(text: []const u8, from: usize) usize {
    if (from >= text.len) {
        return text.len;
    }
    var iter = vaxis.unicode.graphemeIterator(text[from..]);
    const grapheme = iter.next() orelse return text.len;
    return from + grapheme.bytes(text[from..]).len;
}

const testing = std.testing;

test "typing inserts at the cursor" {
    var editor = Editor.init(testing.allocator);
    defer editor.deinit();

    try editor.insert("ab");
    try editor.insert("c");
    try testing.expectEqualStrings("abc", editor.slice());
    try testing.expectEqual(@as(usize, 3), editor.cursor);
    try editor.newline();
    try editor.insert("d");
    try testing.expectEqualStrings("abc\nd", editor.slice());
}

test "backspace and delete remove one grapheme" {
    var editor = Editor.init(testing.allocator);
    defer editor.deinit();

    try editor.insert("a\u{e9}b");
    editor.backspace();
    try testing.expectEqualStrings("a\u{e9}", editor.slice());
    editor.backspace();
    try testing.expectEqualStrings("a", editor.slice());
    try testing.expectEqual(@as(usize, 1), editor.cursor);

    editor.cursor = 0;
    editor.delete();
    try testing.expectEqualStrings("", editor.slice());
}

test "arrow keys move by grapheme" {
    var editor = Editor.init(testing.allocator);
    defer editor.deinit();
    try editor.insert("a\u{e9}b");

    editor.left();
    try testing.expectEqual(@as(usize, 3), editor.cursor);
    editor.left();
    try testing.expectEqual(@as(usize, 1), editor.cursor);
    editor.right();
    try testing.expectEqual(@as(usize, 3), editor.cursor);
    editor.left();
    editor.left();
    editor.left();
    try testing.expectEqual(@as(usize, 0), editor.cursor);
}

test "home and end move within the wrapped row" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var editor = Editor.init(testing.allocator);
    defer editor.deinit();
    try editor.insert("one two three");

    try editor.home(arena, 7);
    try testing.expectEqual(@as(usize, 8), editor.cursor);
    try editor.endOfLine(arena, 7);
    try testing.expectEqual(@as(usize, 13), editor.cursor);
}

test "up and down move between wrapped rows" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var editor = Editor.init(testing.allocator);
    defer editor.deinit();
    try editor.insert("one two three");

    editor.cursor = 2;
    try editor.down(arena, 7);
    try testing.expectEqual(@as(usize, 6), editor.cursor);
    try editor.up(arena, 7);
    try testing.expectEqual(@as(usize, 2), editor.cursor);
}

test "the editor wraps by display width and grows to eight rows" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var editor = Editor.init(testing.allocator);
    defer editor.deinit();
    try editor.insert("aaaa bbbb cccc");

    try testing.expectEqual(@as(usize, 2), (try editor.rows(arena, 10)).len);
    try testing.expectEqual(@as(usize, 2), try editor.height(arena, 10));

    try editor.insert("\n1\n2\n3\n4\n5\n6\n7");
    try testing.expectEqual(@as(usize, 8), try editor.height(arena, 10));
    try testing.expect(editor.scroll > 0);
}

test "take returns the text and clears the buffer" {
    var editor = Editor.init(testing.allocator);
    defer editor.deinit();
    try editor.insert("hello");
    const taken = try editor.take();
    defer testing.allocator.free(taken);

    try testing.expectEqualStrings("hello", taken);
    try testing.expect(editor.isEmpty());
    try testing.expectEqual(@as(usize, 0), editor.cursor);
}

test "take expands the paste markers so the agent and the user see the same text" {
    var editor = Editor.init(testing.allocator);
    defer editor.deinit();

    try editor.insertPaste("a\nb\nc\nd\ne\nf\ng\nh\ni\nj\nk\nl");
    try editor.insert("!");

    const taken = try editor.take();
    defer testing.allocator.free(taken);

    try testing.expectEqualStrings("a\nb\nc\nd\ne\nf\ng\nh\ni\nj\nk\nl!", taken);
    try testing.expect(editor.isEmpty());
    try testing.expectEqual(@as(usize, 0), editor.pasteCount());
}

test "end stops at the last grapheme of a soft-wrapped row" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var editor = Editor.init(testing.allocator);
    defer editor.deinit();
    try editor.insert("one two three");

    editor.cursor = 2;
    try editor.endOfLine(arena, 7);
    try testing.expectEqual(@as(usize, 3), editor.cursor);

    editor.clear();
    try editor.insert("abcd");
    editor.cursor = 0;
    try editor.endOfLine(arena, 4);
    try testing.expectEqual(@as(usize, 3), editor.cursor);
}

test "a twenty line prompt keeps eight visible rows and follows the cursor" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var editor = Editor.init(testing.allocator);
    defer editor.deinit();
    for (0..20) |line| {
        try editor.insert("l");
        try editor.insert(try std.fmt.allocPrint(arena, "{d}", .{line}));
        if (line < 19) {
            try editor.newline();
        }
    }

    try testing.expectEqual(@as(usize, 8), try editor.height(arena, 20));
    // The cursor sits on the last row, so the window shows the last eight rows.
    try testing.expectEqual(@as(usize, 12), editor.scroll);

    editor.cursor = 0;
    try testing.expectEqual(@as(usize, 8), try editor.height(arena, 20));
    try testing.expectEqual(@as(usize, 0), editor.scroll);
}

test "take expands adjacent markers" {
    var editor = Editor.init(testing.allocator);
    defer editor.deinit();

    try editor.insertPaste("a\nb\nc\nd\ne\nf\ng\nh\ni\nj\nk");
    try editor.insertPaste("0\n1\n2\n3\n4\n5\n6\n7\n8\n9\nX");

    const taken = try editor.take();
    defer testing.allocator.free(taken);
    try testing.expectEqualStrings("a\nb\nc\nd\ne\nf\ng\nh\ni\nj\nk0\n1\n2\n3\n4\n5\n6\n7\n8\n9\nX", taken);
}

test "take keeps marker look-alikes that are not live pastes" {
    var editor = Editor.init(testing.allocator);
    defer editor.deinit();

    try editor.insertPaste("a\nb\nc\nd\ne\nf\ng\nh\ni\nj\nk");
    try editor.insert("[paste #9 +11 lines]");

    const taken = try editor.take();
    defer testing.allocator.free(taken);
    try testing.expectEqualStrings("a\nb\nc\nd\ne\nf\ng\nh\ni\nj\nk[paste #9 +11 lines]", taken);
}

test "a large paste becomes one marker and expands on submit" {
    var editor = Editor.init(testing.allocator);
    defer editor.deinit();

    try editor.insertPaste("a\nb\nc\nd\ne\nf\ng\nh\ni\nj\nk\nl");
    try testing.expectEqualStrings("[paste #1 +12 lines]", editor.slice());
    try testing.expectEqual(@as(usize, 1), editor.pasteCount());

    const taken = try editor.take();
    defer testing.allocator.free(taken);
    try testing.expectEqualStrings("a\nb\nc\nd\ne\nf\ng\nh\ni\nj\nk\nl", taken);
    try testing.expectEqual(@as(usize, 0), editor.pasteCount());
}

test "a trailing newline does not count as a pasted line" {
    var editor = Editor.init(testing.allocator);
    defer editor.deinit();

    try editor.insertPaste("a\nb\nc\nd\ne\nf\ng\nh\ni\nj\nk\nl\n");
    try testing.expectEqualStrings("[paste #1 +12 lines]", editor.slice());
}

test "a small paste is inserted literally with normalized newlines and tabs" {
    var editor = Editor.init(testing.allocator);
    defer editor.deinit();

    try editor.insertPaste("a\r\nb\rc\td");
    try testing.expectEqualStrings("a\nb\nc    d", editor.slice());
    try testing.expectEqual(@as(usize, 0), editor.pasteCount());
}

test "a long single line paste uses a character marker" {
    var editor = Editor.init(testing.allocator);
    defer editor.deinit();

    const long = try testing.allocator.alloc(u8, 1001);
    defer testing.allocator.free(long);
    @memset(long, 'x');
    try editor.insertPaste(long);
    try testing.expectEqualStrings("[paste #1 1001 chars]", editor.slice());
}

test "backspace removes a marker and its paste as one unit" {
    var editor = Editor.init(testing.allocator);
    defer editor.deinit();

    try editor.insertPaste("a\nb\nc\nd\ne\nf\ng\nh\ni\nj\nk");
    editor.backspace();
    try testing.expectEqualStrings("", editor.slice());
    try testing.expectEqual(@as(usize, 0), editor.pasteCount());

    const taken = try editor.take();
    defer testing.allocator.free(taken);
    try testing.expectEqualStrings("", taken);
}

test "the cursor jumps over a marker" {
    var editor = Editor.init(testing.allocator);
    defer editor.deinit();

    try editor.insertPaste("a\nb\nc\nd\ne\nf\ng\nh\ni\nj\nk");
    editor.left();
    try testing.expectEqual(@as(usize, 0), editor.cursor);
    editor.right();
    try testing.expectEqualStrings("[paste #1 +11 lines]", editor.slice());
    try testing.expectEqual(@as(usize, 20), editor.cursor);
}

test "home, end, up and down never stop inside a marker" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var editor = Editor.init(testing.allocator);
    defer editor.deinit();
    try editor.insert("ab");
    try editor.insertPaste("a\nb\nc\nd\ne\nf\ng\nh\ni\nj\nk");
    // At ten columns the marker wraps over three rows: "ab[paste ", "#1 +11 ", "lines]".
    const start = 2;
    const end = editor.slice().len;

    try editor.home(arena, 10);
    try testing.expectEqual(@as(usize, start), editor.cursor);

    editor.cursor = end;
    try editor.up(arena, 10);
    try testing.expectEqual(@as(usize, start), editor.cursor);

    editor.cursor = 0;
    try editor.endOfLine(arena, 10);
    try testing.expectEqual(end, editor.cursor);

    editor.cursor = 0;
    try editor.down(arena, 10);
    try testing.expectEqual(end, editor.cursor);

    try editor.insert("!");
    const taken = try editor.take();
    defer testing.allocator.free(taken);
    try testing.expectEqualStrings("aba\nb\nc\nd\ne\nf\ng\nh\ni\nj\nk!", taken);
}

test "paste ids count up and restart after submit" {
    var editor = Editor.init(testing.allocator);
    defer editor.deinit();

    try editor.insertPaste("a\nb\nc\nd\ne\nf\ng\nh\ni\nj\nk");
    const second = try testing.allocator.dupe(u8, "[paste #2 +11 lines]");
    defer testing.allocator.free(second);
    try editor.insertPaste("0\n1\n2\n3\n4\n5\n6\n7\n8\n9\nX");
    try testing.expect(std.mem.indexOf(u8, editor.slice(), "[paste #1 +11 lines]") != null);
    try testing.expect(std.mem.indexOf(u8, editor.slice(), second) != null);

    const display = try editor.take();
    testing.allocator.free(display);
    try editor.insertPaste("a\nb\nc\nd\ne\nf\ng\nh\ni\nj\nk");
    try testing.expectEqualStrings("[paste #1 +11 lines]", editor.slice());
}

fn pasteTwice(gpa: std.mem.Allocator) !void {
    var editor = Editor.init(gpa);
    defer editor.deinit();
    try editor.insertPaste("a\nb");
    try editor.insertPaste("a\nb\nc\nd\ne\nf\ng\nh\ni\nj\nk");
}

test "a paste that runs out of memory frees what it allocated" {
    try testing.checkAllAllocationFailures(testing.allocator, pasteTwice, .{});
}
