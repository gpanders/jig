//! Draws Markdown blocks in the terminal with the styles of a theme.

const std = @import("std");
const vaxis = @import("vaxis");

const vxfw = vaxis.vxfw;
const Allocator = std.mem.Allocator;

const CountingAllocator = @import("../../base/CountingAllocator.zig");
const helpers = @import("../../testing.zig");
const markdown = @import("../text/markdown.zig");
const source = @import("../text/source.zig");
const syntax = @import("../text/syntax.zig");
const Block = markdown.Block;
const Inline = markdown.Inline;
const Theme = @import("theme.zig").Theme;
const themes = @import("theme.zig");
const view_text = @import("text.zig");
const merge = @import("theme.zig").merge;
const Memo = @import("Memo.zig");

const testing = std.testing;
const cellAt = @import("testing.zig").cellAt;

/// Renders `text` blocks separated by blank rows with plain-text style `base`.
/// When `sources` is true, selections can copy the Markdown source.
pub fn widget(
    arena: Allocator,
    text: []const u8,
    theme: *const Theme,
    languages: ?*syntax.Languages,
    base: vaxis.Style,
    breaks: Breaks,
    sources: bool,
) Allocator.Error!vxfw.Widget {
    const document = try markdown.parse(arena, text, .{ .sources = sources });
    var ctx: Context = .{ .theme = theme, .languages = languages, .base = base, .breaks = breaks };
    if (sources) {
        const origin = try arena.create(source.Origin);
        origin.* = .{ .text = text, .nodes = document.nodes };
        ctx.origin = origin;
    }
    return column(arena, document.blocks, ctx, true);
}

/// Renders `text` blocks like `widget` without source mapping. Finished blocks
/// are memoized in `scope` starting on their second layout.
pub fn memoized(
    arena: Allocator,
    scope: Memo.Scope,
    text: []const u8,
    theme: *const Theme,
    languages: ?*syntax.Languages,
    base: vaxis.Style,
    breaks: Breaks,
) Allocator.Error!vxfw.Widget {
    const blocks = try scope.parse.blocks(arena, text);
    const ctx: Context = .{ .theme = theme, .languages = languages, .base = base, .breaks = breaks };
    var children: std.ArrayList(vxfw.Widget) = .empty;
    for (blocks, 0..) |block, index| {
        if (index > 0) try children.append(arena, blank());
        if (index < scope.parse.known) {
            const kept = try arena.create(MemoBlock);
            kept.* = .{
                .memo = scope.memo,
                .id = .{ .item = scope.id.item, .part = @intCast(index + 1) },
                .parse = scope.parse.number,
                .block = block,
                .ctx = ctx,
            };
            try children.append(arena, kept.widget());
        } else {
            try children.append(arena, try blockWidget(arena, block, ctx));
        }
    }
    const out = try arena.create(view_text.Column);
    out.* = .{ .children = children.items };
    return out.widget();
}

/// A block whose surface is memoized.
const MemoBlock = struct {
    memo: *Memo,
    id: Memo.Id,
    /// The parse that the block came from.
    parse: u32,
    block: Block,
    ctx: Context,

    fn widget(self: *const MemoBlock) vxfw.Widget {
        return .{ .userdata = @constCast(self), .drawFn = typeErasedDrawFn };
    }

    fn typeErasedDrawFn(ptr: *anyopaque, ctx: vxfw.DrawContext) Allocator.Error!vxfw.Surface {
        const self: *const MemoBlock = @ptrCast(@alignCast(ptr));
        const width = ctx.max.width orelse ctx.min.width;
        const key: Memo.Key = .{
            .width = width,
            .width_method = self.memo.width_method,
            .max_height = ctx.max.height,
            .parse = self.parse,
        };
        return self.memo.memoize(self.id, key, ctx, width, self);
    }

    pub fn layout(
        self: *const MemoBlock,
        ctx: vxfw.DrawContext,
        _: u16,
        _: Memo.Scope,
    ) Allocator.Error!vxfw.Surface {
        return (try blockWidget(ctx.arena, self.block, self.ctx)).draw(ctx);
    }
};

/// How a soft break, a single newline in a paragraph, shows.
pub const Breaks = enum {
    /// As a space, so the paragraph wraps at the width.
    join,
    /// As a line break, as the text was typed.
    keep,
};

const Context = struct {
    theme: *const Theme,
    languages: ?*syntax.Languages = null,
    base: vaxis.Style,
    breaks: Breaks = .join,
    /// How many lists hold this one.
    depth: usize = 0,
    /// Source origin for copying rendered Markdown.
    origin: ?*const source.Origin = null,
};

