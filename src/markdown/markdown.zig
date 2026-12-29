//! CommonMark + GFM (tables and strikethrough) parser for model output. Raw
//! HTML and unrecognized syntax stay as plain text so no content is dropped.

const std = @import("std");
const Allocator = std.mem.Allocator;

const helpers = @import("../testing.zig");
const source = @import("source.zig");
const Builder = source.Builder;
const Node = source.Node;
const Piece = source.Piece;
const Span = source.Span;
const Text = source.Text;

pub const Inline = union(enum) {
    text: Text,
    code: Text,
    emphasis: []const Inline,
    strong: []const Inline,
    strike: []const Inline,
    link: Link,
    /// The content is the description of the image.
    image: Link,
    /// The span holds the line end and the markup around it.
    soft_break: Span,
    hard_break: Span,

    pub const Link = struct { url: []const u8, title: []const u8 = "", content: []const Inline };
};

pub const Align = enum { none, left, center, right };

pub const Block = union(enum) {
    paragraph: []const Inline,
    heading: Heading,
    code: Code,
    quote: []const Block,
    list: List,
    rule,
    table: Table,

    pub const Heading = struct { level: u8, content: []const Inline };
    /// `info` is the first word after the opening fence: the language.
    /// `closed` is false for a fenced block whose closing fence is missing.
    pub const Code = struct { info: Text = .empty, text: Text, closed: bool = true };
    pub const List = struct {
        ordered: bool,
        start: u32 = 1,
        /// No blank line between the items or inside one.
        tight: bool,
        items: []const []const Block,
    };
    pub const Table = struct {
        aligns: []const Align,
        head: []const []const Inline,
        rows: []const []const []const Inline,
    };
};

/// Parsed blocks and their source constructs.
pub const Document = struct {
    blocks: []const Block,
    /// Byte offset in the input where each block's first line starts.
    starts: []const usize,
    /// Inner constructs appear before their enclosing constructs.
    nodes: []const Node,
    /// The text defines a link target, which can change a block anywhere in it.
    has_definitions: bool,
};

pub const Options = struct {
    /// Record source spans for shown text and constructs. When false, text has
    /// no pieces, break spans are empty, and `Document.nodes` is empty.
    sources: bool = true,
    /// Turn text that starts with `http://`, `https://`, or `www.` into a link.
    bare_links: bool = false,
    /// Keep the tabs in the indentation of code. When false, each tab is
    /// spaces up to the next multiple of four columns.
    keep_tabs: bool = false,
};

/// Parses `text` into blocks. Returned slices point into `text` or `arena`,
/// and spans are byte offsets into `text`.
pub fn parse(arena: Allocator, text: []const u8, options: Options) Allocator.Error!Document {
    std.debug.assert(text.len <= std.math.maxInt(u32) / 4);
    var parser: Parser = .{ .arena = arena, .text_input = text, .buffer = text, .options = options };
    const expanded = indentHasTab(text);
    if (expanded) {
        const keep_map = options.sources or options.keep_tabs;
        const tabs = try expandTabs(arena, text, keep_map);
        parser.buffer = tabs.text;
        if (keep_map) parser.map = tabs.pieces;
    }
    const line_cap = if (parser.buffer.len > 0) std.mem.count(u8, parser.buffer, "\n") + 1 else 0;
    var lines: std.ArrayList([]const u8) = try .initCapacity(arena, line_cap);
    var rest = parser.buffer;
    while (rest.len > 0) {
        const end = std.mem.findScalar(u8, rest, '\n') orelse rest.len;
        lines.appendAssumeCapacity(std.mem.trimEnd(u8, rest[0..end], "\r"));
        rest = rest[@min(end + 1, rest.len)..];
    }
    var starts: std.ArrayList(usize) = .empty;
    var parsed = try parseBlocks(&parser, lines.items, &starts);
    const has_definitions = parser.definitions.count() > 0;
    if (has_definitions) {
        starts.clearRetainingCapacity();
        parser.nodes.clearRetainingCapacity();
        parsed = try parseBlocks(&parser, lines.items, &starts);
    }
    std.debug.assert(parsed.blocks.len == starts.items.len);
    if (expanded) {
        mapLinesToOffsets(text, starts.items);
    } else {
        for (starts.items) |*at| at.* = parser.offset(lines.items[at.*].ptr);
    }
    return .{
        .blocks = parsed.blocks,
        .starts = starts.items,
        .nodes = parser.nodes.items,
        .has_definitions = has_definitions,
    };
}

/// The length of the part of `text` whose blocks cannot change when more text
/// is added at its end, except by a link definition. `document` is the parse of
/// `text`.
pub fn finishedLength(arena: Allocator, text: []const u8, document: Document) Allocator.Error!usize {
    if (document.starts.len <= 1 or document.has_definitions) return 0;
    const complete = if (std.mem.findScalarLast(u8, text, '\n')) |nl| nl + 1 else 0;
    if (complete == 0) return 0;
    if (complete == text.len) return document.starts[document.starts.len - 1];
    const last = document.starts[document.starts.len - 1];
    const may_continue = document.blocks[document.blocks.len - 2] == .list;
    if (last == complete and endsWithBlankLine(text[0..complete]) and !may_continue) return last;
    if (document.starts[1] >= complete) return 0;
    const finished = try parse(arena, text[0..complete], .{ .sources = false });
    return if (finished.starts.len > 1) finished.starts[finished.starts.len - 1] else 0;
}

fn endsWithBlankLine(text: []const u8) bool {
    std.debug.assert(text.len > 0);
    std.debug.assert(text[text.len - 1] == '\n');
    const body = text[0 .. text.len - 1];
    const line_start = if (std.mem.findScalarLast(u8, body, '\n')) |nl| nl + 1 else 0;
    return std.mem.findNone(u8, body[line_start..], " \t\r") == null;
}

fn mapLinesToOffsets(text: []const u8, starts: []usize) void {
    var line: usize = 0;
    var offset: usize = 0;
    for (starts) |*at| {
        while (line < at.*) : (line += 1) {
            offset = std.mem.findScalarPos(u8, text, offset, '\n').? + 1;
        }
        at.* = offset;
    }
}

const Parsed = struct {
    blocks: []const Block,
    /// A blank line separated two blocks.
    gap: bool,
    /// From the start of the first block to the end of the last.
    extent: ?Span,
};

fn indentHasTab(text: []const u8) bool {
    if (std.mem.findScalar(u8, text, '\t') == null) return false;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        const lead = std.mem.findNone(u8, line, " \t") orelse line.len;
        if (std.mem.findScalar(u8, line[0..lead], '\t') != null) return true;
    }
    return false;
}

/// Expands leading tabs in each line's indentation to spaces.
fn expandTabs(arena: Allocator, text: []const u8, sources: bool) Allocator.Error!Text {
    var builder: Builder = .{ .keep = sources };
    try builder.text.ensureTotalCapacity(arena, text.len);
    var start: usize = 0;
    while (start < text.len) {
        const end = if (std.mem.findScalarPos(u8, text, start, '\n')) |found| found + 1 else text.len;
        const line = text[start..end];
        const lead = std.mem.findNone(u8, line, " \t") orelse line.len;
        const lead_src: Span = .{ .start = @intCast(start), .end = @intCast(start + lead) };
        if (std.mem.findScalar(u8, line[0..lead], '\t') == null) {
            try builder.append(arena, line[0..lead], lead_src);
        } else {
            var columns: usize = 0;
            for (line[0..lead]) |char| columns += if (char == '\t') 4 - columns % 4 else 1;
            const at = builder.len();
            try builder.text.appendNTimes(arena, ' ', columns);
            try builder.add(arena, .{ .at = at, .len = @intCast(columns), .src = lead_src });
        }
        try builder.append(arena, line[lead..], .{ .start = lead_src.end, .end = @intCast(end) });
        start = end;
    }
    return builder.finish();
}

const block_depth_max: u8 = 64;

/// Parses blocks from lines slicing into `buffer`.
const Parser = struct {
    arena: Allocator,
    text_input: []const u8,
    /// The input with the tabs in its indentation as spaces.
    buffer: []const u8,
    /// Maps `buffer` bytes back to the input when `buffer` was tab-expanded.
    map: ?[]const Piece = null,
    options: Options,
    depth: u8 = 0,
    definitions: std.StringHashMapUnmanaged(Target) = .empty,
    nodes: std.ArrayList(Node) = .empty,
    inline_tokens: std.ArrayList(Token) = .empty,

    fn builder(self: *const Parser) Builder {
        return .{ .keep = self.options.sources };
    }

    fn offset(self: *const Parser, ptr: [*]const u8) usize {
        const at = @intFromPtr(ptr) -% @intFromPtr(self.buffer.ptr);
        std.debug.assert(at <= self.buffer.len);
        return at;
    }

    /// Source offset for the byte at `ptr`.
    fn startOf(self: *const Parser, ptr: [*]const u8) u32 {
        const at = self.offset(ptr);
        if (self.map) |map| return source.startIn(map, at);
        return @intCast(at);
    }

    /// Source offset where the bytes before `ptr` end.
    fn endOf(self: *const Parser, ptr: [*]const u8) u32 {
        const at = self.offset(ptr);
        if (self.map) |map| return source.endIn(map, at);
        return @intCast(at);
    }

    fn lineEnd(self: *const Parser, line: []const u8) u32 {
        return self.endOf(line.ptr + line.len);
    }

    fn span(self: *const Parser, bytes: []const u8) Span {
        const start = self.startOf(bytes.ptr);
        if (bytes.len == 0) return .{ .start = start, .end = start };
        return .{ .start = start, .end = self.lineEnd(bytes) };
    }

    /// Wraps a `buffer` slice with its source pieces.
    fn text(self: *Parser, bytes: []const u8) Allocator.Error!Text {
        if (!self.options.sources or bytes.len == 0) return .{ .text = bytes, .pieces = &.{} };
        if (self.map == null) {
            const start = self.startOf(bytes.ptr);
            const len: u32 = @intCast(bytes.len);
            const pieces = try self.arena.dupe(
                Piece,
                &.{.{ .at = 0, .len = len, .src = .{ .start = start, .end = start + len } }},
            );
            return .{ .text = bytes, .pieces = pieces };
        }
        var out = self.builder();
        try self.addPieces(&out, bytes, 0);
        return .{ .text = bytes, .pieces = out.pieces.items };
    }

    fn append(self: *Parser, out: *Builder, bytes: []const u8) Allocator.Error!void {
        const at = out.len();
        try out.text.appendSlice(self.arena, bytes);
        try self.addPieces(out, bytes, at);
    }

    /// Appends a line of code. `bytes` is the part of the line after the
    /// indentation of the blocks that hold the code.
    fn appendCode(self: *Parser, out: *Builder, bytes: []const u8) Allocator.Error!void {
        const map = if (self.options.keep_tabs) self.map else null;
        const pieces = map orelse return self.append(out, bytes);
        if (bytes.len == 0) return;
        const piece = source.pieceAt(pieces, self.offset(bytes.ptr)) orelse return self.append(out, bytes);
        const indent = self.text_input[piece.src.start..piece.src.end];
        if (piece.len == indent.len or std.mem.findNone(u8, indent, " \t") != null) return self.append(out, bytes);
        const from = self.offset(bytes.ptr) - piece.at;
        var columns: usize = 0;
        for (indent) |char| {
            const next = columns + if (char == '\t') 4 - columns % 4 else 1;
            defer columns = next;
            if (next <= from) continue;
            const kept = if (columns >= from) &[_]u8{char} else "    "[0 .. next - from];
            try out.append(self.arena, kept, piece.src);
        }
        try self.append(out, bytes[@min(piece.len - from, bytes.len)..]);
    }

    fn addPieces(self: *Parser, out: *Builder, bytes: []const u8, at: u32) Allocator.Error!void {
        if (!self.options.sources) return;
        if (self.map) |map| {
            const start = self.offset(bytes.ptr);
            try out.addPieces(self.arena, map, start, start + bytes.len, at);
        } else {
            try out.add(self.arena, .{ .at = at, .len = @intCast(bytes.len), .src = self.span(bytes) });
        }
    }

    fn node(self: *Parser, outer: Span, inner: Span) Allocator.Error!void {
        if (!self.options.sources or inner.len() == 0) return;
        std.debug.assert(outer.start <= inner.start);
        std.debug.assert(inner.end <= outer.end);
        try self.nodes.append(self.arena, .{ .outer = outer, .inner = inner });
    }

    fn inlines(self: *Parser, input: Text) Allocator.Error![]const Inline {
        self.inline_tokens.clearRetainingCapacity();
        var parser: Inlines = .{ .parser = self, .input = input, .tokens = &self.inline_tokens };
        return parser.run();
    }
};

fn join(extent: ?Span, span: Span) Span {
    const found = extent orelse return span;
    return .{ .start = found.start, .end = span.end };
}

fn isBlank(line: []const u8) bool {
    return std.mem.findNone(u8, line, " \t\r") == null;
}

fn indentOf(line: []const u8) usize {
    return std.mem.findNone(u8, line, " ") orelse line.len;
}

/// `line` without up to `count` spaces at its start.
fn dedent(line: []const u8, count: usize) []const u8 {
    return line[@min(count, indentOf(line))..];
}

const Fence = struct { char: u8, len: usize, indent: usize, info: []const u8 };

