//! CommonMark + GFM (tables and strikethrough) parser for model output. Omits
//! raw HTML, link reference definitions and images; unrecognized syntax stays
//! as plain text so no content is dropped.

const std = @import("std");
const builtin = @import("builtin");
const source = @import("source.zig");
const trace = @import("../trace.zig");

const Allocator = std.mem.Allocator;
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
    pub const Code = struct { info: Text = .empty, text: Text };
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
};

pub const Options = struct {
    /// Record source spans for shown text and constructs. When false, text has
    /// no pieces, break spans are empty, and `Document.nodes` is empty.
    sources: bool = true,
};

/// Parses `text` into blocks. Returned slices point into `text` or `arena`,
/// and spans are byte offsets into `text`.
pub fn parse(arena: Allocator, text: []const u8, options: Options) Allocator.Error!Document {
    const trace_span = trace.begin("markdown.parse");
    defer trace_span.end();
    std.debug.assert(text.len <= std.math.maxInt(u32) / 4);
    var parser: Parser = .{ .arena = arena, .buffer = text, .sources = options.sources };
    const expanded = indentHasTab(text);
    if (expanded) {
        const tabs = try expandTabs(arena, text, options.sources);
        parser.buffer = tabs.text;
        if (options.sources) parser.map = tabs.pieces;
    }
    var lines: std.ArrayList([]const u8) = .empty;
    var rest = parser.buffer;
    while (rest.len > 0) {
        const end = std.mem.findScalar(u8, rest, '\n') orelse rest.len;
        try lines.append(arena, std.mem.trimEnd(u8, rest[0..end], "\r"));
        rest = rest[@min(end + 1, rest.len)..];
    }
    var starts: std.ArrayList(usize) = .empty;
    const parsed = try parseBlocks(&parser, lines.items, &starts);
    std.debug.assert(parsed.blocks.len == starts.items.len);
    if (expanded) {
        mapLinesToOffsets(text, starts.items);
    } else {
        for (starts.items) |*at| at.* = parser.offset(lines.items[at.*].ptr);
    }
    return .{ .blocks = parsed.blocks, .starts = starts.items, .nodes = parser.nodes.items };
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

/// Parses blocks from lines slicing into `buffer`.
const block_depth_max: u8 = 64;

const Parser = struct {
    arena: Allocator,
    buffer: []const u8,
    /// Maps `buffer` bytes back to the input when `buffer` was tab-expanded.
    map: ?[]const Piece = null,
    sources: bool,
    depth: u8 = 0,
    nodes: std.ArrayList(Node) = .empty,

    fn builder(self: *const Parser) Builder {
        return .{ .keep = self.sources };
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
        if (!self.sources or bytes.len == 0) return .{ .text = bytes, .pieces = &.{} };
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

    fn addPieces(self: *Parser, out: *Builder, bytes: []const u8, at: u32) Allocator.Error!void {
        if (!self.sources) return;
        if (self.map) |map| {
            const start = self.offset(bytes.ptr);
            try out.addPieces(self.arena, map, start, start + bytes.len, at);
        } else {
            try out.add(self.arena, .{ .at = at, .len = @intCast(bytes.len), .src = self.span(bytes) });
        }
    }

    fn node(self: *Parser, outer: Span, inner: Span) Allocator.Error!void {
        if (!self.sources or inner.len() == 0) return;
        std.debug.assert(outer.start <= inner.start);
        std.debug.assert(inner.end <= outer.end);
        try self.nodes.append(self.arena, .{ .outer = outer, .inner = inner });
    }

    fn inlines(self: *Parser, input: Text) Allocator.Error![]const Inline {
        var parser: Inlines = .{ .parser = self, .input = input };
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
    const rest = std.mem.trim(u8, line, " ");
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
    if (end < line.len and line[end] != ' ') return null;
    const after = line[end..];
    if (isBlank(after)) {
        marker.empty = true;
        marker.content = end + 1;
        return marker;
    }
    const spaces = indentOf(after);
    // Five or more spaces start indented code inside the item.
    marker.content = if (spaces > 4) end + 1 else end + spaces;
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
                if (code_line.len >= 4) try p.append(&text, code_line[4..]);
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
                try p.append(&text, dedent(lines[end], fence.indent));
                try text.append(arena, "\n", .{ .start = p.lineEnd(lines[end]), .end = nextStart(p, lines, end) });
            }
            const info = std.mem.sliceTo(fence.info, ' ');
            const unescaped = try unescape(arena, info);
            const info_text: Text = if (unescaped.ptr == info.ptr) try p.text(info) else .{
                .text = unescaped,
                .pieces = if (p.sources) try arena.dupe(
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
            try blocks.append(arena, .{ .code = .{ .info = info_text, .text = code } });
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
        const input = if (end == index + 1)
            try p.text(std.mem.trimEnd(u8, std.mem.trimStart(u8, line, " "), " \t"))
        else
            try paragraphText(p, lines[index..end]);
        const content = try p.inlines(input);
        const inner: Span = .{ .start = input.startOf(0), .end = input.endOf(input.text.len) };
        if (level) |found| {
            const outer: Span = .{ .start = inner.start, .end = p.lineEnd(std.mem.trimEnd(u8, lines[end], " ")) };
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
        const content_at = @min(marker.content, line.len);
        try item.append(arena, if (marker.empty) line[line.len..] else line[content_at..]);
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
            } else if (!previous_blank and !interruptsParagraph(
                next,
            ) and listMarker(next) == null and lastIsParagraph(item.items)) {
                try item.append(arena, next);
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

/// Whether the last line that is not blank continues a paragraph, so a lazy line can follow it.
fn lastIsParagraph(lines: []const []const u8) bool {
    if (lines.len == 0) return false;
    const last = lines[lines.len - 1];
    if (isBlank(last)) return false;
    var fence: ?Fence = null;
    for (lines) |line| {
        if (fence) |open| {
            if (closesFence(line, open)) fence = null;
        } else fence = openFence(line);
    }
    return fence == null and indentOf(last) < 4 and !isRule(last) and atxHeading(last) == null;
}

fn isDelimiterRow(line: []const u8) bool {
    const cells = splitRow(line);
    if (cells.count == 0) return false;
    var dashes = false;
    var iterator = cells;
    while (iterator.next()) |cell| {
        const trimmed = std.mem.trim(u8, cell, " ");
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
    var text = std.mem.trim(u8, line, " ");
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
        const cell = std.mem.trim(u8, delimiters.next().?, " ");
        const left = cell[0] == ':';
        const right = cell[cell.len - 1] == ':';
        alignment.* = if (left and right) .center else if (left) .left else if (right) .right else .none;
    }
    const head = try parseCells(p, lines[begin], columns);
    var extent: Span = .{ .start = head.outer.start, .end = p.lineEnd(std.mem.trimEnd(u8, lines[begin + 1], " ")) };
    var rows: std.ArrayList([]const []const Inline) = .empty;
    var index = begin + 2;
    while (index < lines.len) : (index += 1) {
        const line = lines[index];
        if (isBlank(
            line,
        ) or openFence(line) != null or atxHeading(line) != null or isRule(line) or startsQuote(line)) break;
        const row = try parseCells(p, line, columns);
        try rows.append(arena, row.cells);
        extent.end = row.outer.end;
    }
    return .{ .table = .{ .aligns = aligns, .head = head.cells, .rows = rows.items }, .end = index, .extent = extent };
}

const Cells = struct { cells: []const []const Inline, outer: Span };

fn parseCells(p: *Parser, line: []const u8, columns: usize) Allocator.Error!Cells {
    const cells = try p.arena.alloc([]const Inline, columns);
    var row = splitRow(line);
    var inner: ?Span = null;
    for (cells) |*cell| {
        const text = if (row.next()) |found| std.mem.trim(u8, found, " ") else "";
        if (text.len == 0) {
            cell.* = &.{};
            continue;
        }
        inner = join(inner, p.span(text));
        cell.* = try p.inlines(try cellText(p, text));
    }
    const outer: Span = .{
        .start = p.startOf(line.ptr + indentOf(line)),
        .end = p.lineEnd(std.mem.trimEnd(u8, line, " ")),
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
    node: Inline,
    delimiter: Delimiter,
    /// A `[` that may start a link.
    bracket: struct { at: u32, active: bool },
};

fn isPunctuation(char: u8) bool {
    return switch (char) {
        '!'...'/', ':'...'@', '['...'`', '{'...'~' => true,
        else => false,
    };
}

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
        return if (isSpace(char)) .space else if (isPunctuation(char)) .punctuation else .other;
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

fn isSpace(char: u8) bool {
    return char == ' ' or char == '\t' or char == '\n' or char == '\r' or char == 0x0b or char == 0x0c;
}

/// Parses inline elements within one block.
const Inlines = struct {
    parser: *Parser,
    input: Text,
    tokens: std.ArrayList(Token) = .empty,

    fn run(self: *Inlines) Allocator.Error![]const Inline {
        const arena = self.parser.arena;
        const text = self.input.text;
        var plain_start: usize = 0;
        var index: usize = 0;
        while (index < text.len) {
            const char = text[index];
            switch (char) {
                '\\' => {
                    if (index + 1 < text.len and isPunctuation(text[index + 1])) {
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
                        try self.tokens.append(arena, .{ .node = .{ .hard_break = self.between(start, index) } });
                        plain_start = index;
                        continue;
                    }
                },
                '`' => {
                    const run_len = (std.mem.findNone(u8, text[index..], "`") orelse text.len - index);
                    if (findCodeClose(text, index + run_len, run_len)) |close| {
                        try self.flush(plain_start, index);
                        const content = try codeContent(arena, try self.input.slice(arena, index + run_len, close));
                        if (visible(content)) |inner| try self.parser.node(self.span(index, close + run_len), inner);
                        try self.tokens.append(arena, .{ .node = .{ .code = content } });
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
                            delimiter.can_open = left and run_len <= 2;
                            delimiter.can_close = right and run_len <= 2;
                        },
                        else => {},
                    }
                    try self.tokens.append(arena, .{ .delimiter = delimiter });
                    index += run_len;
                    plain_start = index;
                    continue;
                },
                '[' => {
                    try self.flush(plain_start, index);
                    try self.tokens.append(arena, .{ .bracket = .{ .at = @intCast(index), .active = true } });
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
                        try self.tokens.append(arena, .{ .node = .{ .link = .{ .url = url, .content = content } } });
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
                        .{ .node = if (hard) .{ .hard_break = line_end } else .{ .soft_break = line_end } },
                    );
                    plain_start = index;
                    continue;
                },
                else => {},
            }
            index += 1;
        }
        try self.flush(plain_start, text.len);
        try self.processEmphasis(0);
        return self.toInlines(self.tokens.items);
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
        if (!self.parser.sources) return;
        const inner = self.input.text[inner_start..inner_end];
        const first = std.mem.findNone(u8, inner, " \t\n") orelse return;
        const last = std.mem.findLastNone(u8, inner, " \t\n").? + 1;
        try self.parser.node(self.span(outer_start, outer_end), self.span(inner_start + first, inner_start + last));
    }

    /// Handles a `]` at `index`: a link when a bracket opens it and a
    /// destination follows, else text. Returns where to go on.
    fn closeBracket(self: *Inlines, index: usize) Allocator.Error!usize {
        const arena = self.parser.arena;
        const tokens = &self.tokens;
        var opener: ?usize = null;
        var at = tokens.items.len;
        while (at > 0) {
            at -= 1;
            if (tokens.items[at] == .bracket) {
                opener = at;
                break;
            }
        }
        const open = opener orelse {
            try tokens.append(arena, .{ .text = range(index, index + 1) });
            return index + 1;
        };
        const bracket = tokens.items[open].bracket;
        const destination = if (bracket.active) try linkDestination(arena, self.input.text, index + 1) else null;
        const found = destination orelse {
            tokens.items[open] = .{ .text = range(bracket.at, bracket.at + 1) };
            try tokens.append(arena, .{ .text = range(index, index + 1) });
            return index + 1;
        };
        try self.processEmphasis(open + 1);
        const content = try self.toInlines(tokens.items[open + 1 ..]);
        try self.node(bracket.at, found.end, bracket.at + 1, index);
        tokens.shrinkRetainingCapacity(open);
        try tokens.append(
            arena,
            .{ .node = .{ .link = .{ .url = found.url, .title = found.title, .content = content } } },
        );
        // A link holds no other link.
        for (tokens.items[0..open]) |*token| {
            if (token.* == .bracket) token.bracket.active = false;
        }
        return found.end;
    }

    /// Pairs the delimiter runs from `bottom` on into emphasis, strong and
    /// strikethrough, as CommonMark's "process emphasis" does.
    fn processEmphasis(self: *Inlines, bottom: usize) Allocator.Error!void {
        const arena = self.parser.arena;
        const tokens = &self.tokens;
        var closer = bottom;
        while (closer < tokens.items.len) {
            const closing = switch (tokens.items[closer]) {
                .delimiter => |delimiter| delimiter,
                else => {
                    closer += 1;
                    continue;
                },
            };
            if (!closing.can_close) {
                closer += 1;
                continue;
            }
            var opener: ?usize = null;
            var at = closer;
            while (at > bottom) {
                at -= 1;
                const opening = switch (tokens.items[at]) {
                    .delimiter => |delimiter| delimiter,
                    else => continue,
                };
                if (opening.char != closing.char or !opening.can_open) continue;
                if (closing.char == '~') {
                    if (opening.len != closing.len) continue;
                } else if ((opening.can_close or closing.can_open) and
                    (opening.original + closing.original) % 3 == 0 and !(opening.original % 3 == 0 and
                    closing.original % 3 == 0))
                {
                    continue;
                }
                opener = at;
                break;
            }
            const open = opener orelse {
                closer += 1;
                continue;
            };
            const opening = tokens.items[open].delimiter;
            const used: u32 = if (closing.char == '~') closing.len else if (opening.len >= 2 and
                closing.len >= 2) 2 else 1;
            const inner = try self.toInlines(tokens.items[open + 1 .. closer]);
            const node_value: Inline = if (closing.char == '~') .{
                .strike = inner,
            } else if (used == 2) .{ .strong = inner } else .{ .emphasis = inner };
            try self.node(opening.at + opening.len - used, closing.at + used, opening.at + opening.len, closing.at);

            var replacement: std.ArrayList(Token) = .empty;
            if (opening.len > used) {
                var left = opening;
                left.len -= used;
                try replacement.append(arena, .{ .delimiter = left });
            }
            try replacement.append(arena, .{ .node = node_value });
            const node_at = open + replacement.items.len - 1;
            if (closing.len > used) {
                var right = closing;
                right.at += used;
                right.len -= used;
                try replacement.append(arena, .{ .delimiter = right });
            }
            try tokens.replaceRange(arena, open, closer + 1 - open, replacement.items);
            closer = node_at + 1;
        }
    }

    fn toInlines(self: *Inlines, tokens: []const Token) Allocator.Error![]const Inline {
        const arena = self.parser.arena;
        var out: std.ArrayList(Inline) = .empty;
        var i: usize = 0;
        while (i < tokens.len) {
            if (tokens[i] == .node) {
                try out.append(arena, tokens[i].node);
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
                    .bracket => 1,
                    .node => unreachable,
                };
            }
            try out.append(arena, .{ .text = try self.joinText(tokens[start..i], len) });
        }
        return out.items;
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
            .bracket => |bracket| try out.appendFrom(arena, self.input, bracket.at, bracket.at + 1),
            .node => unreachable,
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
    const close = std.mem.findScalar(u8, text, '>') orelse return null;
    const inside = text[1..close];
    if (inside.len == 0 or std.mem.findAny(u8, inside, " <\n\t") != null) return null;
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

const named_entities = std.StaticStringMap([]const u8).initComptime(.{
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

const Destination = struct { url: []const u8, title: []const u8, end: usize };

fn linkDestination(arena: Allocator, text: []const u8, start: usize) Allocator.Error!?Destination {
    if (start >= text.len or text[start] != '(') return null;
    var index = start + 1;
    index = skipSpace(text, index);
    var url: []const u8 = "";
    if (index < text.len and text[index] == '<') {
        var close = index + 1;
        while (close < text.len and text[close] != '>') : (close += 1) {
            if (text[close] == '\n' or text[close] == '<') return null;
            if (text[close] == '\\') close += 1;
        }
        if (close >= text.len) return null;
        url = text[index + 1 .. close];
        index = close + 1;
    } else {
        const begin = index;
        var depth: usize = 0;
        while (index < text.len) : (index += 1) {
            const char = text[index];
            if (char == '\\' and index + 1 < text.len and isPunctuation(text[index + 1])) {
                index += 1;
            } else if (char == '(') {
                depth += 1;
            } else if (char == ')') {
                if (depth == 0) break;
                depth -= 1;
            } else if (isSpace(char) or char < 0x20) break;
        }
        if (depth != 0) return null;
        url = text[begin..index];
    }
    var title: []const u8 = "";
    const before_title = index;
    index = skipSpace(text, index);
    if (index < text.len and
        index > before_title and (text[index] == '"' or text[index] == '\'' or text[index] == '('))
    {
        const close_char: u8 = if (text[index] == '(') ')' else text[index];
        var end = index + 1;
        while (end < text.len and text[end] != close_char) : (end += 1) {
            if (text[end] == '\\') end += 1;
        }
        if (end >= text.len) return null;
        title = text[index + 1 .. end];
        index = skipSpace(text, end + 1);
    }
    if (index >= text.len or text[index] != ')') return null;
    return .{
        .url = try encodeUrl(arena, try unescape(arena, url)),
        .title = try unescape(arena, title),
        .end = index + 1,
    };
}

/// `url` with each byte that may not stand in a URL written as %XX, so that
/// a terminal and a browser read it the same way. A %XX already there stays.
fn encodeUrl(arena: Allocator, url: []const u8) Allocator.Error![]const u8 {
    const safe = ";/?:@&=+$,-_.!~*'()#";
    var out: std.ArrayList(u8) = .empty;
    for (url, 0..) |char, index| {
        const escaped = char == '%' and index + 2 < url.len + 0 and std.ascii.isHex(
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
    while (index < text.len and isSpace(text[index])) index += 1;
    return index;
}

/// `text` with backslash escapes and entities resolved.
fn unescape(arena: Allocator, text: []const u8) Allocator.Error![]const u8 {
    if (std.mem.findAny(u8, text, "\\&") == null) return text;
    var out: std.ArrayList(u8) = .empty;
    var index: usize = 0;
    while (index < text.len) {
        if (text[index] == '\\' and index + 1 < text.len and isPunctuation(text[index + 1])) {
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

/// The blocks as HTML, in the form of the CommonMark reference renderer.
/// Tests compare it with the examples of the spec.
pub fn toHtml(arena: Allocator, blocks: []const Block) Allocator.Error![]const u8 {
    comptime std.debug.assert(builtin.is_test);
    var out: std.ArrayList(u8) = .empty;
    try htmlBlocks(arena, &out, blocks, false);
    return out.items;
}

fn newline(arena: Allocator, out: *std.ArrayList(u8)) Allocator.Error!void {
    if (out.items.len > 0 and out.items[out.items.len - 1] != '\n') try out.append(arena, '\n');
}

fn htmlBlocks(arena: Allocator, out: *std.ArrayList(u8), blocks: []const Block, tight: bool) Allocator.Error!void {
    for (blocks) |block| switch (block) {
        .paragraph => |content| {
            if (tight) {
                try htmlInlines(arena, out, content);
            } else {
                try newline(arena, out);
                try out.appendSlice(arena, "<p>");
                try htmlInlines(arena, out, content);
                try out.appendSlice(arena, "</p>\n");
            }
        },
        .heading => |heading| {
            try newline(arena, out);
            try out.print(arena, "<h{d}>", .{heading.level});
            try htmlInlines(arena, out, heading.content);
            try out.print(arena, "</h{d}>\n", .{heading.level});
        },
        .code => |code| {
            try newline(arena, out);
            if (code.info.text.len > 0) {
                try out.appendSlice(arena, "<pre><code class=\"language-");
                try escape(arena, out, code.info.text);
                try out.appendSlice(arena, "\">");
            } else {
                try out.appendSlice(arena, "<pre><code>");
            }
            try escape(arena, out, code.text.text);
            try out.appendSlice(arena, "</code></pre>\n");
        },
        .quote => |inner| {
            try newline(arena, out);
            try out.appendSlice(arena, "<blockquote>\n");
            try htmlBlocks(arena, out, inner, false);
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
                try htmlBlocks(arena, out, item, list.tight);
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
            for (table.head, table.aligns) |cell, alignment| try htmlCell(arena, out, "th", cell, alignment);
            try out.appendSlice(arena, "</tr>\n</thead>\n");
            if (table.rows.len > 0) {
                try out.appendSlice(arena, "<tbody>\n");
                for (table.rows) |row| {
                    try out.appendSlice(arena, "<tr>\n");
                    for (row, table.aligns) |cell, alignment| try htmlCell(arena, out, "td", cell, alignment);
                    try out.appendSlice(arena, "</tr>\n");
                }
                try out.appendSlice(arena, "</tbody>\n");
            }
            try out.appendSlice(arena, "</table>\n");
        },
    };
}

fn htmlCell(
    arena: Allocator,
    out: *std.ArrayList(u8),
    tag: []const u8,
    cell: []const Inline,
    alignment: Align,
) Allocator.Error!void {
    if (alignment == .none) {
        try out.print(arena, "<{s}>", .{tag});
    } else {
        try out.print(arena, "<{s} align=\"{t}\">", .{ tag, alignment });
    }
    try htmlInlines(arena, out, cell);
    try out.print(arena, "</{s}>\n", .{tag});
}

fn htmlInlines(arena: Allocator, out: *std.ArrayList(u8), inlines: []const Inline) Allocator.Error!void {
    for (inlines) |piece| switch (piece) {
        .text => |text| try escape(arena, out, text.text),
        .code => |code| {
            try out.appendSlice(arena, "<code>");
            try escape(arena, out, code.text);
            try out.appendSlice(arena, "</code>");
        },
        .emphasis => |inner| try wrap(arena, out, "em", inner),
        .strong => |inner| try wrap(arena, out, "strong", inner),
        .strike => |inner| try wrap(arena, out, "del", inner),
        .link => |link| {
            try out.appendSlice(arena, "<a href=\"");
            try escape(arena, out, link.url);
            try out.append(arena, '"');
            if (link.title.len > 0) {
                try out.appendSlice(arena, " title=\"");
                try escape(arena, out, link.title);
                try out.append(arena, '"');
            }
            try out.append(arena, '>');
            try htmlInlines(arena, out, link.content);
            try out.appendSlice(arena, "</a>");
        },
        .soft_break => try out.append(arena, '\n'),
        .hard_break => try out.appendSlice(arena, "<br />\n"),
    };
}

fn wrap(arena: Allocator, out: *std.ArrayList(u8), tag: []const u8, inner: []const Inline) Allocator.Error!void {
    try out.print(arena, "<{s}>", .{tag});
    try htmlInlines(arena, out, inner);
    try out.print(arena, "</{s}>", .{tag});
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
    // Paragraphs and line breaks
    .{ "aaa\n\nbbb", "<p>aaa</p>\n<p>bbb</p>\n" },
    .{ "aaa\nbbb", "<p>aaa\nbbb</p>\n" },
    .{ "  aaa\n bbb", "<p>aaa\nbbb</p>\n" },
    .{ "aaa  \nbbb", "<p>aaa<br />\nbbb</p>\n" },
    .{ "aaa\\\nbbb", "<p>aaa<br />\nbbb</p>\n" },
    .{ "aaa     ", "<p>aaa</p>\n" },
    .{ "\n\naaa\n\n", "<p>aaa</p>\n" },
    // Thematic breaks
    .{ "***\n---\n___", "<hr />\n<hr />\n<hr />\n" },
    .{ " - - -", "<hr />\n" },
    .{ "--", "<p>--</p>\n" },
    .{ "_____________________________________", "<hr />\n" },
    .{ "Foo\n***\nbar", "<p>Foo</p>\n<hr />\n<p>bar</p>\n" },
    // ATX headings
    .{ "# foo\n## foo\n###### foo", "<h1>foo</h1>\n<h2>foo</h2>\n<h6>foo</h6>\n" },
    .{ "####### foo", "<p>####### foo</p>\n" },
    .{ "#5 bolt", "<p>#5 bolt</p>\n" },
    .{ "# foo *bar* \\*baz\\*", "<h1>foo <em>bar</em> *baz*</h1>\n" },
    .{ "## foo ##", "<h2>foo</h2>\n" },
    .{ "### foo ### b", "<h3>foo ### b</h3>\n" },
    .{ "# foo#", "<h1>foo#</h1>\n" },
    .{ "#", "<h1></h1>\n" },
    .{ "Foo bar\n# baz\nBar foo", "<p>Foo bar</p>\n<h1>baz</h1>\n<p>Bar foo</p>\n" },
    // Setext headings
    .{ "Foo *bar*\n=========\n\nFoo *bar*\n---------", "<h1>Foo <em>bar</em></h1>\n<h2>Foo <em>bar</em></h2>\n" },
    .{ "Foo\nbar\n===", "<h1>Foo\nbar</h1>\n" },
    // Indented code
    .{ "    a simple\n      indented code block", "<pre><code>a simple\n  indented code block\n</code></pre>\n" },
    .{ "    chunk1\n\n    chunk2", "<pre><code>chunk1\n\nchunk2\n</code></pre>\n" },
    .{ "Foo\n    bar", "<p>Foo\nbar</p>\n" },
    // Fenced code
    .{ "```\n<\n >\n```", "<pre><code>&lt;\n &gt;\n</code></pre>\n" },
    .{ "~~~\naaa\n~~~", "<pre><code>aaa\n</code></pre>\n" },
    .{ "```\naaa\n~~~\n```", "<pre><code>aaa\n~~~\n</code></pre>\n" },
    .{ "````\naaa\n```\n``````", "<pre><code>aaa\n```\n</code></pre>\n" },
    .{ "```\n\n  \n```", "<pre><code>\n  \n</code></pre>\n" },
    .{ "```\n```", "<pre><code></code></pre>\n" },
    .{ "```", "<pre><code></code></pre>\n" },
    .{ " ```\n aaa\naaa\n```", "<pre><code>aaa\naaa\n</code></pre>\n" },
    .{
        "```ruby\ndef foo(x)\n  return 3\nend\n```",
        "<pre><code class=\"language-ruby\">def foo(x)\n  return 3\nend\n</code></pre>\n",
    },
    .{ "```zig startline=3\nx\n```", "<pre><code class=\"language-zig\">x\n</code></pre>\n" },
    .{ "foo\n```\nbar\n```\nbaz", "<p>foo</p>\n<pre><code>bar\n</code></pre>\n<p>baz</p>\n" },
    // Block quotes
    .{ "> # Foo\n> bar\n> baz", "<blockquote>\n<h1>Foo</h1>\n<p>bar\nbaz</p>\n</blockquote>\n" },
    .{ "># Foo\n>bar\n> baz", "<blockquote>\n<h1>Foo</h1>\n<p>bar\nbaz</p>\n</blockquote>\n" },
    .{ "> bar\nbaz\n> foo", "<blockquote>\n<p>bar\nbaz\nfoo</p>\n</blockquote>\n" },
    .{ "> foo\n---", "<blockquote>\n<p>foo</p>\n</blockquote>\n<hr />\n" },
    .{ ">", "<blockquote>\n</blockquote>\n" },
    .{ "> foo\n\n> bar", "<blockquote>\n<p>foo</p>\n</blockquote>\n<blockquote>\n<p>bar</p>\n</blockquote>\n" },
    .{ "> foo\n>\n> bar", "<blockquote>\n<p>foo</p>\n<p>bar</p>\n</blockquote>\n" },
    .{
        "> > > foo\nbar",
        "<blockquote>\n<blockquote>\n<blockquote>\n<p>foo\nbar</p>\n</blockquote>\n</blockquote>\n</blockquote>\n",
    },
    // Lists
    .{ "- one\n- two", "<ul>\n<li>one</li>\n<li>two</li>\n</ul>\n" },
    .{ "- one\n\n- two", "<ul>\n<li>\n<p>one</p>\n</li>\n<li>\n<p>two</p>\n</li>\n</ul>\n" },
    .{ "- one\n\n  two", "<ul>\n<li>\n<p>one</p>\n<p>two</p>\n</li>\n</ul>\n" },
    .{ "- one\n\n two", "<ul>\n<li>one</li>\n</ul>\n<p>two</p>\n" },
    .{ "1.  A paragraph\n    with two lines.", "<ol>\n<li>A paragraph\nwith two lines.</li>\n</ol>\n" },
    .{
        "- foo\n  - bar\n    - baz",
        "<ul>\n<li>foo\n<ul>\n<li>bar\n<ul>\n<li>baz</li>\n</ul>\n</li>\n</ul>\n</li>\n</ul>\n",
    },
    .{ "- foo\n- bar\n+ baz", "<ul>\n<li>foo</li>\n<li>bar</li>\n</ul>\n<ul>\n<li>baz</li>\n</ul>\n" },
    .{ "1. foo\n2. bar\n3) baz", "<ol>\n<li>foo</li>\n<li>bar</li>\n</ol>\n<ol start=\"3\">\n<li>baz</li>\n</ol>\n" },
    .{ "3. foo\n4. bar", "<ol start=\"3\">\n<li>foo</li>\n<li>bar</li>\n</ol>\n" },
    .{ "Foo\n- bar\n- baz", "<p>Foo</p>\n<ul>\n<li>bar</li>\n<li>baz</li>\n</ul>\n" },
    .{
        "The number of windows in my house is\n14.  The number of doors is 6.",
        "<p>The number of windows in my house is\n14.  The number of doors is 6.</p>\n",
    },
    .{ "- a\n- b\n\n- c", "<ul>\n<li>\n<p>a</p>\n</li>\n<li>\n<p>b</p>\n</li>\n<li>\n<p>c</p>\n</li>\n</ul>\n" },
    .{
        "- a\n  > b\n  ```\n  c\n  ```\n- d",
        "<ul>\n<li>a\n<blockquote>\n<p>b</p>\n</blockquote>\n<pre><code>c\n</code></pre>\n</li>\n<li>d</li>\n</ul>\n",
    },
    .{ "-\n  foo\n-\n  ```\n  bar\n  ```", "<ul>\n<li>foo</li>\n<li>\n<pre><code>bar\n</code></pre>\n</li>\n</ul>\n" },
    .{ "- foo\n-\n- bar", "<ul>\n<li>foo</li>\n<li></li>\n<li>bar</li>\n</ul>\n" },
    .{ "- a\nlazy", "<ul>\n<li>a\nlazy</li>\n</ul>\n" },
    .{ "* * *", "<hr />\n" },
    .{ "- # Foo\n- Bar\n  ---\n  baz", "<ul>\n<li>\n<h1>Foo</h1>\n</li>\n<li>\n<h2>Bar</h2>\nbaz</li>\n</ul>\n" },
    // Code spans
    .{ "`foo`", "<p><code>foo</code></p>\n" },
    .{ "`` foo ` bar ``", "<p><code>foo ` bar</code></p>\n" },
    .{ "` `` `", "<p><code>``</code></p>\n" },
    .{ "`  ``  `", "<p><code> `` </code></p>\n" },
    .{ "` a`", "<p><code> a</code></p>\n" },
    .{ "``\nfoo\nbar  \nbaz\n``", "<p><code>foo bar   baz</code></p>\n" },
    .{ "`foo\\`bar`", "<p><code>foo\\</code>bar`</p>\n" },
    .{ "*foo`*`", "<p>*foo<code>*</code></p>\n" },
    .{ "```foo``", "<p>```foo``</p>\n" },
    .{ "`foo", "<p>`foo</p>\n" },
    // Emphasis and strong emphasis
    .{ "*foo bar*", "<p><em>foo bar</em></p>\n" },
    .{ "a * foo bar*", "<p>a * foo bar*</p>\n" },
    .{ "foo*bar*", "<p>foo<em>bar</em></p>\n" },
    .{ "5*6*78", "<p>5<em>6</em>78</p>\n" },
    .{ "_foo bar_", "<p><em>foo bar</em></p>\n" },
    .{ "foo_bar_", "<p>foo_bar_</p>\n" },
    .{ "snake_case_name", "<p>snake_case_name</p>\n" },
    .{ "**foo bar**", "<p><strong>foo bar</strong></p>\n" },
    .{ "__foo bar__", "<p><strong>foo bar</strong></p>\n" },
    .{ "foo**bar**", "<p>foo<strong>bar</strong></p>\n" },
    .{ "*foo **bar** baz*", "<p><em>foo <strong>bar</strong> baz</em></p>\n" },
    .{ "***strong emph***", "<p><em><strong>strong emph</strong></em></p>\n" },
    .{ "***strong** in emph*", "<p><em><strong>strong</strong> in emph</em></p>\n" },
    .{ "*foo**bar**baz*", "<p><em>foo<strong>bar</strong>baz</em></p>\n" },
    .{ "*foo**bar*", "<p><em>foo**bar</em></p>\n" },
    .{ "**foo*", "<p>*<em>foo</em></p>\n" },
    .{ "*foo**", "<p><em>foo</em>*</p>\n" },
    .{ "foo *\\**", "<p>foo <em>*</em></p>\n" },
    .{ "*(*foo*)*", "<p><em>(<em>foo</em>)</em></p>\n" },
    .{
        "**Gomphocarpus (*Gomphocarpus physocarpus*, syn.\n*Asclepias physocarpa*)**",
        "<p><strong>Gomphocarpus (<em>Gomphocarpus physocarpus</em>, syn.\n<em>Asclepias " ++
            "physocarpa</em>)</strong></p>\n",
    },
    // Strikethrough (GFM)
    .{ "~~Hi~~ Hello, world!", "<p><del>Hi</del> Hello, world!</p>\n" },
    .{ "~one~ ~~two~~", "<p><del>one</del> <del>two</del></p>\n" },
    .{ "This ~~has a\n\nnew paragraph~~.", "<p>This ~~has a</p>\n<p>new paragraph~~.</p>\n" },
    .{ "~~~not closed\ncode", "<pre><code class=\"language-not\">code\n</code></pre>\n" },
    // Links
    .{ "[link](/uri \"title\")", "<p><a href=\"/uri\" title=\"title\">link</a></p>\n" },
    .{ "[link](/uri)", "<p><a href=\"/uri\">link</a></p>\n" },
    .{ "[link]()", "<p><a href=\"\">link</a></p>\n" },
    .{ "[link](<my uri>)", "<p><a href=\"my%20uri\">link</a></p>\n" },
    .{ "[link](foo(and(bar)))", "<p><a href=\"foo(and(bar))\">link</a></p>\n" },
    .{
        "[link *foo **bar** `#`*](/uri)",
        "<p><a href=\"/uri\">link <em>foo <strong>bar</strong> <code>#</code></em></a></p>\n",
    },
    .{ "[foo [bar](/uri)](/uri)", "<p>[foo <a href=\"/uri\">bar</a>](/uri)</p>\n" },
    .{ "[link] (/uri)", "<p>[link] (/uri)</p>\n" },
    .{ "*[foo*](/uri)", "<p>*<a href=\"/uri\">foo*</a></p>\n" },
    .{ "[a](b) and [c](d)", "<p><a href=\"b\">a</a> and <a href=\"d\">c</a></p>\n" },
    .{ "[unclosed", "<p>[unclosed</p>\n" },
    // Autolinks
    .{ "<http://foo.bar.baz>", "<p><a href=\"http://foo.bar.baz\">http://foo.bar.baz</a></p>\n" },
    .{ "<foo@bar.example.com>", "<p><a href=\"mailto:foo@bar.example.com\">foo@bar.example.com</a></p>\n" },
    .{ "<http://foo.bar/baz bim>", "<p>&lt;http://foo.bar/baz bim&gt;</p>\n" },
    // Backslash escapes and entities
    .{ "\\*not emphasized*\n\\[not a link](/foo)", "<p>*not emphasized*\n[not a link](/foo)</p>\n" },
    .{ "\\\\*emphasis*", "<p>\\<em>emphasis</em></p>\n" },
    .{ "\\a\\b", "<p>\\a\\b</p>\n" },
    .{ "&amp; &copy; &#35; &#x22; &bogus;", "<p>&amp; \u{a9} # &quot; &amp;bogus;</p>\n" },
    .{ "`&amp;`", "<p><code>&amp;amp;</code></p>\n" },
    .{ "a < b > c & d", "<p>a &lt; b &gt; c &amp; d</p>\n" },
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
};

test "the parse matches CommonMark and GFM for each supported construct" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var failed: usize = 0;
    for (conformance) |case| {
        const html = try toHtml(arena, (try parse(arena, case[0], .{})).blocks);
        const plain = try parse(arena, case[0], .{ .sources = false });
        try testing.expectEqualStrings(html, try toHtml(arena, plain.blocks));
        try testing.expectEqual(0, plain.nodes.len);
        if (!std.mem.eql(u8, case[1], html)) {
            failed += 1;
            std.debug.print("\n--- markdown:\n{s}\n--- expected:\n{s}--- got:\n{s}", .{ case[0], case[1], html });
        }
    }
    try testing.expectEqual(0, failed);
}

test "text without markup is one paragraph of the same words" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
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
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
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
    /// `[text][label]` and `[label]: url`.
    reference_link,
    /// HTML written inline or as a block shows as text.
    raw_html,
    /// Only common named entities are known; the full list has over 2000.
    entity,
    image,
    /// A tab right after the marker of a list item or a quote.
    tab_after_marker,
    /// A lazy line in a quote that looks like the underline of a heading.
    lazy_setext_line,
};

/// Sections of the spec for constructs that the parser does not have.
const missing_sections = [_]struct { []const u8, Missing }{
    .{ "HTML blocks", .raw_html },
    .{ "Raw HTML", .raw_html },
    .{ "Link reference definitions", .reference_link },
    .{ "Images", .image },
};

/// Examples in the other sections that need one of those constructs.
const missing_examples = [_]struct { why: Missing, examples: []const u32 }{
    .{ .why = .reference_link, .examples = &.{
        23,  33,  317, 527, 528, 529, 530, 531, 532, 533, 534, 535, 536, 537, 538, 539, 540, 541,
        542, 543, 544, 545, 549, 550, 553, 554, 555, 556, 557, 558, 559, 560, 561, 562, 563, 564,
        565, 566, 567, 568, 569, 570, 571,
    } },
    .{ .why = .raw_html, .examples = &.{
        21, 308, 309, 344, 475, 476, 477, 491, 494, 524, 642, 643,
    } },
    .{ .why = .entity, .examples = &.{
        25, 31, 32, 34, 503,
    } },
    .{ .why = .image, .examples = &.{
        517, 520,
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
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const Example = struct { markdown: []const u8, html: []const u8, example: u32, section: []const u8 };
    const examples = try std.json.parseFromSliceLeaky(
        []const Example,
        arena,
        @embedFile("testdata/commonmark/spec.json"),
        .{ .ignore_unknown_fields = true },
    );

    var passed: usize = 0;
    var wrong: usize = 0;
    next: for (examples) |example| {
        for (missing_sections) |section| {
            if (std.mem.eql(u8, section[0], example.section)) continue :next;
        }
        const html = try toHtml(arena, (try parse(arena, example.markdown, .{})).blocks);
        const matches = std.mem.eql(u8, html, example.html);
        const why = missing(example.example);
        if (matches and why != null) {
            // The list says what does not pass, and nothing else.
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
    // Of 652 examples, 113 are in the missing sections and 65 are listed.
    try testing.expectEqual(474, passed);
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
            .link => |link| try self.checkInlines(link.content),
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
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const Example = struct { markdown: []const u8, example: u32 };
    const examples = try std.json.parseFromSliceLeaky(
        []const Example,
        arena,
        @embedFile("testdata/commonmark/spec.json"),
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
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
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