/// Segments paired with their byte-level source pieces.
const Runs = struct {
    segments: std.ArrayList(vaxis.Segment) = .empty,
    pieces: std.ArrayList(source.Piece) = .empty,
    len: u32 = 0,

    fn append(
        self: *Runs,
        arena: Allocator,
        segment: vaxis.Segment,
        pieces: []const source.Piece,
        ctx: Context,
    ) Allocator.Error!void {
        try self.segments.append(arena, segment);
        if (ctx.origin != null) {
            for (pieces) |piece| {
                var moved = piece;
                moved.at += self.len;
                try self.pieces.append(arena, moved);
            }
        }
        self.len += @intCast(segment.text.len);
    }
};

fn textWidget(
    arena: Allocator,
    segments: []const vaxis.Segment,
    pieces: []const source.Piece,
    softwrap: bool,
    ctx: Context,
) Allocator.Error!vxfw.Widget {
    const origin = ctx.origin orelse return view_text.text(arena, segments, .{}, softwrap);
    return view_text.renderedText(arena, segments, .{}, softwrap, .{ .origin = origin, .pieces = pieces });
}

fn shown(
    arena: Allocator,
    text: source.Text,
    style: vaxis.Style,
    softwrap: bool,
    ctx: Context,
) Allocator.Error!vxfw.Widget {
    return textWidget(
        arena,
        try arena.dupe(vaxis.Segment, &.{.{ .text = text.text, .style = style }}),
        text.pieces,
        softwrap,
        ctx,
    );
}

fn shownCode(
    arena: Allocator,
    text: source.Text,
    info: []const u8,
    base: vaxis.Style,
    ctx: Context,
) Allocator.Error!vxfw.Widget {
    const langs = ctx.languages orelse return shown(arena, text, base, true, ctx);
    if (info.len == 0 or text.text.len == 0) return shown(arena, text, base, true, ctx);
    const ranges = langs.highlight(arena, info, text.text) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.InvalidQuery, error.ParserLanguage => return shown(arena, text, base, true, ctx),
    };
    if (ranges.len == 0) return shown(arena, text, base, true, ctx);

    var segments: std.ArrayList(vaxis.Segment) = .empty;
    var cursor: usize = 0;
    for (ranges) |r| {
        if (r.start > cursor) {
            try segments.append(arena, .{ .text = text.text[cursor..r.start], .style = base });
        }
        try segments.append(arena, .{
            .text = text.text[r.start..r.end],
            .style = merge(base, ctx.theme.syntaxStyle(r.kind)),
        });
        cursor = r.end;
    }
    if (cursor < text.text.len) {
        try segments.append(arena, .{ .text = text.text[cursor..], .style = base });
    }
    return textWidget(arena, segments.items, text.pieces, true, ctx);
}

fn column(arena: Allocator, blocks: []const Block, ctx: Context, spaced: bool) Allocator.Error!vxfw.Widget {
    var children: std.ArrayList(vxfw.Widget) = .empty;
    for (blocks, 0..) |block, index| {
        if (spaced and index > 0) try children.append(arena, blank());
        try children.append(arena, try blockWidget(arena, block, ctx));
    }
    const out = try arena.create(view_text.Column);
    out.* = .{ .children = children.items };
    return out.widget();
}

const Spacer = struct {
    var instance: u8 = 0;

    fn widget() vxfw.Widget {
        return .{ .userdata = &instance, .drawFn = draw };
    }

    fn draw(_: *anyopaque, ctx: vxfw.DrawContext) Allocator.Error!vxfw.Surface {
        return .{
            .size = .{
                .width = ctx.max.width orelse ctx.min.width,
                .height = @min(1, ctx.max.height orelse 1),
            },
            .widget = Spacer.widget(),
            .buffer = &.{},
            .children = &.{},
        };
    }
};

fn blank() vxfw.Widget {
    return Spacer.widget();
}