fn openFence(line: []const u8) ?Fence {
    const indent = indentOf(line);
    if (indent > 3 or indent == line.len) return null;
    const char = line[indent];
    if (char != '`' and char != '~') return null;
    const run = (std.mem.findNone(u8, line[indent..], &.{char}) orelse line.len - indent);
    if (run < 3) return null;
    const info = std.mem.trim(u8, line[indent + run ..], " ");
    if (char == '`' and std.mem.findScalar(u8, info, '`') != null) return null;
    return .{ .char = char, .len = run, .indent = indent, .info = info };
}

fn closesFence(line: []const u8, fence: Fence) bool {
    const indent = indentOf(line);
    if (indent > 3) return false;
    const rest = line[indent..];
    const run = std.mem.findNone(u8, rest, &.{fence.char}) orelse rest.len;
    return run >= fence.len and isBlank(rest[run..]);
}

fn isRule(line: []const u8) bool {
    if (indentOf(line) > 3) return false;
    var char: u8 = 0;
    var count: usize = 0;
    for (line) |byte| switch (byte) {
        ' ', '\t' => {},
        '*', '-', '_' => {
            if (char != 0 and byte != char) return false;
            char = byte;
            count += 1;
        },
        else => return false,
    };
    return count >= 3;
}

const Atx = struct { level: u8, text: []const u8 };

fn atxHeading(line: []const u8) ?Atx {
    const indent = indentOf(line);
    if (indent > 3) return null;
    const rest = line[indent..];
    const level = std.mem.findNone(u8, rest, "#") orelse rest.len;
    if (level == 0 or level > 6) return null;
    if (level < rest.len and rest[level] != ' ' and rest[level] != '\t') return null;
    var text = std.mem.trim(u8, rest[level..], " \t");
    // A closing run of # needs a space before it, or is all there is.
    const kept = std.mem.trimEnd(u8, text, "#");
    if (kept.len == 0) {
        text = kept;
    } else if (kept[kept.len - 1] == ' ') {
        text = std.mem.trimEnd(u8, kept, " ");
    }
    return .{ .level = @intCast(level), .text = text };
}

fn setextLevel(line: []const u8) ?u8 {
    if (indentOf(line) > 3) return null;
    const rest = std.mem.trimEnd(u8, line[indentOf(line)..], " \t");
    if (rest.len == 0) return null;
    const char = rest[0];
    if (char != '=' and char != '-') return null;
    if (std.mem.findNone(u8, rest, &.{char}) != null) return null;
    return if (char == '=') 1 else 2;
}

const Marker = struct {
    ordered: bool,
    /// The bullet character, or the delimiter after the number.
    char: u8,
    start: u32 = 1,
    /// Where the content of the item starts, in columns.
    content: usize,
    /// Where the content starts in the marker's line, in bytes.
    start_byte: usize = 0,
    /// Nothing follows the marker on its line.
    empty: bool,
};

fn listMarker(line: []const u8) ?Marker {
    const indent = indentOf(line);
    if (indent > 3 or indent == line.len) return null;
    var marker: Marker = .{ .ordered = false, .char = line[indent], .content = 0, .empty = false };
    var end = indent + 1;
    switch (line[indent]) {
        '-', '+', '*' => {},
        '0'...'9' => {
            const digits = std.mem.findNone(u8, line[indent..], "0123456789") orelse return null;
            if (digits > 9 or indent + digits >= line.len) return null;
            const delimiter = line[indent + digits];
            if (delimiter != '.' and delimiter != ')') return null;
            marker.ordered = true;
            marker.char = delimiter;
            marker.start = std.fmt.parseInt(u32, line[indent .. indent + digits], 10) catch return null;
            end = indent + digits + 1;
        },
        else => return null,
    }
    if (end < line.len and line[end] != ' ' and line[end] != '\t') return null;
    const after = line[end..];
    if (isBlank(after)) {
        marker.empty = true;
        marker.content = end + 1;
        marker.start_byte = line.len;
        return marker;
    }
    const spaces = std.mem.findNone(u8, after, " \t") orelse after.len;
    var column = end;
    for (after[0..spaces]) |char| column += if (char == '\t') 4 - column % 4 else 1;
    const indented_code = column - end > 4;
    marker.content = if (indented_code) end + 1 else column;
    marker.start_byte = if (indentOf(after) > 4) end + 1 else end + spaces;
    return marker;
}

fn startsQuote(line: []const u8) bool {
    const indent = indentOf(line);
    return indent <= 3 and indent < line.len and line[indent] == '>';
}

/// Whether `line` starts a block that ends a paragraph before it.
fn interruptsParagraph(line: []const u8) bool {
    if (isBlank(line)) return true;
    if (openFence(line) != null or atxHeading(line) != null or isRule(line) or startsQuote(line)) return true;
    if (listMarker(line)) |marker| {
        if (marker.empty) return false;
        return !marker.ordered or marker.start == 1;
    }
    return false;
}

fn parseBlocks(p: *Parser, lines: []const []const u8, starts: ?*std.ArrayList(usize)) Allocator.Error!Parsed {
    const arena = p.arena;
    var blocks: std.ArrayList(Block) = .empty;
    var definitions: ?Span = null;
    var extent: ?Span = null;
    var gap = false;
    var blank_before = false;
    var index: usize = 0;
    while (index < lines.len) {
        const line = lines[index];
        if (isBlank(line)) {
            blank_before = blocks.items.len > 0;
            index += 1;
            continue;
        }
        if (starts) |list| try list.append(arena, index);
        if (blank_before) gap = true;
        blank_before = false;
        const indent = indentOf(line);
        const line_start = p.startOf(line.ptr + @min(indent, 3));

        if (indent >= 4) {
            var end = index;
            var last = index;
            while (end < lines.len and (isBlank(lines[end]) or indentOf(lines[end]) >= 4)) : (end += 1) {
                if (!isBlank(lines[end])) last = end;
            }
            const code_lines = lines[index .. last + 1];
            var text = p.builder();
            for (code_lines, 0..) |code_line, at| {
                if (code_line.len >= 4) try p.appendCode(&text, code_line[4..]);
                try text.append(arena, "\n", .{ .start = p.lineEnd(code_line), .end = nextStart(p, code_lines, at) });
            }
            const code = text.finish();
            const outer: Span = .{ .start = p.startOf(line.ptr), .end = p.lineEnd(lines[last]) };
            if (visible(code)) |inner| try p.node(outer, inner);
            try blocks.append(arena, .{ .code = .{ .text = code } });
            extent = join(extent, outer);
            index = last + 1;
            continue;
        }
        if (openFence(line)) |fence| {
            var text = p.builder();
            var end = index + 1;
            while (end < lines.len and !closesFence(lines[end], fence)) : (end += 1) {
                try p.appendCode(&text, dedent(lines[end], fence.indent));
                try text.append(arena, "\n", .{ .start = p.lineEnd(lines[end]), .end = nextStart(p, lines, end) });
            }
            const info = std.mem.sliceTo(fence.info, ' ');
            const unescaped = try unescape(arena, info);
            const info_text: Text = if (unescaped.ptr == info.ptr) try p.text(info) else .{
                .text = unescaped,
                .pieces = if (p.options.sources) try arena.dupe(
                    Piece,
                    &.{.{ .at = 0, .len = @intCast(unescaped.len), .src = p.span(info) }},
                ) else &.{},
            };
            const last = if (end < lines.len) std.mem.trimEnd(u8, lines[end], " ") else lines[end - 1];
            const outer: Span = .{ .start = line_start, .end = p.lineEnd(last) };
            const code = text.finish();
            // The language label shows as part of the block.
            const shown = visible(code);
            if (info.len > 0 or shown != null) try p.node(outer, .{
                .start = if (info.len > 0) p.startOf(info.ptr) else shown.?.start,
                .end = if (shown) |found| found.end else p.lineEnd(info),
            });
            try blocks.append(arena, .{ .code = .{ .info = info_text, .text = code, .closed = end < lines.len } });
            extent = join(extent, outer);
            index = @min(end + 1, lines.len);
            continue;
        }
        if (atxHeading(line)) |heading| {
            const content = try p.inlines(try p.text(heading.text));
            const outer: Span = .{ .start = line_start, .end = p.lineEnd(std.mem.trimEnd(u8, line, " \t")) };
            try p.node(outer, p.span(heading.text));
            try blocks.append(arena, .{ .heading = .{ .level = heading.level, .content = content } });
            extent = join(extent, outer);
            index += 1;
            continue;
        }
        if (isRule(line)) {
            try blocks.append(arena, .rule);
            extent = join(extent, .{ .start = line_start, .end = p.lineEnd(std.mem.trimEnd(u8, line, " \t")) });
            index += 1;
            continue;
        }
        if (p.depth < block_depth_max and startsQuote(line)) {
            var inner: std.ArrayList([]const u8) = .empty;
            var end = index;
            var lazy_ok = false;
            while (end < lines.len) : (end += 1) {
                const quoted = lines[end];
                if (startsQuote(quoted)) {
                    var stripped = quoted[indentOf(quoted) + 1 ..];
                    if (stripped.len > 0 and stripped[0] == ' ') stripped = stripped[1..];
                    try inner.append(arena, stripped);
                    lazy_ok = !isBlank(stripped) and openFence(stripped) == null and indentOf(stripped) < 4;
                } else if (lazy_ok and !isBlank(
                    quoted,
                ) and !interruptsParagraph(quoted) and setextLevel(quoted) == null) {
                    try inner.append(arena, quoted);
                } else break;
            }
            p.depth += 1;
            const parsed = blk: {
                defer p.depth -= 1;
                break :blk try parseBlocks(p, inner.items, null);
            };
            const outer: Span = .{ .start = line_start, .end = p.lineEnd(lines[end - 1]) };
            if (parsed.extent) |found| try p.node(outer, found);
            try blocks.append(arena, .{ .quote = parsed.blocks });
            extent = join(extent, outer);
            index = end;
            continue;
        }
        if (p.depth < block_depth_max) if (listMarker(line)) |first| {
            p.depth += 1;
            const list = blk: {
                defer p.depth -= 1;
                break :blk try parseList(p, lines, index, first);
            };
            try blocks.append(arena, .{ .list = list.list });
            extent = join(extent, list.extent);
            index = list.end;
            continue;
        };
        if (index + 1 < lines.len and std.mem.findScalar(u8, line, '|') != null) {
            if (try parseTable(p, lines, index)) |table| {
                try blocks.append(arena, .{ .table = table.table });
                extent = join(extent, table.extent);
                index = table.end;
                continue;
            }
        }

        // A paragraph, or a setext heading when a line of = or - ends it.
        var end = index + 1;
        var level: ?u8 = null;
        while (end < lines.len) : (end += 1) {
            if (setextLevel(lines[end])) |found| {
                level = found;
                break;
            }
            if (interruptsParagraph(lines[end])) break;
            if (std.mem.findScalar(
                u8,
                lines[end],
                '|',
            ) != null and end + 1 < lines.len and isDelimiterRow(lines[end + 1])) break;
        }
        var input = if (end == index + 1)
            try p.text(std.mem.trimEnd(u8, std.mem.trimStart(u8, line, " "), " \t"))
        else
            try paragraphText(p, lines[index..end]);
        const defined = try parseDefinitions(p, input.text);
        if (defined > 0) {
            definitions = join(definitions, .{ .start = input.startOf(0), .end = input.endOf(defined) });
            if (defined == input.text.len) {
                if (starts) |list| _ = list.pop();
                index = end;
                continue;
            }
            input = try input.slice(arena, defined, input.text.len);
        }
        const content = try p.inlines(input);
        const inner: Span = .{ .start = input.startOf(0), .end = input.endOf(input.text.len) };
        if (level) |found| {
            const outer: Span = .{ .start = inner.start, .end = p.lineEnd(std.mem.trimEnd(u8, lines[end], " \t")) };
            try p.node(outer, inner);
            try blocks.append(arena, .{ .heading = .{ .level = found, .content = content } });
            extent = join(extent, outer);
            index = end + 1;
        } else {
            try blocks.append(arena, .{ .paragraph = content });
            extent = join(extent, inner);
            index = end;
        }
    }
    if (definitions) |defined| if (extent) |shown| {
        const outer: Span = .{ .start = @min(shown.start, defined.start), .end = @max(shown.end, defined.end) };
        try p.node(outer, shown);
        extent = outer;
    };
    return .{ .blocks = blocks.items, .gap = gap, .extent = extent };
}

/// The source of `text` without the whitespace at its ends, or null when
/// it is all whitespace.
fn visible(text: Text) ?Span {
    const start = std.mem.findNone(u8, text.text, " \t\r\n") orelse return null;
    const end = std.mem.findLastNone(u8, text.text, " \t\r\n").? + 1;
    return .{ .start = text.startOf(start), .end = text.endOf(end) };
}

/// Where the line after `lines[at]` starts, or where `lines[at]` ends when it is the last.
fn nextStart(p: *const Parser, lines: []const []const u8, at: usize) u32 {
    if (at + 1 < lines.len) return p.startOf(lines[at + 1].ptr);
    return p.lineEnd(lines[at]);
}