fn blockWidget(arena: Allocator, block: Block, ctx: Context) Allocator.Error!vxfw.Widget {
    const theme = ctx.theme;
    switch (block) {
        .paragraph => |content| return inlineText(arena, content, ctx.base, ctx),
        .heading => |heading| {
            const style = if (heading.level <= 2)
                merge(ctx.base, theme.heading)
            else
                merge(ctx.base, theme.strong);
            return inlineText(arena, heading.content, style, ctx);
        },
        .code => |code| {
            const end = std.mem.trimEnd(u8, code.text.text, "\n").len;
            const text: source.Text = if (end == 0) .{
                .text = " ",
                .pieces = &.{},
            } else try code.text.slice(arena, 0, end);
            const body = try shownCode(arena, text, code.info.text, merge(ctx.base, theme.code_block), ctx);
            const indented = try arena.create(vxfw.Padding);
            indented.* = .{ .child = body, .padding = .{ .left = 2 } };
            if (code.info.text.len == 0) return indented.widget();
            const label = try shown(arena, code.info, theme.decoration, false, ctx);
            const both = try arena.create(view_text.Column);
            both.* = .{ .children = try arena.dupe(vxfw.Widget, &.{ label, indented.widget() }) };
            return both.widget();
        },
        .quote => |inner| {
            const gutter = try arena.create(view_text.Prefixed);
            gutter.* = .{
                .prefix = "\u{2502} ",
                .style = theme.decoration,
                .child = try column(arena, inner, ctx, true),
            };
            return gutter.widget();
        },
        .list => |list| {
            const bullets = [_][]const u8{ "\u{2022} ", "\u{25e6} ", "\u{25aa} " };
            const last = list.start + @as(u32, @intCast(list.items.len)) -| 1;
            const number_width = std.fmt.count("{d}", .{last});
            var inner = ctx;
            inner.depth += 1;
            var items: std.ArrayList(vxfw.Widget) = .empty;
            for (list.items, 0..) |item, index| {
                if (!list.tight and index > 0) try items.append(arena, blank());
                const marker = if (list.ordered)
                    try arena.print("{d: >[1]}. ", .{ list.start + index, number_width })
                else
                    bullets[ctx.depth % bullets.len];
                const content = if (item.len == 0) blank() else try column(arena, item, inner, !list.tight);
                const prefixed = try arena.create(view_text.Prefixed);
                prefixed.* = .{ .prefix = marker, .repeat = false, .style = theme.decoration, .child = content };
                try items.append(arena, prefixed.widget());
            }
            const out = try arena.create(view_text.Column);
            out.* = .{ .children = items.items };
            return out.widget();
        },
        .rule => {
            const rule = try arena.create(Rule);
            rule.* = .{ .style = theme.decoration };
            return rule.widget();
        },
        .table => |table| {
            const drawn = try arena.create(Table);
            drawn.* = .{ .table = table, .ctx = ctx };
            return drawn.widget();
        },
    }
}

fn inlineText(arena: Allocator, content: []const Inline, style: vaxis.Style, ctx: Context) Allocator.Error!vxfw.Widget {
    var runs: Runs = .{};
    try appendInlines(arena, &runs, content, style, .{}, ctx);
    if (runs.segments.items.len == 0) try runs.segments.append(arena, .{ .text = " " });
    return textWidget(arena, runs.segments.items, runs.pieces.items, true, ctx);
}

/// The segments of `content` in `style`.
fn appendInlines(
    arena: Allocator,
    runs: *Runs,
    content: []const Inline,
    style: vaxis.Style,
    link: vaxis.Cell.Hyperlink,
    ctx: Context,
) Allocator.Error!void {
    const theme = ctx.theme;
    for (content) |piece| switch (piece) {
        .text => |text| try runs.append(arena, .{ .text = text.text, .style = style, .link = link }, text.pieces, ctx),
        .code => |code| try runs.append(
            arena,
            .{ .text = code.text, .style = merge(style, theme.code), .link = link },
            code.pieces,
            ctx,
        ),
        .emphasis => |inner| try appendInlines(arena, runs, inner, merge(style, theme.emphasis), link, ctx),
        .strong => |inner| try appendInlines(arena, runs, inner, merge(style, theme.strong), link, ctx),
        .strike => |inner| try appendInlines(arena, runs, inner, merge(style, theme.strike), link, ctx),
        .link => |target| try appendInlines(
            arena,
            runs,
            target.content,
            merge(style, theme.link),
            .{ .uri = target.url },
            ctx,
        ),
        .soft_break => |span| try runs.append(
            arena,
            .{ .text = if (ctx.breaks == .keep) "\n" else " ", .style = style },
            &.{.{ .at = 0, .len = 1, .src = span }},
            ctx,
        ),
        .hard_break => |span| try runs.append(
            arena,
            .{ .text = "\n", .style = style },
            &.{.{ .at = 0, .len = 1, .src = span }},
            ctx,
        ),
    };
}

/// A line across the width.
const Rule = struct {
    style: vaxis.Style,

    fn widget(self: *const Rule) vxfw.Widget {
        return .{ .userdata = @constCast(self), .drawFn = typeErasedDrawFn };
    }

    fn typeErasedDrawFn(ptr: *anyopaque, ctx: vxfw.DrawContext) Allocator.Error!vxfw.Surface {
        const self: *const Rule = @ptrCast(@alignCast(ptr));
        const width = ctx.max.width orelse return vxfw.Surface.empty(self.widget());
        const surface = try vxfw.Surface.init(ctx.arena, self.widget(), .{ .width = width, .height = 1 });
        for (0..width) |col| surface.writeCell(
            @intCast(col),
            0,
            .{ .char = .{ .grapheme = "\u{2500}", .width = 1 }, .style = self.style },
        );
        return surface;
    }
};