/// Joins paragraph lines after trimming leading spaces on each line.
fn paragraphText(p: *Parser, lines: []const []const u8) Allocator.Error!Text {
    var text = p.builder();
    for (lines, 0..) |line, at| {
        const trimmed = std.mem.trimStart(u8, line, " ");
        if (at > 0) try text.append(
            p.arena,
            "\n",
            .{ .start = p.lineEnd(lines[at - 1]), .end = p.startOf(trimmed.ptr) },
        );
        try p.append(&text, trimmed);
    }
    text.truncate(std.mem.trimEnd(u8, text.text.items, " \t").len);
    return text.finish();
}

/// Records the link definitions at the start of a paragraph and returns the
/// length of their text. The first definition of a label is used.
fn parseDefinitions(p: *Parser, text: []const u8) Allocator.Error!usize {
    var at: usize = 0;
    while (at < text.len and text[at] == '[') {
        const close = labelEnd(text, at) orelse break;
        if (close + 1 >= text.len or text[close + 1] != ':') break;
        const target = try linkTarget(p.arena, text, skipSpace(text, close + 2)) orelse break;
        const label = try normalizeLabel(p.arena, text[at + 1 .. close]);
        const entry = try p.definitions.getOrPut(p.arena, label);
        if (!entry.found_existing) entry.value_ptr.* = target.target;
        at = target.end;
    }
    return at;
}

const LineTarget = struct { target: Target, end: usize };

/// Parses the target of a definition. Only spaces may follow it on its line.
fn linkTarget(arena: Allocator, text: []const u8, start: usize) Allocator.Error!?LineTarget {
    const url = linkUrl(text, start) orelse return null;
    if (url.end == start) return null;
    var target: Target = .{ .url = try encodeUrl(arena, try unescape(arena, url.text)) };
    if (linkTitle(text, url.end)) |title| {
        if (lineRest(text, title.end)) |end| {
            target.title = try unescape(arena, title.text);
            return .{ .target = target, .end = end };
        }
    }
    const end = lineRest(text, url.end) orelse return null;
    return .{ .target = target, .end = end };
}

/// The start of the next line when only spaces are left on this one.
fn lineRest(text: []const u8, from: usize) ?usize {
    const at = std.mem.findNonePos(u8, text, from, " \t") orelse return text.len;
    return if (text[at] == '\n') at + 1 else null;
}

/// The index of the `]` that ends the link label at `start`.
fn labelEnd(text: []const u8, start: usize) ?usize {
    std.debug.assert(text[start] == '[');
    const length_max = 999;
    var index = start + 1;
    var blank = true;
    while (index < text.len and index - start <= length_max + 1) : (index += 1) {
        switch (text[index]) {
            '[' => return null,
            ']' => return if (blank) null else index,
            '\\' => {
                blank = false;
                if (index + 1 < text.len and std.ascii.isPunctuation(text[index + 1])) index += 1;
            },
            else => |char| if (!std.ascii.isWhitespace(char)) {
                blank = false;
            },
        }
    }
    return null;
}

/// `label` in lower case with each run of spaces as one space.
fn normalizeLabel(arena: Allocator, label: []const u8) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = try .initCapacity(arena, label.len);
    var words = std.mem.tokenizeAny(u8, label, " \t\r\n");
    while (words.next()) |word| {
        if (out.items.len > 0) out.appendAssumeCapacity(' ');
        for (word) |char| out.appendAssumeCapacity(std.ascii.toLower(char));
    }
    return out.items;
}

const ParsedList = struct { list: Block.List, end: usize, extent: Span };

fn parseList(p: *Parser, lines: []const []const u8, begin: usize, first: Marker) Allocator.Error!ParsedList {
    const arena = p.arena;
    var items: std.ArrayList([]const Block) = .empty;
    var tight = true;
    var index = begin;
    var marker = first;
    var extent: ?Span = null;
    while (true) {
        var item: std.ArrayList([]const u8) = .empty;
        const line = lines[index];
        try item.append(arena, line[marker.start_byte..]);
        var fence: ?Fence = fenceAfter(null, item.items[0]);
        var end = index + 1;
        var previous_blank = marker.empty;
        while (end < lines.len) : (end += 1) {
            const next = lines[end];
            if (isBlank(next)) {
                // An item that starts with a blank line has no content after a second one.
                if (item.items.len == 1 and marker.empty) break;
                try item.append(arena, next[next.len..]);
                previous_blank = true;
                continue;
            }
            if (indentOf(next) >= marker.content) {
                try item.append(arena, next[marker.content..]);
                fence = fenceAfter(fence, next[marker.content..]);
            } else if (!previous_blank and !interruptsParagraph(
                next,
            ) and listMarker(next) == null and fence == null and
                isParagraphLine(item.items[item.items.len - 1]))
            {
                try item.append(arena, next);
                fence = fenceAfter(fence, next);
            } else break;
            previous_blank = false;
        }
        var trailing: usize = 0;
        while (item.items.len > 1 and isBlank(item.items[item.items.len - 1])) {
            _ = item.pop();
            trailing += 1;
        }
        const parsed = try parseBlocks(p, item.items, null);
        if (parsed.gap) tight = false;
        try items.append(arena, parsed.blocks);
        const marker_start = p.startOf(line.ptr + indentOf(line));
        const outer: Span = .{
            .start = marker_start,
            .end = if (parsed.extent) |found| found.end else p.lineEnd(std.mem.trimEnd(u8, line, " \t")),
        };
        if (parsed.extent) |found| try p.node(outer, found);
        extent = join(extent, outer);

        // The blank lines after the list belong to the block that holds it,
        // where they make a list item loose.
        const blank_start = end - trailing;
        var after = end;
        while (after < lines.len and isBlank(lines[after])) after += 1;
        if (after >= lines.len) {
            index = blank_start;
            break;
        }
        const next_marker = listMarker(lines[after]) orelse {
            index = blank_start;
            break;
        };
        if (next_marker.ordered != first.ordered or next_marker.char != first.char or isRule(lines[after])) {
            index = blank_start;
            break;
        }
        if (after > blank_start) tight = false;
        marker = next_marker;
        index = after;
    }
    return .{
        .list = .{ .ordered = first.ordered, .start = first.start, .tight = tight, .items = items.items },
        .end = index,
        .extent = extent.?,
    };
}

/// The fence that is open after `line`, when `open` was open before it.
fn fenceAfter(open: ?Fence, line: []const u8) ?Fence {
    const fence = open orelse return openFence(line);
    return if (closesFence(line, fence)) null else fence;
}

/// Whether `line`, outside a fence, is part of a paragraph, so a lazy line can follow it.
fn isParagraphLine(line: []const u8) bool {
    return !isBlank(line) and indentOf(line) < 4 and !isRule(line) and atxHeading(line) == null;
}

fn isDelimiterRow(line: []const u8) bool {
    const cells = splitRow(line);
    if (cells.count == 0) return false;
    var dashes = false;
    var iterator = cells;
    while (iterator.next()) |cell| {
        const trimmed = std.mem.trim(u8, cell, " \t");
        const inner = std.mem.trim(u8, trimmed, ":");
        if (inner.len == 0 or std.mem.findNone(u8, inner, "-") != null) return false;
        if (trimmed.len - inner.len > 2) return false;
        dashes = true;
    }
    return dashes and std.mem.findScalar(u8, line, '|') != null;
}

/// The cells of a table row: split at each `|` that is not escaped, without
/// the pipes at both ends.
const Row = struct {
    rest: []const u8,
    count: usize,

    fn next(self: *Row) ?[]const u8 {
        if (self.count == 0) return null;
        self.count -= 1;
        var index: usize = 0;
        while (index < self.rest.len) : (index += 1) {
            if (self.rest[index] == '\\') {
                index += 1;
            } else if (self.rest[index] == '|') {
                const cell = self.rest[0..index];
                self.rest = self.rest[index + 1 ..];
                return cell;
            }
        }
        const cell = self.rest;
        self.rest = "";
        return cell;
    }
};

fn splitRow(line: []const u8) Row {
    var text = std.mem.trim(u8, line, " \t");
    if (text.len > 0 and text[0] == '|') text = text[1..];
    if (text.len > 0 and
        text[text.len - 1] == '|' and (text.len < 2 or text[text.len - 2] != '\\')) text = text[0 .. text.len - 1];
    var count: usize = 1;
    var index: usize = 0;
    while (index < text.len) : (index += 1) {
        if (text[index] == '\\') {
            index += 1;
        } else if (text[index] == '|') count += 1;
    }
    return .{ .rest = text, .count = count };
}

const ParsedTable = struct { table: Block.Table, end: usize, extent: Span };

fn parseTable(p: *Parser, lines: []const []const u8, begin: usize) Allocator.Error!?ParsedTable {
    const arena = p.arena;
    if (indentOf(lines[begin]) > 3 or !isDelimiterRow(lines[begin + 1])) return null;
    const head_row = splitRow(lines[begin]);
    const delimiter_row = splitRow(lines[begin + 1]);
    if (head_row.count != delimiter_row.count) return null;
    const columns = head_row.count;

    const aligns = try arena.alloc(Align, columns);
    var delimiters = delimiter_row;
    for (aligns) |*alignment| {
        const cell = std.mem.trim(u8, delimiters.next().?, " \t");
        const left = cell[0] == ':';
        const right = cell[cell.len - 1] == ':';
        alignment.* = if (left and right) .center else if (left) .left else if (right) .right else .none;
    }
    const head = try parseCells(p, lines[begin], columns);
    var extent: Span = .{ .start = head.outer.start, .end = p.lineEnd(std.mem.trimEnd(u8, lines[begin + 1], " \t")) };
    var rows: std.ArrayList([]const []const Inline) = .empty;
    var index = begin + 2;
    var added: usize = 0;
    while (index < lines.len) : (index += 1) {
        const line = lines[index];
        if (interruptsParagraph(line) or listMarker(line) != null) break;
        added += columns -| splitRow(line).count;
        if (added > added_cells_max) break;
        const row = try parseCells(p, line, columns);
        try rows.append(arena, row.cells);
        extent.end = row.outer.end;
    }
    return .{ .table = .{ .aligns = aligns, .head = head.cells, .rows = rows.items }, .end = index, .extent = extent };
}

/// The most empty cells that a table adds to short rows. A table with more ends
/// at the row that passes the limit, as in cmark-gfm.
const added_cells_max = 100_000;

const Cells = struct { cells: []const []const Inline, outer: Span };

fn parseCells(p: *Parser, line: []const u8, columns: usize) Allocator.Error!Cells {
    const cells = try p.arena.alloc([]const Inline, columns);
    var row = splitRow(line);
    var inner: ?Span = null;
    for (cells) |*cell| {
        const text = if (row.next()) |found| std.mem.trim(u8, found, " \t") else "";
        if (text.len == 0) {
            cell.* = &.{};
            continue;
        }
        inner = join(inner, p.span(text));
        cell.* = try p.inlines(try cellText(p, text));
    }
    const outer: Span = .{
        .start = p.startOf(line.ptr + indentOf(line)),
        .end = p.lineEnd(std.mem.trimEnd(u8, line, " \t")),
    };
    if (inner) |found| try p.node(outer, found);
    return .{ .cells = cells, .outer = outer };
}

/// Unescapes `\|` in a table cell.
fn cellText(p: *Parser, text: []const u8) Allocator.Error!Text {
    if (std.mem.find(u8, text, "\\|") == null) return p.text(text);
    var out = p.builder();
    var rest = text;
    while (std.mem.find(u8, rest, "\\|")) |at| {
        try p.append(&out, rest[0..at]);
        try out.append(p.arena, "|", p.span(rest[at .. at + 2]));
        rest = rest[at + 2 ..];
    }
    try p.append(&out, rest);
    return out.finish();
}

// Inlines

const Delimiter = struct {
    char: u8,
    /// Input offset of the remaining delimiter characters.
    at: u32,
    /// Remaining delimiter count.
    len: u32,
    /// Original delimiter run length.
    original: u32,
    can_open: bool,
    can_close: bool,
};

/// Input offsets.
const Range = struct { start: u32, end: u32 };

const Token = union(enum) {
    /// Input bytes, shown as they are.
    text: Range,
    /// Text shown for the input bytes `range`: an escape or an entity.
    replaced: struct { text: []const u8, range: Range },
    node: struct { item: Inline, depth: u8 = 1 },
    delimiter: Delimiter,
    /// A URL without markup. It is text inside another link.
    bare_link: struct { range: Range, url: []const u8 },
    /// A `[` that may start a link.
    bracket: Bracket,
};

const Bracket = struct {
    at: u32,
    /// The bracket follows a `!`, where `at` points.
    image: bool,

    fn len(self: Bracket) u32 {
        return if (self.image) 2 else 1;
    }
};

const Class = enum { space, punctuation, other };

/// The class of the character that starts at `index`; the end of the text is space.
fn classAt(text: []const u8, index: usize) Class {
    if (index >= text.len) return .space;
    const length = std.unicode.utf8ByteSequenceLength(text[index]) catch return .other;
    if (index + length > text.len) return .other;
    const view = std.unicode.Utf8View.init(text[index..][0..length]) catch return .other;
    var chars = view.iterator();
    return classOf(chars.nextCodepoint().?);
}

/// The class of the character that ends before `index`; the start of the text is space.
fn classBefore(text: []const u8, index: usize) Class {
    if (index == 0) return .space;
    var start = index - 1;
    while (start > 0 and index - start < 4 and text[start] & 0xc0 == 0x80) start -= 1;
    return classAt(text, start);
}