/// A table in columns when it fits the width, else each row as lines of
/// "head: cell".
const Table = struct {
    table: Block.Table,
    ctx: Context,

    fn widget(self: *const Table) vxfw.Widget {
        return .{ .userdata = @constCast(self), .drawFn = typeErasedDrawFn };
    }

    fn typeErasedDrawFn(ptr: *anyopaque, ctx: vxfw.DrawContext) Allocator.Error!vxfw.Surface {
        const self: *const Table = @ptrCast(@alignCast(ptr));
        return self.draw(ctx);
    }

    fn cellRuns(self: *const Table, arena: Allocator, cell: []const Inline, style: vaxis.Style) Allocator.Error!Runs {
        var runs: Runs = .{};
        try appendInlines(arena, &runs, cell, style, .{}, self.ctx);
        // A cell stays on one line.
        for (runs.segments.items) |*segment| {
            if (std.mem.eql(u8, segment.text, "\n")) segment.text = " ";
        }
        return runs;
    }

    fn widthOf(ctx: vxfw.DrawContext, segments: []const vaxis.Segment) usize {
        var width: usize = 0;
        for (segments) |segment| width += ctx.stringWidth(segment.text);
        return width;
    }

    fn draw(self: *const Table, ctx: vxfw.DrawContext) Allocator.Error!vxfw.Surface {
        const width = ctx.max.width orelse return vxfw.Surface.empty(self.widget());
        const arena = ctx.arena;
        const base = self.ctx.base;
        const table = self.table;
        const columns = table.aligns.len;

        const rows = try arena.alloc([]Runs, table.rows.len + 1);
        rows[0] = try arena.alloc(Runs, columns);
        const head_style = merge(base, self.ctx.theme.strong);
        for (rows[0], table.head) |*cell, head| cell.* = try self.cellRuns(arena, head, head_style);
        for (rows[1..], table.rows) |*row, cells| {
            row.* = try arena.alloc(Runs, columns);
            for (row.*, cells) |*cell, content| cell.* = try self.cellRuns(arena, content, base);
        }
        const widths = try arena.alloc(usize, columns);
        @memset(widths, 0);
        for (rows) |row| for (row, widths) |cell, *most| {
            most.* = @max(most.*, widthOf(ctx, cell.segments.items));
        };
        var total: usize = 3 * (columns -| 1);
        for (widths) |column_width| total += column_width;

        if (total <= width) return (try self.inColumns(ctx, rows, widths)).draw(ctx);
        return (try self.byRow(arena, rows)).draw(ctx);
    }

    /// One row of cells for each row of the table, each cell its own region.
    fn inColumns(
        self: *const Table,
        ctx: vxfw.DrawContext,
        rows: []const []const Runs,
        widths: []const usize,
    ) Allocator.Error!vxfw.Widget {
        const arena = ctx.arena;
        const decoration = self.ctx.theme.decoration;
        const separator = try arena.dupe(vaxis.Segment, &.{.{ .text = " \u{2502} ", .style = decoration }});
        var children: std.ArrayList(vxfw.Widget) = .empty;
        for (rows, 0..) |row, index| {
            var placed: std.ArrayList(Placed) = .empty;
            var col: usize = 0;
            for (row, widths, self.table.aligns, 0..) |cell, column_width, alignment, at| {
                if (at > 0) {
                    try placed.append(arena, .{ .col = col, .width = 3, .child = try plain(arena, separator) });
                    col += 3;
                }
                const cell_width = widthOf(ctx, cell.segments.items);
                const pad = column_width - cell_width;
                const left = switch (alignment) {
                    .right => pad,
                    .center => pad / 2,
                    else => 0,
                };
                if (cell_width > 0) try placed.append(
                    arena,
                    .{
                        .col = col + left,
                        .width = cell_width,
                        .child = try textWidget(arena, cell.segments.items, cell.pieces.items, false, self.ctx),
                    },
                );
                col += column_width;
            }
            try children.append(arena, try cellRow(arena, placed.items));
            if (index == 0) {
                var rule: std.ArrayList(vaxis.Segment) = .empty;
                for (widths, 0..) |column_width, at| {
                    if (at > 0) try rule.append(arena, .{ .text = "\u{2500}\u{253c}\u{2500}", .style = decoration });
                    try rule.append(
                        arena,
                        .{ .text = try repeat(arena, "\u{2500}", column_width), .style = decoration },
                    );
                }
                try children.append(arena, try plain(arena, rule.items));
            }
        }
        const out = try arena.create(view_text.Column);
        out.* = .{ .children = children.items };
        return out.widget();
    }

    /// Each row of the table as lines of "head: cell", a blank row apart.
    /// The cell wraps after its head.
    fn byRow(self: *const Table, arena: Allocator, rows: []const []const Runs) Allocator.Error!vxfw.Widget {
        var children: std.ArrayList(vxfw.Widget) = .empty;
        for (rows[1..], 0..) |row, index| {
            if (index > 0) try children.append(arena, blank());
            for (row, rows[0]) |cell, head| {
                const head_segments = head.segments.items;
                const prefix = try arena.alloc(vaxis.Segment, head_segments.len + 1);
                @memcpy(prefix[0..head_segments.len], head_segments);
                prefix[head_segments.len] = .{ .text = ": ", .style = self.ctx.theme.decoration };
                const hanging = try arena.create(view_text.Hanging);
                hanging.* = .{
                    .prefix = prefix,
                    .child = try textWidget(arena, cell.segments.items, cell.pieces.items, true, self.ctx),
                };
                try children.append(arena, hanging.widget());
            }
        }
        const out = try arena.create(view_text.Column);
        out.* = .{ .children = children.items };
        return out.widget();
    }
};

/// Styled text on one row that is never copied.
fn plain(arena: Allocator, segments: []const vaxis.Segment) Allocator.Error!vxfw.Widget {
    const rich = try arena.create(vxfw.RichText);
    rich.* = .{ .text = segments, .softwrap = false, .overflow = .clip, .width_basis = .parent };
    return rich.widget();
}

const Placed = struct {
    col: usize,
    width: usize,
    child: vxfw.Widget,
};

/// A row of children, each at its own column.
const CellRow = struct {
    cells: []const Placed,

    fn widget(self: *const CellRow) vxfw.Widget {
        return .{ .userdata = @constCast(self), .drawFn = typeErasedDrawFn };
    }

    fn typeErasedDrawFn(ptr: *anyopaque, ctx: vxfw.DrawContext) Allocator.Error!vxfw.Surface {
        const self: *const CellRow = @ptrCast(@alignCast(ptr));
        const width = ctx.max.width orelse return vxfw.Surface.empty(self.widget());
        const children = try ctx.arena.alloc(vxfw.SubSurface, self.cells.len);
        for (children, self.cells) |*child, cell| {
            const cell_width: u16 = @intCast(@min(cell.width, width -| @min(cell.col, width)));
            child.* = .{
                .origin = .{ .row = 0, .col = @intCast(@min(cell.col, width)) },
                .surface = try cell.child.draw(
                    ctx.withConstraints(.{ .width = cell_width, .height = 1 }, .{ .width = cell_width, .height = 1 }),
                ),
            };
        }
        return .{
            .size = .{ .width = width, .height = 1 },
            .widget = self.widget(),
            .buffer = &.{},
            .children = children,
        };
    }
};

fn cellRow(arena: Allocator, cells: []const Placed) Allocator.Error!vxfw.Widget {
    const out = try arena.create(CellRow);
    out.* = .{ .cells = cells };
    return out.widget();
}

fn repeat(arena: Allocator, text: []const u8, count: usize) Allocator.Error![]const u8 {
    if (text.len == 0 or count == 0) return "";
    const out = try arena.alloc(u8, text.len * count);
    var offset: usize = 0;
    for (0..count) |_| {
        @memcpy(out[offset..][0..text.len], text);
        offset += text.len;
    }
    return out;
}

/// Incrementally parses a growing reply, caching finished blocks and reparsing
/// only the trailing block.
pub const Parse = struct {
    arena: std.heap.ArenaAllocator,
    /// Names this parse of the text: no other parse has the same number.
    number: u32,
    /// A copy of the text that the stable blocks came from.
    stable_text: std.ArrayList(u8) = .empty,
    stable: std.ArrayList(Block) = .empty,
    /// How many of the stable blocks came from an earlier call.
    known: usize = 0,

    /// The number of the last parse that started.
    var last: std.atomic.Value(u32) = .init(0);

    pub fn init(gpa: Allocator) Parse {
        return .{ .arena = .init(gpa), .number = next() };
    }

    fn next() u32 {
        return last.fetchAdd(1, .monotonic) +% 1;
    }

    pub fn deinit(self: *Parse) void {
        self.arena.deinit();
        self.* = undefined;
    }

    /// The blocks of `text`. The blocks of its last part go to `frame`.
    pub fn blocks(self: *Parse, frame: Allocator, text: []const u8) Allocator.Error![]const Block {
        const kept = self.stable_text.items.len;
        if (kept > text.len or !std.mem.eql(u8, self.stable_text.items, text[0..kept])) {
            // Another text: start again.
            _ = self.arena.reset(.retain_capacity);
            self.stable_text = .empty;
            self.stable = .empty;
            self.number = next();
        }
        self.known = self.stable.items.len;
        const arena = self.arena.allocator();
        const done = self.stable_text.items.len;
        const rest = text[done..];
        const parsed = try markdown.parse(frame, rest, .{ .sources = false });
        const cut = try stableCut(frame, rest, parsed);
        if (cut > 0) {
            std.debug.assert(cut < rest.len);
            const start = self.stable_text.items.len;
            try self.stable_text.appendSlice(arena, rest[0..cut]);
            // The copy grows, so the new part gets a separate copy that never moves.
            const part = try arena.dupe(u8, self.stable_text.items[start..]);
            try self.stable.appendSlice(arena, (try markdown.parse(arena, part, .{ .sources = false })).blocks);
            const tail = try markdown.parse(frame, rest[cut..], .{ .sources = false });
            return std.mem.concat(frame, Block, &.{ self.stable.items, tail.blocks });
        }
        return std.mem.concat(frame, Block, &.{ self.stable.items, parsed.blocks });
    }
};