/// CommonMark whitespace, punctuation and symbol classifier for emphasis rules.
/// Covers ASCII and common Unicode blocks.
fn classOf(code: u21) Class {
    if (code < 0x80) {
        const char: u8 = @intCast(code);
        if (std.ascii.isWhitespace(char)) return .space;
        return if (std.ascii.isPunctuation(char)) .punctuation else .other;
    }
    return switch (code) {
        0xa0, 0x1680, 0x2000...0x200a, 0x202f, 0x205f, 0x3000 => .space,
        0xa1...0xa9, 0xab, 0xac, 0xae...0xb1, 0xb4, 0xb6...0xb8, 0xbb, 0xbf, 0xd7, 0xf7 => .punctuation,
        0x2010...0x2027,
        0x2030...0x205e,
        0x20a0...0x20c0,
        0x2190...0x245f,
        0x2500...0x2775,
        0x2794...0x2bff,
        0x2e00...0x2e7f,
        => .punctuation,
        0x3001...0x3003,
        0x3008...0x3011,
        0x3014...0x301f,
        0xff01...0xff0f,
        0xff1a...0xff20,
        0xff3b...0xff40,
        0xff5b...0xff65,
        => .punctuation,
        0x1f000...0x1faff => .punctuation,
        else => .other,
    };
}

/// The bytes that can start inline syntax.
const special_bytes = blk: {
    var table: [256]bool = @splat(false);
    for ("\\`*_~[]<&\n") |byte| table[byte] = true;
    break :blk table;
};

/// The index of the first byte at or after `from` that can start inline syntax, or `text.len`.
fn nextSpecial(text: []const u8, from: usize) usize {
    const lanes = 16;
    const Chunk = @Vector(lanes, u8);
    var index = from;
    while (index + lanes <= text.len) : (index += lanes) {
        const chunk: Chunk = text[index..][0..lanes].*;
        var found: @Vector(lanes, bool) = @splat(false);
        inline for ("\\`*_~[]<&\n") |byte| found = found | (chunk == @as(Chunk, @splat(byte)));
        const mask: u16 = @bitCast(found);
        if (mask != 0) return index + @ctz(mask);
    }
    while (index < text.len and !special_bytes[text[index]]) index += 1;
    return index;
}

test "nextSpecial finds the first special byte at any offset" {
    const text = "plain text that is long enough * for two chunks and a tail_ with [link] `code`\n&amp;";
    for (0..text.len + 1) |from| {
        var expected = from;
        while (expected < text.len and std.mem.findScalar(u8, "\\`*_~[]<&\n", text[expected]) == null) expected += 1;
        try testing.expectEqual(expected, nextSpecial(text, from));
    }
}

/// The most nested links, images and emphasis. Deeper markup stays as text.
const inline_depth_max = 64;

const Inlines = struct {
    parser: *Parser,
    input: Text,
    tokens: *std.ArrayList(Token),
    /// The indexes of the bracket tokens.
    brackets: std.ArrayList(u32) = .empty,
    /// The number of `brackets` that open before a link. A link cannot contain
    /// a link, so these brackets start only images.
    brackets_before_link: usize = 0,
    /// The lengths of backtick runs that no later run closes.
    unclosed_runs: std.bit_set.Static(64) = .empty,

    fn run(self: *Inlines) Allocator.Error![]const Inline {
        const arena = self.parser.arena;
        const text = self.input.text;
        if (text.len == 0) return &.{};
        var bare = try self.nextBareLink(0);
        if (bare == null and nextSpecial(text, 0) == text.len) {
            return arena.dupe(Inline, &.{.{ .text = self.input }});
        }
        var plain_start: usize = 0;
        var index: usize = 0;
        while (index < text.len) {
            while (bare) |link| {
                if (link.range.start >= index) break;
                bare = try self.nextBareLink(index);
            }
            if (bare) |link| if (link.range.start == index) {
                try self.flush(plain_start, index);
                try self.tokens.append(arena, .{ .bare_link = .{ .range = link.range, .url = link.url } });
                index = link.range.end;
                plain_start = index;
                continue;
            };
            const char = text[index];
            switch (char) {
                '\\' => {
                    if (index + 1 < text.len and std.ascii.isPunctuation(text[index + 1])) {
                        try self.flush(plain_start, index);
                        try self.tokens.append(
                            arena,
                            .{
                                .replaced = .{ .text = text[index + 1 .. index + 2], .range = range(index, index + 2) },
                            },
                        );
                        index += 2;
                        plain_start = index;
                        continue;
                    }
                    if (index + 1 < text.len and text[index + 1] == '\n') {
                        try self.flush(plain_start, index);
                        const start = index;
                        index += 2;
                        while (index < text.len and text[index] == ' ') index += 1;
                        try self.tokens.append(arena, .{
                            .node = .{ .item = .{ .hard_break = self.between(start, index) } },
                        });
                        plain_start = index;
                        continue;
                    }
                },
                '`' => {
                    const run_len = (std.mem.findNone(u8, text[index..], "`") orelse text.len - index);
                    if (self.codeClose(index + run_len, run_len)) |close| {
                        try self.flush(plain_start, index);
                        const content = try codeContent(arena, try self.input.slice(arena, index + run_len, close));
                        if (visible(content)) |inner| try self.parser.node(self.span(index, close + run_len), inner);
                        try self.tokens.append(arena, .{ .node = .{ .item = .{ .code = content } } });
                        index = close + run_len;
                        plain_start = index;
                        continue;
                    }
                    index += run_len;
                    continue;
                },
                '*', '_', '~' => {
                    const run_len: u32 = @intCast(
                        std.mem.findNone(u8, text[index..], &.{char}) orelse text.len - index,
                    );
                    try self.flush(plain_start, index);
                    const before = classBefore(text, index);
                    const after = classAt(text, index + run_len);
                    const left = after != .space and (after != .punctuation or before != .other);
                    const right = before != .space and (before != .punctuation or after != .other);
                    const before_punctuation = before == .punctuation;
                    const after_punctuation = after == .punctuation;
                    var delimiter: Delimiter = .{
                        .char = char,
                        .at = @intCast(index),
                        .len = run_len,
                        .original = run_len,
                        .can_open = left,
                        .can_close = right,
                    };
                    switch (char) {
                        '_' => {
                            delimiter.can_open = left and (!right or before_punctuation);
                            delimiter.can_close = right and (!left or after_punctuation);
                        },
                        '~' => {
                            delimiter.can_open = left and run_len == 2;
                            delimiter.can_close = right and run_len == 2;
                        },
                        else => {},
                    }
                    try self.tokens.append(arena, .{ .delimiter = delimiter });
                    index += run_len;
                    plain_start = index;
                    continue;
                },
                '[' => {
                    const image = index > plain_start and text[index - 1] == '!';
                    const at = if (image) index - 1 else index;
                    try self.flush(plain_start, at);
                    try self.brackets.append(arena, @intCast(self.tokens.items.len));
                    try self.tokens.append(
                        arena,
                        .{ .bracket = .{ .at = @intCast(at), .image = image } },
                    );
                    index += 1;
                    plain_start = index;
                    continue;
                },
                ']' => {
                    try self.flush(plain_start, index);
                    index = try self.closeBracket(index);
                    plain_start = index;
                    continue;
                },
                '<' => {
                    if (autolink(text[index..])) |link| {
                        try self.flush(plain_start, index);
                        const label = text[index + 1 .. index + link.len - 1];
                        const url = try encodeUrl(
                            arena,
                            if (link.email) try std.mem.concat(arena, u8, &.{ "mailto:", label }) else label,
                        );
                        const content = try arena.dupe(
                            Inline,
                            &.{.{ .text = try self.input.slice(arena, index + 1, index + link.len - 1) }},
                        );
                        try self.node(index, index + link.len, index + 1, index + link.len - 1);
                        try self.tokens.append(arena, .{
                            .node = .{ .item = .{ .link = .{ .url = url, .content = content } } },
                        });
                        index += link.len;
                        plain_start = index;
                        continue;
                    }
                },
                '&' => {
                    if (try entity(arena, text[index..])) |found| {
                        try self.flush(plain_start, index);
                        try self.tokens.append(
                            arena,
                            .{ .replaced = .{ .text = found.text, .range = range(index, index + found.len) } },
                        );
                        index += found.len;
                        plain_start = index;
                        continue;
                    }
                },
                '\n' => {
                    const before = text[plain_start..index];
                    const hard = std.mem.endsWith(u8, before, "  ");
                    const kept = plain_start + std.mem.trimEnd(u8, before, " ").len;
                    try self.flush(plain_start, kept);
                    index += 1;
                    while (index < text.len and text[index] == ' ') index += 1;
                    const line_end = self.between(kept, index);
                    try self.tokens.append(
                        arena,
                        .{
                            .node = .{
                                .item = if (hard) .{ .hard_break = line_end } else .{ .soft_break = line_end },
                            },
                        },
                    );
                    plain_start = index;
                    continue;
                },
                else => {},
            }
            const end = if (bare) |link| @max(link.range.start, plain_start) else text.len;
            index = if (end <= index) end else nextSpecial(text[0..end], index + 1);
        }
        try self.flush(plain_start, text.len);
        try self.linkBare();
        try self.processEmphasis(0);
        return self.toInlines(self.tokens.items);
    }

    /// The start of the run of `ticks` backticks that closes a code span whose content starts at `from`.
    fn codeClose(self: *Inlines, from: usize, ticks: usize) ?usize {
        const tracked = ticks < self.unclosed_runs.capacity();
        if (tracked and self.unclosed_runs.isSet(ticks)) return null;
        if (findCodeClose(self.input.text, from, ticks)) |close| return close;
        if (tracked) self.unclosed_runs.set(ticks);
        return null;
    }

    const BareLink = struct { range: Range, url: []const u8 };

    /// The first URL without markup that starts at or after `from`.
    fn nextBareLink(self: *Inlines, from: usize) Allocator.Error!?BareLink {
        if (!self.parser.options.bare_links) return null;
        const text = self.input.text;
        const found = findBareLink(text, from) orelse return null;
        const shown = text[found.start..found.end];
        const arena = self.parser.arena;
        const url = if (std.ascii.startsWithIgnoreCase(shown, "www."))
            try std.mem.concat(arena, u8, &.{ "http://", shown })
        else
            shown;
        return .{ .range = found, .url = try encodeUrl(arena, url) };
    }

    /// Makes a link of each URL without markup.
    fn linkBare(self: *Inlines) Allocator.Error!void {
        const arena = self.parser.arena;
        for (self.tokens.items) |*token| switch (token.*) {
            .bare_link => |bare| {
                const shown = try self.input.slice(arena, bare.range.start, bare.range.end);
                const content = try arena.dupe(Inline, &.{.{ .text = shown }});
                token.* = .{ .node = .{ .item = .{ .link = .{ .url = bare.url, .content = content } } } };
            },
            else => {},
        };
    }

    fn range(start: usize, end: usize) Range {
        return .{ .start = @intCast(start), .end = @intCast(end) };
    }

    fn flush(self: *Inlines, start: usize, end: usize) Allocator.Error!void {
        if (end > start) try self.tokens.append(self.parser.arena, .{ .text = range(start, end) });
    }

    /// Source span for input bytes `[start, end)`.
    fn span(self: *const Inlines, start: usize, end: usize) Span {
        return .{ .start = self.input.startOf(start), .end = self.input.endOf(end) };
    }

    /// Source span from input byte `start` up to input byte `end`.
    fn between(self: *const Inlines, start: usize, end: usize) Span {
        return .{ .start = self.input.startOf(start), .end = self.input.startOf(end) };
    }

    /// Records a construct with content trimmed to non-whitespace bytes inside
    /// `[inner_start, inner_end)`.
    fn node(
        self: *Inlines,
        outer_start: usize,
        outer_end: usize,
        inner_start: usize,
        inner_end: usize,
    ) Allocator.Error!void {
        if (!self.parser.options.sources) return;
        const inner = self.input.text[inner_start..inner_end];
        const first = std.mem.findNone(u8, inner, " \t\n") orelse return;
        const last = std.mem.findLastNone(u8, inner, " \t\n").? + 1;
        try self.parser.node(self.span(outer_start, outer_end), self.span(inner_start + first, inner_start + last));
    }

    /// Handles a `]` at `index`: a link when a bracket opens it and a
    /// destination follows, else text. Returns where to go on.
    fn closeBracket(self: *Inlines, index: usize) Allocator.Error!usize {
        const arena = self.parser.arena;
        const tokens = self.tokens;
        const open: usize = self.brackets.pop() orelse {
            try tokens.append(arena, .{ .text = range(index, index + 1) });
            return index + 1;
        };
        const active = self.brackets.items.len >= self.brackets_before_link;
        self.brackets_before_link = @min(self.brackets_before_link, self.brackets.items.len);
        const bracket = tokens.items[open].bracket;
        const content_at = bracket.at + bracket.len();
        const destination = if (!active and !bracket.image)
            null
        else
            try linkDestination(arena, self.input.text, index + 1) orelse try self.reference(content_at - 1, index);
        const found = destination orelse {
            tokens.items[open] = .{ .text = range(bracket.at, content_at) };
            try tokens.append(arena, .{ .text = range(index, index + 1) });
            return index + 1;
        };
        for (tokens.items[open + 1 ..]) |*token| {
            switch (token.*) {
                .bare_link => |bare| token.* = .{ .text = bare.range },
                else => {},
            }
        }
        try self.processEmphasis(open + 1);
        const depth = depthAround(tokens.items[open + 1 ..]);
        if (depth > inline_depth_max) {
            tokens.items[open] = .{ .text = range(bracket.at, content_at) };
            try tokens.append(arena, .{ .text = range(index, index + 1) });
            self.brackets.clearRetainingCapacity();
            self.brackets_before_link = 0;
            return index + 1;
        }
        const content = try self.toInlines(tokens.items[open + 1 ..]);
        try self.node(bracket.at, found.end, content_at, index);
        tokens.shrinkRetainingCapacity(open);
        const link: Inline.Link = .{ .url = found.target.url, .title = found.target.title, .content = content };
        try tokens.append(arena, .{ .node = .{
            .item = if (bracket.image) .{ .image = link } else .{ .link = link },
            .depth = depth,
        } });
        if (bracket.image) return found.end;
        self.brackets_before_link = self.brackets.items.len;
        return found.end;
    }

    /// The target of a reference link whose text is between the brackets at
    /// `start` and `close`.
    fn reference(self: *Inlines, start: usize, close: usize) Allocator.Error!?Destination {
        const definitions = &self.parser.definitions;
        if (definitions.count() == 0) return null;
        const text = self.input.text;
        var label = text[start + 1 .. close];
        var end = close + 1;
        if (end < text.len and text[end] == '[') {
            if (labelEnd(text, end)) |label_end| {
                label = text[end + 1 .. label_end];
                end = label_end + 1;
            } else if (std.mem.startsWith(u8, text[end..], "[]")) {
                end += 2;
            }
        }
        if (label.ptr == text[start + 1 ..].ptr and labelEnd(text, start) != close) return null;
        const target = definitions.get(try normalizeLabel(self.parser.arena, label)) orelse return null;
        return .{ .target = target, .end = end };
    }

    /// Pairs the delimiter runs from `bottom` on into emphasis, strong and
    /// strikethrough, as CommonMark's "process emphasis" does.
    fn processEmphasis(self: *Inlines, bottom: usize) Allocator.Error!void {
        const tokens = self.tokens;
        var bottoms: [bottom_kinds]usize = @splat(bottom);
        var kept = bottom;
        for (bottom..tokens.items.len) |index| {
            var token = tokens.items[index];
            while (token == .delimiter and token.delimiter.can_close) {
                const closing = token.delimiter;
                const kind_bottom = &bottoms[bottomKind(closing)];
                const open = findOpener(tokens.items[0..kept], kind_bottom.*, closing) orelse {
                    kind_bottom.* = kept;
                    break;
                };
                const content = tokens.items[open + 1 .. kept];
                const depth = depthAround(content);
                if (depth > inline_depth_max) {
                    kind_bottom.* = kept;
                    break;
                }
                const opening = tokens.items[open].delimiter;
                const used: u32 = if (closing.char == '~') closing.len else if (opening.len >= 2 and
                    closing.len >= 2) 2 else 1;
                const inner = try self.toInlines(content);
                const item: Inline = if (closing.char == '~') .{
                    .strike = inner,
                } else if (used == 2) .{ .strong = inner } else .{ .emphasis = inner };
                try self.node(opening.at + opening.len - used, closing.at + used, opening.at + opening.len, closing.at);

                kept = open;
                if (opening.len > used) {
                    tokens.items[open].delimiter.len -= used;
                    kept += 1;
                }
                for (&bottoms) |*lowest| lowest.* = @min(lowest.*, kept);
                token = .{ .node = .{ .item = item, .depth = depth } };
                if (closing.len > used) {
                    std.debug.assert(kept < index);
                    tokens.items[kept] = token;
                    kept += 1;
                    token = .{ .delimiter = closing };
                    token.delimiter.at += used;
                    token.delimiter.len -= used;
                }
            }
            std.debug.assert(kept <= index);
            tokens.items[kept] = token;
            kept += 1;
        }
        tokens.shrinkRetainingCapacity(kept);
    }

    /// The last delimiter run of `tokens`, from `bottom` on, that `closing` can close.
    fn findOpener(tokens: []const Token, bottom: usize, closing: Delimiter) ?usize {
        var at = tokens.len;
        while (at > bottom) {
            at -= 1;
            if (tokens[at] != .delimiter) continue;
            const opening = tokens[at].delimiter;
            if (opening.char != closing.char or !opening.can_open) continue;
            if (closing.char == '~') {
                if (opening.len == closing.len) return at;
                continue;
            }
            const either_side = opening.can_close or closing.can_open;
            const both_multiples = opening.original % 3 == 0 and closing.original % 3 == 0;
            if (either_side and (opening.original + closing.original) % 3 == 0 and !both_multiples) continue;
            return at;
        }
        return null;
    }

    /// The depth of a node that contains `tokens`.
    fn depthAround(tokens: []const Token) u8 {
        var deepest: u8 = 0;
        for (tokens) |token| {
            if (token == .node) deepest = @max(deepest, token.node.depth);
        }
        return deepest + 1;
    }

    const bottom_kinds = 3 * 2 * 3;

    /// Closers of the same kind accept the same openers. When one finds no
    /// opener, a later one skips the tokens before it.
    fn bottomKind(closing: Delimiter) usize {
        const char: usize = switch (closing.char) {
            '*' => 0,
            '_' => 1,
            '~' => 2,
            else => unreachable,
        };
        return (char * 2 + @intFromBool(closing.can_open)) * 3 + closing.original % 3;
    }

    fn toInlines(self: *Inlines, tokens: []const Token) Allocator.Error![]const Inline {
        const arena = self.parser.arena;
        var count: usize = 0;
        var scan: usize = 0;
        while (scan < tokens.len) {
            if (tokens[scan] == .node) {
                count += 1;
                scan += 1;
                continue;
            }
            count += 1;
            while (scan < tokens.len and tokens[scan] != .node) : (scan += 1) {}
        }
        if (count == 0) return &.{};
        const out = try arena.alloc(Inline, count);
        var out_idx: usize = 0;
        var i: usize = 0;
        while (i < tokens.len) {
            if (tokens[i] == .node) {
                out[out_idx] = tokens[i].node.item;
                out_idx += 1;
                i += 1;
                continue;
            }

            const start = i;
            var len: usize = 0;
            while (i < tokens.len and tokens[i] != .node) : (i += 1) {
                len += switch (tokens[i]) {
                    .text => |text| text.end - text.start,
                    .replaced => |replaced| replaced.text.len,
                    .delimiter => |delimiter| delimiter.len,
                    .bracket => |bracket| bracket.len(),
                    .node, .bare_link => unreachable,
                };
            }
            out[out_idx] = .{ .text = try self.joinText(tokens[start..i], len) };
            out_idx += 1;
        }
        std.debug.assert(out_idx == count);
        return out;
    }

    fn joinText(self: *Inlines, tokens: []const Token, len: usize) Allocator.Error!Text {
        const arena = self.parser.arena;
        if (tokens.len == 1 and tokens[0] == .text) return self.input.slice(
            arena,
            tokens[0].text.start,
            tokens[0].text.end,
        );
        var out = self.parser.builder();
        try out.text.ensureTotalCapacityPrecise(arena, len);
        for (tokens) |token| switch (token) {
            .text => |text| try out.appendFrom(arena, self.input, text.start, text.end),
            .replaced => |replaced| try out.append(
                arena,
                replaced.text,
                self.span(replaced.range.start, replaced.range.end),
            ),
            .delimiter => |delimiter| try out.appendFrom(arena, self.input, delimiter.at, delimiter.at + delimiter.len),
            .bracket => |bracket| try out.appendFrom(arena, self.input, bracket.at, bracket.at + bracket.len()),
            .node, .bare_link => unreachable,
        };
        return out.finish();
    }
};

fn findCodeClose(text: []const u8, from: usize, run: usize) ?usize {
    var index = from;
    while (std.mem.findScalarPos(u8, text, index, '`')) |start| {
        const length = std.mem.findNone(u8, text[start..], "`") orelse text.len - start;
        if (length == run) return start;
        index = start + length;
    }
    return null;
}

fn codeContent(arena: Allocator, raw: Text) Allocator.Error!Text {
    var content = raw;
    if (std.mem.findScalar(u8, raw.text, '\n') != null) {
        const bytes = try arena.dupe(u8, raw.text);
        std.mem.replaceScalar(u8, bytes, '\n', ' ');
        content.text = bytes;
    }
    const text = content.text;
    if (text.len >= 2 and text[0] == ' ' and text[text.len - 1] == ' ' and std.mem.findNone(u8, text, " ") != null) {
        return content.slice(arena, 1, text.len - 1);
    }
    return content;
}

const Autolink = struct { len: usize, email: bool };

fn autolink(text: []const u8) ?Autolink {
    const close = 1 + (std.mem.findAny(u8, text[1..], "> <\n\t") orelse return null);
    const inside = text[1..close];
    if (inside.len == 0 or text[close] != '>') return null;
    if (std.mem.findScalar(u8, inside, ':')) |colon| {
        const scheme = inside[0..colon];
        if (scheme.len < 2 or scheme.len > 32 or !std.ascii.isAlphabetic(scheme[0])) return null;
        for (scheme) |char| if (!std.ascii.isAlphanumeric(
            char,
        ) and char != '+' and char != '.' and char != '-') return null;
        return .{ .len = close + 1, .email = false };
    }
    const at = std.mem.findScalar(u8, inside, '@') orelse return null;
    if (at == 0 or at + 1 == inside.len or std.mem.findScalar(u8, inside[at + 1 ..], '.') == null) return null;
    for (inside[0..at]) |char| if (!std.ascii.isAlphanumeric(
        char,
    ) and std.mem.findScalar(u8, ".!#$%&'*+/=?^_`{|}~-", char) == null) return null;
    for (inside[at + 1 ..]) |char| if (!std.ascii.isAlphanumeric(char) and char != '.' and char != '-') return null;
    return .{ .len = close + 1, .email = true };
}

const Entity = struct { text: []const u8, len: usize };

const named_entities: std.StaticStringMap([]const u8) = .initComptime(.{
    .{ "amp", "&" },          .{ "lt", "<" },           .{ "gt", ">" },            .{ "quot", "\"" },
    .{ "apos", "'" },         .{ "nbsp", "\u{a0}" },    .{ "copy", "\u{a9}" },     .{ "reg", "\u{ae}" },
    .{ "mdash", "\u{2014}" }, .{ "ndash", "\u{2013}" }, .{ "hellip", "\u{2026}" }, .{ "rarr", "\u{2192}" },
    .{ "larr", "\u{2190}" },  .{ "times", "\u{d7}" },   .{ "deg", "\u{b0}" },
});

fn entity(arena: Allocator, text: []const u8) Allocator.Error!?Entity {
    const semicolon = std.mem.findScalar(u8, text[0..@min(text.len, 34)], ';') orelse return null;
    const name = text[1..semicolon];
    if (name.len == 0) return null;
    if (name[0] == '#') {
        const hex = name.len > 1 and (name[1] == 'x' or name[1] == 'X');
        const digits = name[if (hex) 2 else 1..];
        if (digits.len == 0 or digits.len > (if (hex) @as(usize, 6) else 7)) return null;
        const parsed = std.fmt.parseInt(u32, digits, if (hex) 16 else 10) catch return null;
        const code: u21 = if (parsed == 0 or
            parsed > 0x10ffff or (parsed >= 0xd800 and parsed <= 0xdfff)) 0xfffd else @intCast(
            parsed,
        );
        const bytes = try arena.alloc(u8, 4);
        const len = std.unicode.utf8Encode(code, bytes[0..4]) catch return null;
        return .{ .text = bytes[0..len], .len = semicolon + 1 };
    }
    const value = named_entities.get(name) orelse return null;
    return .{ .text = value, .len = semicolon + 1 };
}

/// Finds a URL without markup that starts at or after `from`, after a
/// character that is not a letter or a digit.
fn findBareLink(text: []const u8, from: usize) ?Range {
    var at = from;
    while (std.mem.findAnyPos(u8, text, at, "hHwW")) |start| {
        at = start + 1;
        if (start > 0 and (classBefore(text, start) == .other)) continue;
        const prefix_len = for ([_][]const u8{ "https://", "http://", "www." }) |prefix| {
            if (std.ascii.startsWithIgnoreCase(text[start..], prefix)) break prefix.len;
        } else continue;
        const end = bareLinkEnd(text, start + prefix_len);
        if (end > start + prefix_len) return .{ .start = @intCast(start), .end = @intCast(end) };
    }
    return null;
}

/// The end of a URL without markup. The URL excludes a bracket that it does
/// not open, and punctuation at its end.
fn bareLinkEnd(text: []const u8, start: usize) usize {
    if (classAt(text, start) != .other) return start;
    var parens: u32 = 0;
    var brackets: u32 = 0;
    var end = start;
    while (end < text.len) {
        const char = text[end];
        switch (char) {
            '<', '>', '`', '"' => break,
            '(' => parens += 1,
            '[' => brackets += 1,
            ')' => {
                if (parens == 0) break;
                parens -= 1;
            },
            ']' => {
                if (brackets == 0) break;
                brackets -= 1;
            },
            else => {
                if (char < 0x20 or char == ' ' or char == 0x7f) break;
                if (char >= 0x80 and classAt(text, end) != .other) break;
            },
        }
        end += if (char < 0x80) 1 else std.unicode.utf8ByteSequenceLength(char) catch 1;
    }
    return start + std.mem.trimEnd(u8, text[start..@min(end, text.len)], "?!.,:;*_~'([|\\").len;
}