/// Offset in `rest` where finished blocks end. Blocks before this point cannot
/// change as more bytes stream in.
fn stableCut(frame: Allocator, rest: []const u8, parsed: markdown.Document) Allocator.Error!usize {
    if (parsed.starts.len <= 1) return 0;
    const complete = if (std.mem.findScalarLast(u8, rest, '\n')) |nl| nl + 1 else 0;
    if (complete == 0) return 0;
    if (complete == rest.len) return parsed.starts[parsed.starts.len - 1];
    const last = parsed.starts[parsed.starts.len - 1];
    // An incomplete line after a blank line closes any block before it except
    // a list, which the line could still continue once more bytes arrive.
    if (last == complete and endsWithBlankLine(rest[0..complete]) and parsed.blocks[parsed.blocks.len - 2] != .list) {
        return last;
    }
    if (parsed.starts[1] >= complete) return 0;
    const finished = try markdown.parse(frame, rest[0..complete], .{ .sources = false });
    return if (finished.starts.len > 1) finished.starts[finished.starts.len - 1] else 0;
}

fn endsWithBlankLine(text: []const u8) bool {
    std.debug.assert(text.len > 0);
    std.debug.assert(text[text.len - 1] == '\n');
    const body = text[0 .. text.len - 1];
    const line_start = if (std.mem.findScalarLast(u8, body, '\n')) |nl| nl + 1 else 0;
    return std.mem.findNone(u8, body[line_start..], " \t\r") == null;
}

fn testContext(arena: Allocator, width: u16) vxfw.DrawContext {
    return .{ .arena = arena, .min = .{}, .max = .{ .width = width, .height = null }, .cell_size = .{} };
}

fn rowText(arena: Allocator, surface: vxfw.Surface, row: u16) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var col: u16 = 0;
    while (col < surface.size.width) {
        const cell = cellAt(surface, col, row) orelse {
            try out.append(arena, ' ');
            col += 1;
            continue;
        };
        try out.appendSlice(arena, cell.char.grapheme);
        col += @max(cell.char.width, 1);
    }
    return std.mem.trimEnd(u8, out.items, " ");
}

const default_theme = &themes.default;

fn drawText(arena: Allocator, text: []const u8, width: u16) !vxfw.Surface {
    return (try widget(arena, text, default_theme, null, .{}, .join, false)).draw(testContext(arena, width));
}

test "markup shows as styles, not as its characters" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    vxfw.DrawContext.init(.wcwidth);

    const surface = try drawText(
        arena,
        "# Title\n\nSome **bold**, *it*, `code` and [a link](https://example.com).",
        80,
    );
    try testing.expectEqualStrings("Title", try rowText(arena, surface, 0));
    try testing.expect(cellAt(surface, 0, 0).?.style.bold);
    try testing.expectEqual(default_theme.heading.fg, cellAt(surface, 0, 0).?.style.fg);
    try testing.expectEqualStrings("", try rowText(arena, surface, 1));
    try testing.expectEqualStrings("Some bold, it, code and a link.", try rowText(arena, surface, 2));
    try testing.expect(cellAt(surface, 5, 2).?.style.bold);
    try testing.expect(cellAt(surface, 11, 2).?.style.italic);
    try testing.expectEqual(default_theme.code.fg, cellAt(surface, 15, 2).?.style.fg);
    const link = cellAt(surface, 26, 2).?;
    try testing.expectEqualStrings("https://example.com", link.link.uri);
    try testing.expectEqual(vaxis.Style.Underline.single, link.style.ul_style);

    // Subheadings and table headers use theme.strong rather than hardcoded bold.
    var custom = themes.default;
    const strong_fg: vaxis.Color = .{ .rgb = .{ 0xec, 0xef, 0xf4 } };
    custom.strong = .{ .fg = strong_fg, .italic = true };
    const sub = try (try widget(arena, "### Sub\n\n| Col |\n| --- |\n| val |", &custom, null, .{}, .join, false)).draw(
        .{ .arena = arena, .min = .{}, .max = .{ .width = 40, .height = null }, .cell_size = .{} },
    );
    try testing.expectEqual(strong_fg, cellAt(sub, 0, 0).?.style.fg);
    try testing.expect(cellAt(sub, 0, 0).?.style.italic);
    try testing.expect(!cellAt(sub, 0, 0).?.style.bold);
    try testing.expectEqual(strong_fg, cellAt(sub, 0, 2).?.style.fg);
    try testing.expect(cellAt(sub, 0, 2).?.style.italic);
}

test "paragraph wraps at width while soft breaks join lines" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    vxfw.DrawContext.init(.wcwidth);

    const surface = try drawText(arena, "one two\nthree", 40);
    try testing.expectEqualStrings("one two three", try rowText(arena, surface, 0));
    const narrow = try drawText(arena, "one two three", 8);
    try testing.expectEqualStrings("one two", try rowText(arena, narrow, 0));
    try testing.expectEqualStrings("three", try rowText(arena, narrow, 1));
}