const Target = struct { url: []const u8, title: []const u8 = "" };
const Destination = struct { target: Target, end: usize };
/// Text as it is in the source, and the index after its markup.
const Part = struct { text: []const u8, end: usize };

fn linkDestination(arena: Allocator, text: []const u8, start: usize) Allocator.Error!?Destination {
    if (start >= text.len or text[start] != '(') return null;
    const url = linkUrl(text, skipSpace(text, start + 1)) orelse return null;
    var end = skipSpace(text, url.end);
    var title: []const u8 = "";
    if (linkTitle(text, url.end)) |found| {
        title = found.text;
        end = skipSpace(text, found.end);
    }
    if (end >= text.len or text[end] != ')') return null;
    return .{
        .target = .{
            .url = try encodeUrl(arena, try unescape(arena, url.text)),
            .title = try unescape(arena, title),
        },
        .end = end + 1,
    };
}

/// The most nested parentheses in a link destination, as in cmark.
const url_depth_max = 32;

fn linkUrl(text: []const u8, start: usize) ?Part {
    var index = start;
    if (index < text.len and text[index] == '<') {
        index += 1;
        while (index < text.len and text[index] != '>') : (index += 1) {
            if (text[index] == '\n' or text[index] == '<') return null;
            if (text[index] == '\\') index += 1;
        }
        if (index >= text.len) return null;
        return .{ .text = text[start + 1 .. index], .end = index + 1 };
    }
    var depth: usize = 0;
    while (index < text.len) : (index += 1) {
        const char = text[index];
        if (char == '\\' and index + 1 < text.len and std.ascii.isPunctuation(text[index + 1])) {
            index += 1;
        } else if (char == '(') {
            depth += 1;
            if (depth > url_depth_max) return null;
        } else if (char == ')') {
            if (depth == 0) break;
            depth -= 1;
        } else if (std.ascii.isWhitespace(char) or char < 0x20) break;
    }
    if (depth != 0) return null;
    return .{ .text = text[start..index], .end = index };
}

/// The title of a link after the spaces at `from`.
fn linkTitle(text: []const u8, from: usize) ?Part {
    const start = skipSpace(text, from);
    if (start >= text.len or start == from) return null;
    const close: u8 = switch (text[start]) {
        '"', '\'' => |char| char,
        '(' => ')',
        else => return null,
    };
    var end = start + 1;
    while (end < text.len and text[end] != close) : (end += 1) {
        if (text[end] == '\\') end += 1;
    }
    if (end >= text.len) return null;
    return .{ .text = text[start + 1 .. end], .end = end + 1 };
}

/// `url` with each byte that may not stand in a URL written as %XX, so that
/// a terminal and a browser read it the same way. A %XX already there stays.
fn encodeUrl(arena: Allocator, url: []const u8) Allocator.Error![]const u8 {
    const safe = ";/?:@&=+$,-_.!~*'()#";
    var out: std.ArrayList(u8) = .empty;
    for (url, 0..) |char, index| {
        const escaped = char == '%' and index + 2 < url.len and std.ascii.isHex(
            url[index + 1],
        ) and std.ascii.isHex(url[index + 2]);
        if (std.ascii.isAlphanumeric(char) or std.mem.findScalar(u8, safe, char) != null or escaped) {
            try out.append(arena, char);
        } else {
            try out.print(arena, "%{X:0>2}", .{char});
        }
    }
    return out.items;
}

fn skipSpace(text: []const u8, from: usize) usize {
    var index = from;
    while (index < text.len and std.ascii.isWhitespace(text[index])) index += 1;
    return index;
}

/// `text` with backslash escapes and entities resolved.
fn unescape(arena: Allocator, text: []const u8) Allocator.Error![]const u8 {
    if (std.mem.findAny(u8, text, "\\&") == null) return text;
    var out: std.ArrayList(u8) = .empty;
    var index: usize = 0;
    while (index < text.len) {
        if (text[index] == '\\' and index + 1 < text.len and std.ascii.isPunctuation(text[index + 1])) {
            try out.append(arena, text[index + 1]);
            index += 2;
        } else if (text[index] == '&') {
            if (try entity(arena, text[index..])) |found| {
                try out.appendSlice(arena, found.text);
                index += found.len;
            } else {
                try out.append(arena, '&');
                index += 1;
            }
        } else {
            try out.append(arena, text[index]);
            index += 1;
        }
    }
    return out.items;
}

pub const HtmlOptions = struct {
    /// Show each line end in a paragraph as a line break.
    breaks: bool = false,
    /// Attributes for the tag of each link, after a space.
    link_attributes: []const u8 = "",
    /// Show images that need a request. When false, such an image is a link.
    remote_images: bool = true,
    /// Appends the HTML of a code block.
    code: *const fn (Allocator, *std.ArrayList(u8), Block.Code) Allocator.Error!void = &htmlCode,
};

/// The blocks as an HTML fragment with no document wrapper. With the default
/// options, it has the form of the CommonMark reference renderer. Link targets
/// that could run a script are left out.
pub fn toHtml(arena: Allocator, blocks: []const Block, options: HtmlOptions) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try (Html{ .arena = arena, .out = &out, .options = options }).writeBlocks(blocks, false);
    return out.items;
}

fn newline(arena: Allocator, out: *std.ArrayList(u8)) Allocator.Error!void {
    if (out.items.len > 0 and out.items[out.items.len - 1] != '\n') try out.append(arena, '\n');
}

fn htmlCode(arena: Allocator, out: *std.ArrayList(u8), code: Block.Code) Allocator.Error!void {
    if (code.info.text.len > 0) {
        try out.appendSlice(arena, "<pre><code class=\"language-");
        try escape(arena, out, code.info.text);
        try out.appendSlice(arena, "\">");
    } else {
        try out.appendSlice(arena, "<pre><code>");
    }
    try escape(arena, out, code.text.text);
    try out.appendSlice(arena, "</code></pre>\n");
}

const Html = struct {
    arena: Allocator,
    out: *std.ArrayList(u8),
    options: HtmlOptions,
    in_link: bool = false,

    fn writeBlocks(self: Html, blocks: []const Block, tight: bool) Allocator.Error!void {
        const arena = self.arena;
        const out = self.out;
        for (blocks) |block| switch (block) {
            .paragraph => |content| {
                if (tight) {
                    try self.writeInlines(content);
                } else {
                    try newline(arena, out);
                    try out.appendSlice(arena, "<p>");
                    try self.writeInlines(content);
                    try out.appendSlice(arena, "</p>\n");
                }
            },
            .heading => |heading| {
                try newline(arena, out);
                try out.print(arena, "<h{d}>", .{heading.level});
                try self.writeInlines(heading.content);
                try out.print(arena, "</h{d}>\n", .{heading.level});
            },
            .code => |code| {
                try newline(arena, out);
                try self.options.code(arena, out, code);
            },
            .quote => |inner| {
                try newline(arena, out);
                try out.appendSlice(arena, "<blockquote>\n");
                try self.writeBlocks(inner, false);
                try newline(arena, out);
                try out.appendSlice(arena, "</blockquote>\n");
            },
            .list => |list| {
                try newline(arena, out);
                const tag = if (list.ordered) "ol" else "ul";
                if (list.ordered and list.start != 1) {
                    try out.print(arena, "<ol start=\"{d}\">\n", .{list.start});
                } else {
                    try out.print(arena, "<{s}>\n", .{tag});
                }
                for (list.items) |item| {
                    try out.appendSlice(arena, "<li>");
                    try self.writeBlocks(item, list.tight);
                    if (item.len > 0 and !(list.tight and item[item.len - 1] == .paragraph)) try newline(arena, out);
                    try out.appendSlice(arena, "</li>\n");
                }
                try out.print(arena, "</{s}>\n", .{tag});
            },
            .rule => {
                try newline(arena, out);
                try out.appendSlice(arena, "<hr />\n");
            },
            .table => |table| {
                try newline(arena, out);
                try out.appendSlice(arena, "<table>\n<thead>\n<tr>\n");
                for (table.head, table.aligns) |cell, alignment| try self.writeCell("th", cell, alignment);
                try out.appendSlice(arena, "</tr>\n</thead>\n");
                if (table.rows.len > 0) {
                    try out.appendSlice(arena, "<tbody>\n");
                    for (table.rows) |row| {
                        try out.appendSlice(arena, "<tr>\n");
                        for (row, table.aligns) |cell, alignment| try self.writeCell("td", cell, alignment);
                        try out.appendSlice(arena, "</tr>\n");
                    }
                    try out.appendSlice(arena, "</tbody>\n");
                }
                try out.appendSlice(arena, "</table>\n");
            },
        };
    }

    fn writeCell(
        self: Html,
        tag: []const u8,
        cell: []const Inline,
        alignment: Align,
    ) Allocator.Error!void {
        const arena = self.arena;
        const out = self.out;
        if (alignment == .none) {
            try out.print(arena, "<{s}>", .{tag});
        } else {
            try out.print(arena, "<{s} align=\"{t}\">", .{ tag, alignment });
        }
        try self.writeInlines(cell);
        try out.print(arena, "</{s}>\n", .{tag});
    }

    fn writeInlines(self: Html, inlines: []const Inline) Allocator.Error!void {
        const arena = self.arena;
        const out = self.out;
        for (inlines) |piece| switch (piece) {
            .text => |text| try escape(arena, out, text.text),
            .code => |code| {
                try out.appendSlice(arena, "<code>");
                try escape(arena, out, code.text);
                try out.appendSlice(arena, "</code>");
            },
            .emphasis => |inner| try self.wrap("em", inner),
            .strong => |inner| try self.wrap("strong", inner),
            .strike => |inner| try self.wrap("del", inner),
            .link => |link| try self.writeLink(link),
            .image => |image| {
                const embedded = std.ascii.startsWithIgnoreCase(image.url, "data:image/");
                if (!embedded and (!self.options.remote_images or !isSafe(image.url))) {
                    const url: []const Inline = &.{.{ .text = .{ .text = image.url, .pieces = &.{} } }};
                    const shown = if (image.content.len > 0) image.content else url;
                    if (self.in_link) {
                        try self.writeInlines(shown);
                    } else {
                        try self.writeLink(.{ .url = image.url, .title = image.title, .content = shown });
                    }
                    continue;
                }
                try out.appendSlice(arena, "<img src=\"");
                try escape(arena, out, image.url);
                try out.appendSlice(arena, "\" alt=\"");
                try self.writePlain(image.content);
                try out.append(arena, '"');
                try self.writeTitle(image.title);
                try out.appendSlice(arena, " />");
            },
            .soft_break => try out.appendSlice(arena, if (self.options.breaks) "<br />\n" else "\n"),
            .hard_break => try out.appendSlice(arena, "<br />\n"),
        };
    }

    fn writeLink(self: Html, link: Inline.Link) Allocator.Error!void {
        if (!isSafe(link.url)) return self.writeInlines(link.content);
        try self.out.appendSlice(self.arena, "<a href=\"");
        try escape(self.arena, self.out, link.url);
        try self.out.append(self.arena, '"');
        try self.writeTitle(link.title);
        try self.out.appendSlice(self.arena, self.options.link_attributes);
        try self.out.append(self.arena, '>');
        const content: Html = .{ .arena = self.arena, .out = self.out, .options = self.options, .in_link = true };
        try content.writeInlines(link.content);
        try self.out.appendSlice(self.arena, "</a>");
    }

    fn writeTitle(self: Html, title: []const u8) Allocator.Error!void {
        if (title.len == 0) return;
        try self.out.appendSlice(self.arena, " title=\"");
        try escape(self.arena, self.out, title);
        try self.out.append(self.arena, '"');
    }

    /// Writes the text of `inlines` without its markup.
    fn writePlain(self: Html, inlines: []const Inline) Allocator.Error!void {
        for (inlines) |piece| switch (piece) {
            .text, .code => |text| try escape(self.arena, self.out, text.text),
            .emphasis, .strong, .strike => |inner| try self.writePlain(inner),
            .link, .image => |link| try self.writePlain(link.content),
            .soft_break, .hard_break => try self.out.append(self.arena, '\n'),
        };
    }

    fn wrap(self: Html, tag: []const u8, inner: []const Inline) Allocator.Error!void {
        const arena = self.arena;
        const out = self.out;
        try out.print(arena, "<{s}>", .{tag});
        try self.writeInlines(inner);
        try out.print(arena, "</{s}>", .{tag});
    }
};

/// Whether a browser can open `url` without running a script from it or
/// reading a local file.
fn isSafe(url: []const u8) bool {
    for ([_][]const u8{ "javascript:", "vbscript:", "file:", "data:" }) |scheme| {
        if (std.ascii.startsWithIgnoreCase(url, scheme)) return false;
    }
    return true;
}

fn escape(arena: Allocator, out: *std.ArrayList(u8), text: []const u8) Allocator.Error!void {
    for (text) |char| switch (char) {
        '&' => try out.appendSlice(arena, "&amp;"),
        '<' => try out.appendSlice(arena, "&lt;"),
        '>' => try out.appendSlice(arena, "&gt;"),
        '"' => try out.appendSlice(arena, "&quot;"),
        else => try out.append(arena, char),
    };
}

const testing = std.testing;

/// Markdown and the HTML that the CommonMark reference renderer, or GFM for
/// tables and strikethrough, produces for it.
const Case = struct { []const u8, []const u8 };

const conformance = [_]Case{
    // Strikethrough (GFM)
    .{ "~~Hi~~ Hello, world!", "<p><del>Hi</del> Hello, world!</p>\n" },
    .{ "~one~ ~~two~~", "<p>~one~ <del>two</del></p>\n" },
    .{ "approx (~:30) to (~:85) and ~5ms..~10ms", "<p>approx (~:30) to (~:85) and ~5ms..~10ms</p>\n" },
    .{ "This ~~has a\n\nnew paragraph~~.", "<p>This ~~has a</p>\n<p>new paragraph~~.</p>\n" },
    .{ "~~~not closed\ncode", "<pre><code class=\"language-not\">code\n</code></pre>\n" },
    // Tables (GFM)
    .{
        "| foo | bar |\n| --- | --- |\n| baz | bim |",
        "<table>\n<thead>\n<tr>\n<th>foo</th>\n<th>bar</th>\n</tr>\n</thead>\n<tbody>\n<tr>\n<td>baz</td>\n<td>bim</" ++
            "td>\n</tr>\n</tbody>\n</table>\n",
    },
    .{
        "| abc | defghi |\n:-: | -----------:\nbar | baz",
        "<table>\n<thead>\n<tr>\n<th align=\"center\">abc</th>\n<th " ++
            "align=\"right\">defghi</th>\n</tr>\n</thead>\n<tbody>\n<tr>\n<td align=\"center\">bar</td>\n<td " ++
            "align=\"right\">baz</td>\n</tr>\n</tbody>\n</table>\n",
    },
    .{
        "| f\\|oo  |\n| ------ |\n| b `\\|` az |\n| b **\\|** im |",
        "<table>\n<thead>\n<tr>\n<th>f|oo</th>\n</tr>\n</thead>\n<tbody>\n<tr>\n<td>b <code>|</code> " ++
            "az</td>\n</tr>\n<tr>\n<td>b <strong>|</strong> im</td>\n</tr>\n</tbody>\n</table>\n",
    },
    .{
        "| abc | def |\n| --- | --- |\n| bar | baz |\n> bar",
        "<table>\n<thead>\n<tr>\n<th>abc</th>\n<th>def</th>\n</tr>\n</thead>\n<tbody>\n<tr>\n<td>bar</td>\n<td>baz</" ++
            "td>\n</tr>\n</tbody>\n</table>\n<blockquote>\n<p>bar</p>\n</blockquote>\n",
    },
    .{ "| abc | def |\n| --- |\n| bar |", "<p>| abc | def |\n| --- |\n| bar |</p>\n" },
    .{
        "| abc | def |\n| --- | --- |\n| bar |\n| bar | baz | boo |",
        "<table>\n<thead>\n<tr>\n<th>abc</th>\n<th>def</th>\n</tr>\n</thead>\n<tbody>\n<tr>\n<td>bar</td>\n<td></td>" ++
            "\n</tr>\n<tr>\n<td>bar</td>\n<td>baz</td>\n</tr>\n</tbody>\n</table>\n",
    },
    .{
        "| abc | def |\n| --- | --- |",
        "<table>\n<thead>\n<tr>\n<th>abc</th>\n<th>def</th>\n</tr>\n</thead>\n</table>\n",
    },
    .{
        "intro\n| a | b |\n| - | - |\n| 1 | 2 |",
        "<p>intro</p>\n<table>\n<thead>\n<tr>\n<th>a</th>\n<th>b</th>\n</tr>\n</thead>\n<tbody>\n<tr>\n<td>1</td>\n<" ++
            "td>2</td>\n</tr>\n</tbody>\n</table>\n",
    },
    .{
        "| a |\n| - |\n| 1 |\n- item",
        "<table>\n<thead>\n<tr>\n<th>a</th>\n</tr>\n</thead>\n<tbody>\n<tr>\n<td>1</td>\n</tr>\n</tbody>\n</table>\n" ++
            "<ul>\n<li>item</li>\n</ul>\n",
    },
    .{
        "| a |\n| - |\n| 1 |\n2. item",
        "<table>\n<thead>\n<tr>\n<th>a</th>\n</tr>\n</thead>\n<tbody>\n<tr>\n<td>1</td>\n</tr>\n</tbody>\n</table>\n" ++
            "<ol start=\"2\">\n<li>item</li>\n</ol>\n",
    },
};

test "the parse matches CommonMark and GFM for each supported construct" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var failed: usize = 0;
    for (conformance) |case| {
        const html = try toHtml(arena, (try parse(arena, case[0], .{})).blocks, .{});
        const plain = try parse(arena, case[0], .{ .sources = false });
        try testing.expectEqualStrings(html, try toHtml(arena, plain.blocks, .{}));
        try testing.expectEqual(0, plain.nodes.len);
        if (!std.mem.eql(u8, case[1], html)) {
            failed += 1;
            std.debug.print("\n--- markdown:\n{s}\n--- expected:\n{s}--- got:\n{s}", .{ case[0], case[1], html });
        }
    }
    try testing.expectEqual(0, failed);
}

test "an image that needs a request is a link when remote images are off" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const text = "![a *b*](https://a.com/x.png) ![](y.png) ![c](data:image/png;base64,QQ==) ![d](javascript:x)";
    const blocks = (try parse(arena, text, .{})).blocks;
    try testing.expectEqualStrings(
        "<p><a href=\"https://a.com/x.png\">a <em>b</em></a> <a href=\"y.png\">y.png</a> " ++
            "<img src=\"data:image/png;base64,QQ==\" alt=\"c\" /> d</p>\n",
        try toHtml(arena, blocks, .{ .remote_images = false }),
    );
    try testing.expectEqualStrings(
        "<p><img src=\"https://a.com/x.png\" alt=\"a b\" /> <img src=\"y.png\" alt=\"\" /> " ++
            "<img src=\"data:image/png;base64,QQ==\" alt=\"c\" /> d</p>\n",
        try toHtml(arena, blocks, .{}),
    );
}

test "an image in a link shows its description in that link when remote images are off" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const blocks = (try parse(arena, "[![a](x.png) *![](y.png)*](z)", .{})).blocks;
    try testing.expectEqualStrings(
        "<p><a href=\"z\">a <em>y.png</em></a></p>\n",
        try toHtml(arena, blocks, .{ .remote_images = false }),
    );
}

test "a URL without markup is a link up to the punctuation at its end" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const cases = [_]Case{
        .{ "see https://a.com.", "<p>see <a href=\"https://a.com\">https://a.com</a>.</p>\n" },
        .{
            "http://localhost:80/a_b_c",
            "<p><a href=\"http://localhost:80/a_b_c\">http://localhost:80/a_b_c</a></p>\n",
        },
        .{ "WWW.a.com, x", "<p><a href=\"http://WWW.a.com\">WWW.a.com</a>, x</p>\n" },
        .{ "(https://a.com/b_(c))", "<p>(<a href=\"https://a.com/b_(c)\">https://a.com/b_(c)</a>)</p>\n" },
        .{ "**https://a.com**", "<p><strong><a href=\"https://a.com\">https://a.com</a></strong></p>\n" },
        .{ "[https://a.com](/b)", "<p><a href=\"/b\">https://a.com</a></p>\n" },
        .{ "[see https://a.com]", "<p>[see <a href=\"https://a.com\">https://a.com</a>]</p>\n" },
        .{ "<https://a.com>", "<p><a href=\"https://a.com\">https://a.com</a></p>\n" },
        .{ "https://a.com/漢。字", "<p><a href=\"https://a.com/%E6%BC%A2\">https://a.com/漢</a>。字</p>\n" },
        .{ "`https://a.com`", "<p><code>https://a.com</code></p>\n" },
        .{ "xhttps://a.com https:// www. a.com", "<p>xhttps://a.com https:// www. a.com</p>\n" },
    };
    for (cases) |case| {
        const document = try parse(arena, case[0], .{ .bare_links = true });
        try testing.expectEqualStrings(case[1], try toHtml(arena, document.blocks, .{}));
        try expectMapped(case[0], document);
    }
}

test "a link that could run a script has no target in HTML" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    for ([_][]const u8{
        "[a](javascript:alert(1))",        "[a](JavaScript:x)",     "[a](<vbscript:x>)",
        "[a](&#106;avascript:x)",          "[a](data:text/html,x)", "[a](file:///etc/passwd)",
        "[a]\n\n[a]: javascript:alert(1)",
    }) |text| {
        const html = try toHtml(arena, (try parse(arena, text, .{ .bare_links = true })).blocks, .{});
        try testing.expect(std.mem.find(u8, html, "script:") == null);
        try testing.expect(std.mem.find(u8, html, "href=\"file:") == null);
        try testing.expect(std.mem.find(u8, html, "href=\"data:") == null);
    }
}

test "code keeps the tabs after the indentation of its block" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    for ([_][2][]const u8{
        .{ "```\n\ta\n\t\tb\n \tc\n```", "\ta\n\t\tb\n \tc\n" },
        .{ "\ta\n\t\tb\n      \tc", "a\n\tb\n  \tc\n" },
        .{ "- x\n\n  ```\n  \ta\n\tb\n  ```", "\ta\n  b\n" },
    }) |case| {
        const blocks = (try parse(arena, case[0], .{ .sources = false, .keep_tabs = true })).blocks;
        const code = if (blocks[0] == .list) blocks[0].list.items[0][1].code else blocks[0].code;
        try testing.expectEqualStrings(case[1], code.text.text);
    }
}

test "a tab separates list markers, table cells, and heading underlines like a space" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    for ([_][2][]const u8{
        .{ "-\tfoo\n\n    bar", "- foo\n\n  bar" },
        .{ "1.\tfoo\n2.\tbar", "1. foo\n2. bar" },
        .{ "-\t- foo", "- - foo" },
        .{ "-\t\tfoo", "- foo" },
        .{ "-\t", "- " },
        .{ "a\n-\tb", "a\n- b" },
        .{ "|\ta\t|\tb\t|\n|\t-\t|\t:-:\t|\n|\t1\t|\t2\t|\t", "| a | b |\n| - | :-: |\n| 1 | 2 |" },
        .{ "Title\n---\t", "Title\n---" },
    }) |case| {
        const tabbed = try toHtml(arena, (try parse(arena, case[0], .{})).blocks, .{});
        const spaced = try toHtml(arena, (try parse(arena, case[1], .{})).blocks, .{});
        try testing.expectEqualStrings(spaced, tabbed);
    }
    const quote = (try parse(arena, "> text\n>\t===", .{})).blocks[0].quote;
    try testing.expect(quote[0] == .paragraph);
}

test "text without markup is one paragraph of the same words" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const blocks = (try parse(arena, "just words", .{})).blocks;
    try testing.expectEqual(1, blocks.len);
    try testing.expectEqualStrings("just words", blocks[0].paragraph[0].text.text);
}

test "many adjacent inline pieces fit in bounded memory" {
    var buffer: [256 * 1024]u8 = undefined;
    var fixed: std.heap.FixedBufferAllocator = .init(&buffer);
    const suffix = " `code` tail";
    var input: [2048 + suffix.len]u8 = undefined;
    for (0..1024) |i| input[2 * i ..][0..2].* = "\\*".*;
    input[2048..].* = suffix.*;
    const inlines = (try parse(fixed.allocator(), &input, .{})).blocks[0].paragraph;
    try testing.expectEqual(3, inlines.len);
    const stars: [1024]u8 = @splat('*');
    try testing.expectEqualStrings(&(stars ++ " ".*), inlines[0].text.text);
    try testing.expectEqualStrings("code", inlines[1].code.text);
    try testing.expectEqualStrings(" tail", inlines[2].text.text);
}

test "document starts record the input offset of each top-level block" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const plain = "\n# Title\n\n  para\n\n- item\n";
    const plain_doc = try parse(arena, plain, .{ .sources = false });
    try testing.expectEqualSlices(usize, &.{ 1, 10, 18 }, plain_doc.starts);

    const tabbed = "\tcode\r\n\r\n  para\r\n";
    const tabbed_doc = try parse(arena, tabbed, .{ .sources = false });
    try testing.expectEqualSlices(usize, &.{ 0, 9 }, tabbed_doc.starts);
}

/// Why an example of the CommonMark spec does not pass.
const Missing = enum {
    /// Labels match without regard to case only for ASCII letters.
    label_case,
    /// HTML written inline or as a block shows as text.
    raw_html,
    /// Only common named entities are known; the full list has over 2000.
    entity,
    /// A tab right after the marker of a list item or a quote.
    tab_after_marker,
    /// A lazy line in a quote that looks like the underline of a heading.
    lazy_setext_line,
};

/// Sections of the spec for constructs that the parser does not have.
const missing_sections = [_]struct { []const u8, Missing }{
    .{ "HTML blocks", .raw_html },
    .{ "Raw HTML", .raw_html },
};