test "lists hang wrapped lines under text and nest" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    vxfw.DrawContext.init(.wcwidth);

    const surface = try drawText(arena, "- first item wraps\n- second\n  - inner", 12);
    try testing.expectEqualStrings("\u{2022} first item", try rowText(arena, surface, 0));
    try testing.expectEqualStrings("  wraps", try rowText(arena, surface, 1));
    try testing.expectEqualStrings("\u{2022} second", try rowText(arena, surface, 2));
    try testing.expectEqualStrings("  \u{25e6} inner", try rowText(arena, surface, 3));

    const ordered = try drawText(arena, "9. nine\n10. ten", 20);
    try testing.expectEqualStrings(" 9. nine", try rowText(arena, ordered, 0));
    try testing.expectEqualStrings("10. ten", try rowText(arena, ordered, 1));
}

test "code blocks preserve lines with language while quotes get a gutter" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    vxfw.DrawContext.init(.wcwidth);

    const surface = try drawText(arena, "```zig\nconst a = 1;\n  b();\n```\n\n> quoted\n\n---", 30);
    try testing.expectEqualStrings("zig", try rowText(arena, surface, 0));
    try testing.expect(cellAt(surface, 0, 0).?.style.dim);
    try testing.expectEqualStrings("  const a = 1;", try rowText(arena, surface, 1));
    try testing.expectEqualStrings("    b();", try rowText(arena, surface, 2));
    try testing.expectEqualStrings("\u{2502} quoted", try rowText(arena, surface, 4));
    try testing.expectEqualStrings("\u{2500}", cellAt(surface, 0, 6).?.char.grapheme);
    try testing.expectEqualStrings("\u{2500}", cellAt(surface, 29, 6).?.char.grapheme);
}

test "table renders in columns when wide enough or row by row when narrow" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    vxfw.DrawContext.init(.wcwidth);

    const text = "| name | size |\n| --- | ---: |\n| a.zig | 12 |\n| b | 3 |";
    const wide = try drawText(arena, text, 40);
    try testing.expectEqualStrings("name  \u{2502} size", try rowText(arena, wide, 0));
    try testing.expect(cellAt(wide, 0, 0).?.style.bold);
    try testing.expectEqualStrings(
        "\u{2500}\u{2500}\u{2500}\u{2500}\u{2500}\u{2500}\u{253c}\u{2500}\u{2500}\u{2500}\u{2500}\u{2500}",
        try rowText(arena, wide, 1),
    );
    try testing.expectEqualStrings("a.zig \u{2502}   12", try rowText(arena, wide, 2));
    try testing.expectEqualStrings("b     \u{2502}    3", try rowText(arena, wide, 3));

    const narrow = try drawText(arena, text, 11);
    try testing.expectEqualStrings("name: a.zig", try rowText(arena, narrow, 0));
    try testing.expectEqualStrings("size: 12", try rowText(arena, narrow, 1));
    try testing.expectEqualStrings("", try rowText(arena, narrow, 2));
    try testing.expectEqualStrings("name: b", try rowText(arena, narrow, 3));
}

test "a growing reply parses its finished blocks once and its last block each time" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var parse: Parse = .init(testing.allocator);
    defer parse.deinit();
    var text: std.ArrayList(u8) = .empty;
    try text.appendSlice(arena, "# One\n\npara");
    const first = try parse.blocks(arena, text.items);
    try testing.expectEqual(2, first.len);
    try testing.expectEqualStrings("# One\n\n", parse.stable_text.items);

    // The text moves when it grows; the finished blocks do not need it.
    var moved: std.ArrayList(u8) = .empty;
    try moved.appendSlice(arena, text.items);
    try moved.appendSlice(arena, "graph\n\n- item\n");
    @memset(text.items, 'x');
    const second = try parse.blocks(arena, moved.items);
    try testing.expectEqual(3, second.len);
    try testing.expectEqualStrings("# One\n\nparagraph\n\n", parse.stable_text.items);
    try testing.expectEqualStrings("One", second[0].heading.content[0].text.text);
    try testing.expectEqualStrings("paragraph", second[1].paragraph[0].text.text);
    try testing.expectEqualStrings(try toHtmlOf(arena, moved.items), try markdown.toHtml(arena, second));

    // Another text starts again.
    const other = try parse.blocks(arena, "plain");
    try testing.expectEqual(1, other.len);
    try testing.expectEqualStrings("plain", other[0].paragraph[0].text.text);
}

test "parsing a reply of 2000 lines holds at most 3 MB" {
    var counting = CountingAllocator.init(testing.allocator);

    var reply: std.ArrayList(u8) = .empty;
    defer reply.deinit(testing.allocator);
    for (0..250) |_| try reply.appendSlice(testing.allocator,
        \\# A heading
        \\
        \\A paragraph with `code` and a [link](https://example.com).
        \\
        \\- a list item
        \\- another item
        \\
        \\```zig
        \\const value = 1;
        \\```
        \\
    );

    var arena_state: std.heap.ArenaAllocator = .init(counting.allocator());
    defer arena_state.deinit();
    const document = try markdown.parse(arena_state.allocator(), reply.items, .{});
    try testing.expect(document.blocks.len >= 1000);
    try testing.expect(counting.counts().peak <= 3 << 20);
}

test "a streamed reply parses to the same blocks as all of it" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const reply =
        \\# Title
        \\
        \\**Tests:** some *text* that
        \\goes on.
        \\
        \\```zig
        \\const a = 1;
        \\
        \\const b = 2;
        \\```
        \\
        \\- one
        \\- two
        \\
        \\  more of two
        \\
        \\| a | b |
        \\| - | - |
        \\| 1 | 2 |
        \\foo | bar
        \\
        \\foo
        \\| a | b |
        \\| -x
        \\
        \\foo
        \\***x
        \\
        \\1. first
        \\   - sub
        \\
        \\2. second
        \\
        \\- x
        \\
        \\* y
        \\
        \\> quoted
        \\-x
    ++ "\n\n\tcode\n\nlast line";
    const Example = struct { markdown: []const u8 };
    const examples = try std.json.parseFromSliceLeaky(
        []const Example,
        arena,
        @embedFile("../testdata/commonmark/spec.json"),
        .{ .ignore_unknown_fields = true },
    );
    const texts = try arena.alloc([]const u8, examples.len + 1);
    texts[0] = reply;
    for (examples, texts[1..]) |example, *text| text.* = example.markdown;
    var frame_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer frame_state.deinit();
    for (texts) |text| {
        var parse: Parse = .init(testing.allocator);
        defer parse.deinit();
        for (0..text.len + 1) |end| {
            _ = frame_state.reset(.retain_capacity);
            const frame = frame_state.allocator();
            const prefix = text[0..end];
            errdefer std.debug.print("at {d}, stable {d}:\n{s}\n", .{ end, parse.stable_text.items.len, prefix });
            try testing.expectEqualStrings(
                try toHtmlOf(frame, prefix),
                try markdown.toHtml(frame, try parse.blocks(frame, prefix)),
            );
        }
    }
}

test "a streamed reply finishes each block once the next one starts" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var parse: Parse = .init(testing.allocator);
    defer parse.deinit();

    _ = try parse.blocks(arena, "**A** one\n\n**B**");
    try testing.expectEqual(1, parse.stable.items.len);
    _ = try parse.blocks(arena, "**A** one\n\n**B** two\n\n* c\n\n");
    try testing.expectEqual(2, parse.stable.items.len);
    // The list goes on, so it is not finished.
    _ = try parse.blocks(arena, "**A** one\n\n**B** two\n\n* c\n\n* d\n");
    try testing.expectEqual(2, parse.stable.items.len);
    // An incomplete line after a list could still continue it.
    _ = try parse.blocks(arena, "**A** one\n\n**B** two\n\n* c\n\n* d\n\ne");
    try testing.expectEqual(2, parse.stable.items.len);
    _ = try parse.blocks(arena, "**A** one\n\n**B** two\n\n* c\n\n* d\n\ne\n");
    try testing.expectEqual(3, parse.stable.items.len);
    try testing.expect(!parse.stable.items[2].list.tight);
}

fn toHtmlOf(arena: Allocator, text: []const u8) ![]const u8 {
    return markdown.toHtml(arena, (try markdown.parse(arena, text, .{})).blocks);
}

test "fenced lua block highlights keywords and unknown info string stays plain" {
    var languages = try syntax.Languages.init(testing.allocator, testing.io, &.{helpers.grammars_dir});
    defer languages.deinit();

    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    vxfw.DrawContext.init(.wcwidth);

    const lua_md = "```lua\nlocal x = 1\n```";
    const lua_surface = try (try widget(arena, lua_md, default_theme, &languages, .{}, .join, false)).draw(
        testContext(arena, 40),
    );
    // Row 0 is the "lua" info label; row 1 is "  local x = 1" (indented by 2).
    const kw_cell = cellAt(lua_surface, 2, 1).?;
    try testing.expectEqualStrings("l", kw_cell.char.grapheme);
    try testing.expectEqual(default_theme.syntaxStyle(.keyword).fg, kw_cell.style.fg);

    const unknown_md = "```unknownlang\nlocal x = 1\n```";
    const plain_surface = try (try widget(arena, unknown_md, default_theme, &languages, .{}, .join, false)).draw(
        testContext(arena, 40),
    );
    const plain_cell = cellAt(plain_surface, 2, 1).?;
    try testing.expectEqualStrings("l", plain_cell.char.grapheme);
    try testing.expectEqual(default_theme.code_block.fg, plain_cell.style.fg);
}