/// Examples in the other sections that need one of those constructs.
const missing_examples = [_]struct { why: Missing, examples: []const u32 }{
    .{ .why = .label_case, .examples = &.{
        206, 540,
    } },
    .{ .why = .raw_html, .examples = &.{
        21, 201, 308, 309, 344, 475, 476, 477, 491, 494, 524, 536, 642, 643,
    } },
    .{ .why = .entity, .examples = &.{
        25, 31, 32, 33, 34, 503,
    } },
    .{ .why = .tab_after_marker, .examples = &.{
        6, 7,
    } },
    .{ .why = .lazy_setext_line, .examples = &.{
        93,
    } },
};

fn missing(example: u32) ?Missing {
    for (missing_examples) |group| {
        if (std.mem.findScalar(u32, group.examples, example) != null) return group.why;
    }
    return null;
}

test "the parse matches every example of the CommonMark spec that needs only what it has" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const Example = struct { markdown: []const u8, html: []const u8, example: u32, section: []const u8 };
    const examples = try std.json.parseFromSliceLeaky(
        []const Example,
        arena,
        @embedFile("testdata/spec.json"),
        .{ .ignore_unknown_fields = true },
    );

    var passed: usize = 0;
    var wrong: usize = 0;
    next: for (examples) |example| {
        for (missing_sections) |section| {
            if (std.mem.eql(u8, section[0], example.section)) continue :next;
        }
        const html = try toHtml(arena, (try parse(arena, example.markdown, .{})).blocks, .{});
        const plain = try parse(arena, example.markdown, .{ .sources = false });
        try testing.expectEqualStrings(html, try toHtml(arena, plain.blocks, .{}));
        try testing.expectEqual(0, plain.nodes.len);
        const matches = std.mem.eql(u8, html, example.html);
        const why = missing(example.example);
        if (matches and why != null) {
            std.debug.print("example {d} passes, but is listed as needing {t}\n", .{ example.example, why.? });
            wrong += 1;
        } else if (!matches and why == null) {
            std.debug.print(
                "example {d} ({s})\n{s}\n--- expected:\n{s}--- got:\n{s}\n",
                .{ example.example, example.section, example.markdown, example.html, html },
            );
            wrong += 1;
        } else if (matches) passed += 1;
    }
    try testing.expectEqual(0, wrong);
    try testing.expectEqual(563, passed);
}

const Mapper = struct {
    text: []const u8,
    end: u32 = 0,

    fn checkText(self: *Mapper, item: Text) !void {
        var at: u32 = 0;
        for (item.pieces) |piece| {
            try testing.expectEqual(at, piece.at);
            at += piece.len;
            try testing.expect(piece.src.start >= self.end);
            try testing.expect(piece.src.start <= piece.src.end and piece.src.end <= self.text.len);
            self.end = piece.src.end;
            if (piece.len != piece.src.len()) continue;
            const from = self.text[piece.src.start..piece.src.end];
            for (item.text[piece.at..][0..piece.len], from) |got, want| {
                if (got != want and !(std.ascii.isWhitespace(got) and std.ascii.isWhitespace(want))) {
                    std.debug.print("shows {s} for {s}\n", .{ item.text[piece.at..][0..piece.len], from });
                    return error.TestUnexpectedResult;
                }
            }
        }
        try testing.expectEqual(item.text.len, at);
    }

    fn checkBlocks(self: *Mapper, blocks: []const Block) !void {
        for (blocks) |block| switch (block) {
            .paragraph => |content| try self.checkInlines(content),
            .heading => |heading| try self.checkInlines(heading.content),
            .code => |code| {
                try self.checkText(code.info);
                try self.checkText(code.text);
            },
            .quote => |inner| try self.checkBlocks(inner),
            .list => |list| for (list.items) |item| try self.checkBlocks(item),
            .rule => {},
            .table => |table| {
                for (table.head) |cell| try self.checkInlines(cell);
                for (table.rows) |row| for (row) |cell| try self.checkInlines(cell);
            },
        };
    }

    fn checkInlines(self: *Mapper, inlines: []const Inline) !void {
        for (inlines) |piece| switch (piece) {
            .text, .code => |text| try self.checkText(text),
            .emphasis, .strong, .strike => |inner| try self.checkInlines(inner),
            .link, .image => |link| try self.checkInlines(link.content),
            .soft_break, .hard_break => |span| {
                try testing.expect(span.start >= self.end);
                try testing.expect(span.start <= span.end and span.end <= self.text.len);
                self.end = span.end;
            },
        };
    }
};

/// Verifies piece ordering, source coverage, and construct nesting.
fn expectMapped(text: []const u8, document: Document) !void {
    for (document.nodes) |node| {
        try testing.expect(node.outer.start <= node.inner.start);
        try testing.expect(node.inner.start < node.inner.end);
        try testing.expect(node.inner.end <= node.outer.end);
        try testing.expect(node.outer.end <= text.len);
    }
    var mapper: Mapper = .{ .text = text };
    try mapper.checkBlocks(document.blocks);
}

test "shown text maps to the source it shows in every example" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const Example = struct { markdown: []const u8, example: u32 };
    const examples = try std.json.parseFromSliceLeaky(
        []const Example,
        arena,
        @embedFile("testdata/spec.json"),
        .{ .ignore_unknown_fields = true },
    );
    for (examples) |example| {
        errdefer std.debug.print("example {d}:\n{s}\n", .{ example.example, example.markdown });
        try expectMapped(example.markdown, try parse(arena, example.markdown, .{}));
    }
    for (conformance) |case| {
        errdefer std.debug.print("case:\n{s}\n", .{case[0]});
        try expectMapped(case[0], try parse(arena, case[0], .{}));
    }
}

test "a parse gives each construct the source of its markup and its content" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const text =
        \\# Title
        \\
        \\Some **bold** and [a `b`](u)
        \\
        \\- item
        \\
        \\> quote
        \\
        \\```zig
        \\x
        \\```
        \\
        \\| a | b |
        \\| - | - |
        \\| 1 | 2 |
    ;
    try testing.expectEqualStrings(
        \\# Title <- Title
        \\`b` <- b
        \\[a `b`](u) <- a `b`
        \\**bold** <- bold
        \\- item <- item
        \\> quote <- quote
        \\```zig
        \\x
        \\``` <- zig
        \\x
        \\| a | b | <- a | b
        \\| 1 | 2 | <- 1 | 2
        \\
    , try nodeSources(arena, text));
    try testing.expectEqualStrings("**a\n> b** <- a\n> b\n" ++
        "- **a\n> b** <- **a\n> b**\n" ++
        "~~s~~ <- s\n" ++
        "> - **a\n> b**\n>\n> lazy ~~s~~\nline <- - **a\n> b**\n>\n> lazy ~~s~~\nline\n" ++
        "<http://x> <- http://x\n" ++
        "Setext <http://x>\r\n=== <- Setext <http://x>\n" ++
        "\tcode\r\n\tmore <- code\r\n\tmore\n", try nodeSources(
        arena,
        "> - **a\n> b**\n>\n> lazy ~~s~~\nline\n\nSetext <http://x>\r\n===\r\n\n\tcode\r\n\tmore\n",
    ));
}

/// Each construct of `text` as its source and its content's source, a line each.
fn nodeSources(arena: Allocator, text: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for ((try parse(arena, text, .{})).nodes) |node| {
        try out.print(
            arena,
            "{s} <- {s}\n",
            .{ text[node.outer.start..node.outer.end], text[node.inner.start..node.inner.end] },
        );
    }
    return out.items;
}

test "any text parses to blocks and constructs within the text" {
    try helpers.fuzzBytes(4096, parseAnyText, &.{
        "# Title\n\nSome *em* and **strong** `code` [link](http://a \"t\") ~~gone~~\n",
        "- one\n  - two\n\t- three\n1. first\n2) second\n> quote\n> > nested\n",
        "```zig\nconst a = 1;\n```\n\n| a | b |\n|:--|--:|\n| 1 | 2 |\n",
        "[a] [b][a] [www.a.com][]\n\n[a]: <u>\n 't'\n[www.a.com]: b\n> see https://a.com/(b).\n",
    });
}

fn checkTextSpans(shown: Text, input_len: usize) !void {
    for (shown.pieces) |piece| {
        try testing.expect(@as(usize, piece.at) + piece.len <= shown.text.len);
        try testing.expect(piece.src.start <= piece.src.end);
        try testing.expect(piece.src.end <= input_len);
    }
}

fn checkInlineSpans(inlines: []const Inline, input_len: usize) !void {
    for (inlines) |item| switch (item) {
        .text, .code => |shown| try checkTextSpans(shown, input_len),
        .emphasis, .strong, .strike => |children| try checkInlineSpans(children, input_len),
        .link, .image => |link| try checkInlineSpans(link.content, input_len),
        .soft_break, .hard_break => |span| {
            try testing.expect(span.start <= span.end);
            try testing.expect(span.end <= input_len);
        },
    };
}

fn checkBlockSpans(blocks: []const Block, input_len: usize) !void {
    for (blocks) |block| switch (block) {
        .paragraph => |inlines| try checkInlineSpans(inlines, input_len),
        .heading => |heading| try checkInlineSpans(heading.content, input_len),
        .code => |code| {
            try checkTextSpans(code.info, input_len);
            try checkTextSpans(code.text, input_len);
        },
        .quote => |children| try checkBlockSpans(children, input_len),
        .list => |list| for (list.items) |item| try checkBlockSpans(item, input_len),
        .table => |table| {
            for (table.head) |cell| try checkInlineSpans(cell, input_len);
            for (table.rows) |row| for (row) |cell| try checkInlineSpans(cell, input_len);
        },
        .rule => {},
    };
}

fn parseAnyText(text: []const u8) anyerror!void {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const document = try parse(arena_state.allocator(), text, .{});

    try testing.expectEqual(document.blocks.len, document.starts.len);
    var previous: usize = 0;
    for (document.starts) |start| {
        try testing.expect(start >= previous);
        try testing.expect(start <= text.len);
        previous = start;
    }
    for (document.nodes) |node| {
        try testing.expect(node.outer.start <= node.inner.start);
        try testing.expect(node.inner.start <= node.inner.end);
        try testing.expect(node.inner.end <= node.outer.end);
        try testing.expect(node.outer.end <= text.len);
    }
    try checkBlockSpans(document.blocks, text.len);

    const linked = try parse(arena_state.allocator(), text, .{ .bare_links = true, .keep_tabs = true });
    try checkBlockSpans(linked.blocks, text.len);

    const plain = try parse(arena_state.allocator(), text, .{ .sources = false });
    try testing.expectEqualSlices(usize, document.starts, plain.starts);
    try testing.expectEqual(0, plain.nodes.len);
}

/// Tokens that start, end or change the meaning of a construct.
const growth_tokens = [_][]const u8{
    "*",    "**a",   "_a ",     "*a_ ",  "a* ", "~~a", "[",     "![",          "](",   "]",
    "a]",   "(",     "`",       "``a",   "<a",  "&",   "\\",    "|",           "a|\n", "\n",
    "\n\n", "> ",    "- ",      "- a\n", "1. ", "a\n", "```\n", "http://a.b ", "\"",   "[a](b)",
    "](a)", "[](<a", "[](a \"",
};

fn parseAndRender(arena: Allocator, text: []const u8) anyerror!void {
    const document = try parse(arena, text, .{ .bare_links = true });
    _ = try toHtml(arena, document.blocks, .{});
}

/// A table with as many columns as rows, whose rows have one cell each.
fn parseTableOfShortRows(arena: Allocator, text: []const u8) anyerror!void {
    const columns = text.len / 8;
    var out: std.ArrayList(u8) = .empty;
    try out.appendNTimes(arena, '|', columns + 1);
    try out.append(arena, '\n');
    for (0..columns) |_| try out.appendSlice(arena, "|-");
    try out.appendSlice(arena, "|\n");
    for (0..columns) |_| try out.appendSlice(arena, "a\n");
    try parseAndRender(arena, out.items);
}

test "the cost of parsing and rendering grows with the length of the input" {
    try helpers.growth.expectLinear(parseAndRender, testing.io, &growth_tokens);
    try helpers.growth.expectLinear(parseTableOfShortRows, testing.io, &.{"a"});
}

fn inlineDepth(inlines: []const Inline) usize {
    var deepest: usize = 0;
    for (inlines) |item| deepest = @max(deepest, switch (item) {
        .emphasis, .strong, .strike => |inner| 1 + inlineDepth(inner),
        .link, .image => |link| 1 + inlineDepth(link.content),
        else => 0,
    });
    return deepest;
}

test "nested emphasis and images past the depth limit stay as text" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    for ([_][2][]const u8{ .{ "*", "*" }, .{ "*a **b ", " c** d*" }, .{ "![", "](u)" } }) |pair| {
        var text: std.ArrayList(u8) = .empty;
        for (0..400) |_| try text.appendSlice(arena, pair[0]);
        try text.append(arena, 'x');
        for (0..400) |_| try text.appendSlice(arena, pair[1]);
        const document = try parse(arena, text.items, .{});
        const depth = inlineDepth(document.blocks[0].paragraph);
        try testing.expect(depth > 8);
        try testing.expect(depth <= 64);
    }
}
