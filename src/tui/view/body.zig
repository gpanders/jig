//! Renders MIME-bundled tool bodies (`[]const content.Part`) into styled
//! `content.Block` values for the TUI.

const std = @import("std");
const content = @import("../../protocol/content.zig");
const syntax = @import("../text/syntax.zig");
const helpers = @import("../../testing.zig");

const Allocator = std.mem.Allocator;
const Block = content.Block;
const Span = content.Span;
const Role = content.Role;

/// Styled `Block` plus optional per-run syntax highlight kinds (empty when unhighlighted).
pub const Rendered = struct {
    block: Block = .{},
    tokens: []const ?syntax.Kind = &.{},
    markdown: bool = false,

    pub fn deinit(self: Rendered, gpa: Allocator) void {
        self.block.deinit(gpa);
        if (self.tokens.len > 0) gpa.free(self.tokens);
    }
};

const Out = struct {
    spans: std.ArrayList(Span) = .empty,
    tokens: std.ArrayList(?syntax.Kind) = .empty,
    has_tokens: bool = false,

    fn append(self: *Out, arena: Allocator, span: Span, token: ?syntax.Kind) Allocator.Error!void {
        if (span.text.len == 0) return;
        try self.spans.append(arena, span);
        try self.tokens.append(arena, token);
        if (token != null) self.has_tokens = true;
    }

    fn appendPlain(self: *Out, arena: Allocator, items: []const Span) Allocator.Error!void {
        for (items) |span| try self.append(arena, span, null);
    }

    fn ensureUnusedCapacity(self: *Out, arena: Allocator, count: usize) Allocator.Error!void {
        try self.spans.ensureUnusedCapacity(arena, count);
        try self.tokens.ensureUnusedCapacity(arena, count);
    }

    fn shrink(self: *Out, len: usize) void {
        self.spans.shrinkRetainingCapacity(len);
        self.tokens.shrinkRetainingCapacity(len);
    }
};

/// Renders `body` into one owned `Rendered` block. Returns an empty block when `body`
/// has no displayable content.
pub fn render(gpa: Allocator, languages: ?*syntax.Languages, body: content.Body) Allocator.Error!Rendered {
    if (body.len == 0) return .{};
    if (body.len == 1 and (body[0].title == null or body[0].title.?.len == 0)) {
        if (body[0].bundle.markdown()) |md| {
            if (md.len > 0) {
                return .{
                    .block = try Block.init(gpa, &.{.{ .text = md }}),
                    .markdown = true,
                };
            }
        }
        if (body[0].bundle.entries.len == 1) {
            if (body[0].bundle.plain()) |plain| {
                if (plain.len == 0) return .{};
                return .{ .block = try Block.init(gpa, &.{.{ .text = plain }}) };
            }
        }
    }
    var stack_buf: [4096]u8 = undefined;
    var stack: std.heap.BufferFirstAllocator = .init(&stack_buf, gpa);
    var arena_state: std.heap.ArenaAllocator = .init(stack.allocator());
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var out: Out = .{};
    var wrote_any = false;
    for (body) |part| {
        const start_len = out.spans.items.len;
        if (wrote_any) try out.append(arena, .{ .text = "\n" }, null);
        const after_sep = out.spans.items.len;
        if (part.title) |title| {
            if (title.len > 0) {
                try out.append(arena, .{ .text = title, .style = .{ .role = .muted } }, null);
                try out.append(arena, .{ .text = "\n" }, null);
            }
        }
        try renderBundle(arena, languages, &out, part.bundle);
        if (out.spans.items.len == after_sep) {
            out.shrink(start_len);
        } else {
            wrote_any = true;
        }
    }
    if (out.spans.items.len == 0) return .{};
    const block = try Block.init(gpa, out.spans.items);
    errdefer block.deinit(gpa);
    if (!out.has_tokens) return .{ .block = block };
    std.debug.assert(block.runs.len == out.tokens.items.len);
    const tokens = try gpa.dupe(?syntax.Kind, out.tokens.items);
    return .{ .block = block, .tokens = tokens };
}

fn renderBundle(
    arena: Allocator,
    languages: ?*syntax.Languages,
    out: *Out,
    bundle: content.Bundle,
) Allocator.Error!void {
    if (bundle.code()) |code| return renderCode(arena, languages, out, code);
    if (bundle.diff()) |diff_text| return renderDiff(arena, out, diff_text);
    if (bundle.segments()) |seg| return appendBlock(arena, out, seg);
    if (languages != null) {
        for (bundle.entries) |entry| {
            if (entry.value != .text) continue;
            if (std.mem.eql(u8, entry.mime, content.mime_plain)) continue;
            if (std.mem.startsWith(u8, entry.mime, "image/")) continue;
            if (syntax.resolve(entry.mime)) |lang| {
                return renderCode(arena, languages, out, .{ .language = lang, .text = entry.value.text });
            }
        }
    }
    if (bundle.plain()) |plain_text| {
        if (plain_text.len > 0) try out.append(arena, .{ .text = plain_text }, null);
        return;
    }
    if (bundle.entries.len == 0) return;
    const text = try content.toPlain(arena, bundle.entries[0]);
    if (text.len > 0) try out.append(arena, .{ .text = text }, null);
}

fn appendBlock(arena: Allocator, out: *Out, block: Block) Allocator.Error!void {
    for (block.runs) |run| {
        try out.append(arena, .{ .text = block.slice(run), .style = run.style }, null);
    }
}

fn renderCode(
    arena: Allocator,
    languages: ?*syntax.Languages,
    out: *Out,
    code: content.Code,
) Allocator.Error!void {
    const lines = try codeLines(arena, code);
    if (lines.len == 0) return;
    var max_number: u32 = 0;
    var has_numbers = false;
    var has_changes = false;
    for (lines) |line| {
        if (line.number) |n| {
            has_numbers = true;
            max_number = @max(max_number, n);
        }
        if (line.change != null) has_changes = true;
    }
    const width = if (has_numbers) std.fmt.count("{d}", .{max_number}) else 0;
    if (has_changes) return renderCodeDiff(arena, languages, out, code.language, lines, has_numbers, width);

    const bash_prompt = !has_numbers and std.mem.eql(u8, code.language, "bash");
    const ranges = try highlightLines(arena, languages, code.language, lines, null);
    try out.ensureUnusedCapacity(arena, lines.len * 3 + ranges.len * 2 + code.highlights.len * 4);
    const prefix_width = width + 2;
    const num_buf: []u8 = if (has_numbers) try arena.alloc(u8, lines.len * prefix_width) else &.{};
    var range_idx: usize = 0;
    var line_start: usize = 0;

    for (lines, 0..) |line, idx| {
        if (idx > 0) {
            try out.append(arena, .{ .text = "\n" }, null);
            line_start += 1;
        }
        const highlighted = isLineHighlighted(code.highlights, line.number);
        if (has_numbers) {
            const slot = num_buf[idx * prefix_width ..][0..prefix_width];
            @memset(slot, ' ');
            if (line.number) |n| formatRightAligned(slot[0..width], n);
            if (highlighted) {
                try out.append(arena, .{
                    .text = slot[0..width],
                    .style = .{ .role = .accent, .bold = true, .prefix = true },
                }, null);
                try out.append(arena, .{
                    .text = "\u{2503} ",
                    .style = .{ .role = .accent, .prefix = true },
                }, null);
            } else {
                try out.append(arena, .{ .text = slot, .style = .{ .role = .muted, .prefix = true } }, null);
            }
        } else if (highlighted) {
            try out.append(arena, .{ .text = "\u{2503} ", .style = .{ .role = .accent, .prefix = true } }, null);
        } else if (bash_prompt) {
            try out.append(arena, .{
                .text = if (idx == 0) "$ " else "  ",
                .style = .{ .role = .muted, .prefix = true },
            }, null);
        }
        const line_end = line_start + line.text.len;
        try appendHighlightedLine(arena, out, line.text, line_start, line_end, ranges, &range_idx, 0, 0);
        try appendHighlightNotes(arena, out, code.highlights, line.number, if (has_numbers) prefix_width else 2);
        line_start = line_end;
    }
}

fn isLineHighlighted(highlights: []const content.Code.Highlight, line_number: ?u32) bool {
    const n = line_number orelse return false;
    for (highlights) |h| {
        const end = h.end orelse h.start;
        if (n >= h.start and n <= end) return true;
    }
    return false;
}

fn appendHighlightNotes(
    arena: Allocator,
    out: *Out,
    highlights: []const content.Code.Highlight,
    line_number: ?u32,
    indent: usize,
) Allocator.Error!void {
    const n = line_number orelse return;
    const pad = try arena.alloc(u8, indent);
    @memset(pad, ' ');
    for (highlights) |h| {
        const end = h.end orelse h.start;
        if (end != n) continue;
        const note = h.note orelse continue;
        if (note.len == 0) continue;
        try out.append(arena, .{ .text = "\n" }, null);
        try out.append(arena, .{ .text = pad, .style = .{ .prefix = true } }, null);
        try out.append(arena, .{ .text = "\u{21b3} ", .style = .{ .role = .accent, .prefix = true } }, null);
        try out.append(arena, .{ .text = note, .style = .{ .role = .accent, .italic = true } }, null);
    }
}

fn formatRightAligned(dst: []u8, number: u32) void {
    std.debug.assert(dst.len > 0);
    var n = number;
    var at = dst.len;
    while (true) {
        at -= 1;
        dst[at] = '0' + @as(u8, @intCast(n % 10));
        n /= 10;
        if (n == 0) break;
    }
}

/// One line of a `content.Code`, with its number and its change in a diff.
const Line = struct {
    number: ?u32 = null,
    text: []const u8,
    change: ?Change = null,

    const Change = enum { added, removed };
};

/// Splits `code.text` into lines. A final newline ends the last line.
fn codeLines(arena: Allocator, code: content.Code) Allocator.Error![]const Line {
    if (code.text.len == 0) return &.{};
    const trimmed = std.mem.cutSuffix(u8, code.text, "\n") orelse code.text;
    const count = std.mem.count(u8, trimmed, "\n") + 1;
    var lines: std.ArrayList(Line) = try .initCapacity(arena, count);
    var it = std.mem.splitScalar(u8, trimmed, '\n');
    if (code.diff) |diff| {
        var old_number = diff.old_start;
        var new_number = diff.new_start;
        while (it.next()) |raw| {
            const kind: u8 = if (raw.len > 0) raw[0] else ' ';
            const change: ?Line.Change, const number: u32 = switch (kind) {
                '-' => .{ .removed, old_number },
                '+' => .{ .added, new_number },
                else => .{ null, new_number },
            };
            old_number +|= @intFromBool(kind != '+');
            new_number +|= @intFromBool(kind != '-');
            const text = if (raw.len > 0) raw[1..] else raw;
            lines.appendAssumeCapacity(.{ .number = number, .text = text, .change = change });
        }
        return lines.items;
    }
    var number = code.start;
    while (it.next()) |text| {
        lines.appendAssumeCapacity(.{ .number = number, .text = text });
        if (number) |n| number = n +| 1;
    }
    return lines.items;
}

fn highlightLines(
    arena: Allocator,
    languages: ?*syntax.Languages,
    language: []const u8,
    lines: []const Line,
    skip: ?Line.Change,
) Allocator.Error![]const syntax.Range {
    const langs = languages orelse return &.{};
    if (language.len == 0) return &.{};

    var total: usize = 0;
    var count: usize = 0;
    for (lines) |line| {
        if (skip != null and line.change == skip) continue;
        if (count > 0) total += 1;
        total += line.text.len;
        count += 1;
    }
    if (total == 0) return &.{};

    const joined = try arena.alloc(u8, total);
    var pos: usize = 0;
    var written: usize = 0;
    for (lines) |line| {
        if (skip != null and line.change == skip) continue;
        if (written > 0) {
            joined[pos] = '\n';
            pos += 1;
        }
        @memcpy(joined[pos .. pos + line.text.len], line.text);
        pos += line.text.len;
        written += 1;
    }
    return langs.highlight(arena, language, joined) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.InvalidQuery, error.ParserLanguage => return &.{},
    };
}

fn renderCodeDiff(
    arena: Allocator,
    languages: ?*syntax.Languages,
    out: *Out,
    language: []const u8,
    lines: []const Line,
    has_numbers: bool,
    width: usize,
) Allocator.Error!void {
    const raw = try arena.alloc([]const u8, lines.len);
    for (lines, raw) |line, *dst| {
        const sign: u8 = if (line.change) |ch| switch (ch) {
            .added => '+',
            .removed => '-',
        } else ' ';
        dst.* = try arena.print("{c}{s}", .{ sign, line.text });
    }
    const partners = try partnersOf(arena, raw);
    const old_ranges = try highlightLines(arena, languages, language, lines, .added);
    const new_ranges = try highlightLines(arena, languages, language, lines, .removed);
    const highlighted = old_ranges.len > 0 or new_ranges.len > 0;

    var old_pos: usize = 0;
    var old_seen: usize = 0;
    var old_ridx: usize = 0;
    var new_pos: usize = 0;
    var new_seen: usize = 0;
    var new_ridx: usize = 0;

    for (lines, partners, 0..) |line, partner, idx| {
        if (idx > 0) try out.append(arena, .{ .text = "\n" }, null);
        const role: Role, const sign: u8 = if (line.change) |ch| switch (ch) {
            .added => .{ .added, '+' },
            .removed => .{ .removed, '-' },
        } else .{ .normal, ' ' };
        if (has_numbers) {
            const num = if (line.number) |n|
                try arena.print("{d: >[1]} ", .{ n, width })
            else
                try spaces(arena, width + 1);
            try out.append(arena, .{ .text = num, .style = .{ .role = .muted, .prefix = true } }, null);
        }
        try out.append(arena, .{
            .text = try arena.print("{c} ", .{sign}),
            .style = .{ .role = role, .prefix = true },
        }, null);

        var old_start: usize = 0;
        var new_start: usize = 0;
        if (line.change != .added) {
            if (old_seen > 0) old_pos += 1;
            old_start = old_pos;
            old_pos += line.text.len;
            old_seen += 1;
        }
        if (line.change != .removed) {
            if (new_seen > 0) new_pos += 1;
            new_start = new_pos;
            new_pos += line.text.len;
            new_seen += 1;
        }

        const other = if (partner) |at| lines[at].text else "";
        if (!highlighted) {
            try appendDiffText(arena, out, line.text, other, partner != null, role);
            continue;
        }
        const same = if (partner != null) shared(line.text, other) else .{ 0, 0 };
        const bold_start = same[0];
        const bold_end = if (same[0] + same[1] > 0) line.text.len - same[1] else 0;
        const side_start = if (line.change == .removed) old_start else new_start;
        const side_ranges = if (line.change == .removed) old_ranges else new_ranges;
        const side_ridx = if (line.change == .removed) &old_ridx else &new_ridx;
        try appendHighlightedLine(
            arena,
            out,
            line.text,
            side_start,
            side_start + line.text.len,
            side_ranges,
            side_ridx,
            bold_start,
            bold_end,
        );
    }
}

fn appendHighlightedLine(
    arena: Allocator,
    out: *Out,
    text: []const u8,
    line_start: usize,
    line_end: usize,
    ranges: []const syntax.Range,
    range_idx: *usize,
    bold_start: usize,
    bold_end: usize,
) Allocator.Error!void {
    if (text.len == 0) return;
    while (range_idx.* < ranges.len and ranges[range_idx.*].end <= line_start) {
        range_idx.* += 1;
    }
    var cursor = line_start;
    while (range_idx.* < ranges.len and ranges[range_idx.*].start < line_end) {
        const r = ranges[range_idx.*];
        const seg_start = @max(r.start, cursor);
        const seg_end = @min(r.end, line_end);
        if (seg_start > cursor) {
            try emitBoldSplit(
                arena,
                out,
                text,
                cursor - line_start,
                seg_start - line_start,
                null,
                bold_start,
                bold_end,
            );
        }
        if (seg_end > seg_start) {
            try emitBoldSplit(
                arena,
                out,
                text,
                seg_start - line_start,
                seg_end - line_start,
                r.kind,
                bold_start,
                bold_end,
            );
            cursor = seg_end;
        }
        if (r.end <= line_end) {
            range_idx.* += 1;
        } else {
            break;
        }
    }
    if (cursor < line_end) {
        try emitBoldSplit(arena, out, text, cursor - line_start, text.len, null, bold_start, bold_end);
    }
}

fn emitBoldSplit(
    arena: Allocator,
    out: *Out,
    text: []const u8,
    start: usize,
    end: usize,
    token: ?syntax.Kind,
    bold_start: usize,
    bold_end: usize,
) Allocator.Error!void {
    if (start >= end) return;
    if (bold_end <= bold_start or end <= bold_start or start >= bold_end) {
        try out.append(arena, .{ .text = text[start..end] }, token);
        return;
    }
    const b0 = @max(start, bold_start);
    const b1 = @min(end, bold_end);
    if (b0 > start) try out.append(arena, .{ .text = text[start..b0] }, token);
    if (b1 > b0) try out.append(arena, .{ .text = text[b0..b1], .style = .{ .bold = true } }, token);
    if (end > b1) try out.append(arena, .{ .text = text[b1..end] }, token);
}

const DiffHunk = struct {
    header: []const u8,
    old_start: usize,
    old_lines: usize,
    new_start: usize,
    new_lines: usize,
    lines: []const []const u8,
};

fn renderDiff(arena: Allocator, out: *Out, diff_text: []const u8) Allocator.Error!void {
    const hunks = try parseDiffHunks(arena, diff_text);
    if (hunks.len == 0) {
        if (diff_text.len > 0) try out.append(arena, .{ .text = diff_text }, null);
        return;
    }
    var last_line: usize = 0;
    for (hunks) |hunk| {
        last_line = @max(last_line, hunk.old_start + hunk.old_lines -| 1, hunk.new_start + hunk.new_lines -| 1);
    }
    const width = std.fmt.count("{d}", .{last_line});
    for (hunks, 0..) |hunk, index| {
        if (index > 0) try out.append(arena, .{ .text = "\n\n" }, null);
        try out.append(arena, .{ .text = hunk.header, .style = .{ .role = .muted } }, null);
        const partners = try partnersOf(arena, hunk.lines);
        var old_number = hunk.old_start;
        var new_number = hunk.new_start;
        for (hunk.lines, partners) |line, partner| {
            if (line.len == 0) continue;
            const role: Role, const number = switch (line[0]) {
                '-' => .{ .removed, old_number },
                '+' => .{ .added, new_number },
                else => .{ .normal, new_number },
            };
            old_number += @intFromBool(line[0] != '+');
            new_number += @intFromBool(line[0] != '-');
            try out.appendPlain(arena, &.{
                .{ .text = "\n" },
                .{
                    .text = try arena.print("{d: >[1]} ", .{ number, width }),
                    .style = .{ .role = .muted, .prefix = true },
                },
                .{ .text = try arena.print("{c} ", .{line[0]}), .style = .{ .role = role, .prefix = true } },
            });
            const text = std.mem.trimEnd(u8, line[1..], "\r");
            const other = if (partner) |at| std.mem.trimEnd(u8, hunk.lines[at][1..], "\r") else "";
            try appendDiffText(arena, out, text, other, partner != null, role);
        }
    }
}

fn appendDiffText(
    arena: Allocator,
    out: *Out,
    text: []const u8,
    other: []const u8,
    paired: bool,
    role: Role,
) Allocator.Error!void {
    const same = if (paired) shared(text, other) else .{ 0, 0 };
    if (same[0] + same[1] == 0) {
        try out.append(arena, .{ .text = text, .style = .{ .role = role } }, null);
        return;
    }
    const parts = [_]Span{
        .{ .text = text[0..same[0]], .style = .{ .role = role } },
        .{ .text = text[same[0] .. text.len - same[1]], .style = .{ .role = role, .bold = true } },
        .{ .text = text[text.len - same[1] ..], .style = .{ .role = role } },
    };
    for (parts) |part| if (part.text.len > 0) try out.append(arena, part, null);
}

fn parseDiffHunks(arena: Allocator, diff_text: []const u8) Allocator.Error![]const DiffHunk {
    var hunks: std.ArrayList(DiffHunk) = .empty;
    var current_header: ?[]const u8 = null;
    var old_start: usize = 1;
    var old_lines: usize = 0;
    var new_start: usize = 1;
    var new_lines: usize = 0;
    var current_lines: std.ArrayList([]const u8) = .empty;

    var it = std.mem.splitScalar(u8, diff_text, '\n');
    while (it.next()) |raw_line| {
        const line = std.mem.trimEnd(u8, raw_line, "\r");
        if (parseHunkHeader(line)) |parsed| {
            if (current_header) |header| {
                try hunks.append(arena, .{
                    .header = header,
                    .old_start = old_start,
                    .old_lines = old_lines,
                    .new_start = new_start,
                    .new_lines = new_lines,
                    .lines = current_lines.items,
                });
                current_lines = .empty;
            }
            current_header = line;
            old_start = parsed.old_start;
            old_lines = parsed.old_lines;
            new_start = parsed.new_start;
            new_lines = parsed.new_lines;
            continue;
        }
        if (current_header == null) continue;
        if (line.len == 0) continue;
        try current_lines.append(arena, line);
    }
    if (current_header) |header| {
        try hunks.append(arena, .{
            .header = header,
            .old_start = old_start,
            .old_lines = old_lines,
            .new_start = new_start,
            .new_lines = new_lines,
            .lines = current_lines.items,
        });
    }
    return hunks.items;
}

const HunkRange = struct { old_start: usize, old_lines: usize, new_start: usize, new_lines: usize };

fn parseHunkHeader(line: []const u8) ?HunkRange {
    const rest = std.mem.cutPrefix(u8, line, "@@ -") orelse return null;
    const plus_idx = std.mem.find(u8, rest, " +") orelse return null;
    const old_part = rest[0..plus_idx];
    const after_plus = rest[plus_idx + 2 ..];
    const end_idx = std.mem.find(u8, after_plus, " @@") orelse return null;
    const new_part = after_plus[0..end_idx];
    const old_s, const old_l = parseRangePair(old_part) orelse return null;
    const new_s, const new_l = parseRangePair(new_part) orelse return null;
    return .{ .old_start = old_s, .old_lines = old_l, .new_start = new_s, .new_lines = new_l };
}

fn parseRangePair(part: []const u8) ?struct { usize, usize } {
    if (std.mem.findScalar(u8, part, ',')) |comma| {
        const start = std.fmt.parseInt(usize, part[0..comma], 10) catch return null;
        const count = std.fmt.parseInt(usize, part[comma + 1 ..], 10) catch return null;
        return .{ start, count };
    }
    const start = std.fmt.parseInt(usize, part, 10) catch return null;
    return .{ start, 1 };
}

fn spaces(arena: Allocator, count: usize) Allocator.Error![]const u8 {
    const buf = try arena.alloc(u8, count);
    @memset(buf, ' ');
    return buf;
}

/// For each line, the line it pairs with: in a run of removed lines that
/// the same count of added lines follows, each removed line and the added
/// line at its place.
fn partnersOf(arena: Allocator, lines: []const []const u8) Allocator.Error![]const ?usize {
    const out = try arena.alloc(?usize, lines.len);
    @memset(out, null);
    var at: usize = 0;
    while (at < lines.len) {
        const removed = signRun(lines, at, '-');
        const added = signRun(lines, at + removed, '+');
        if (removed > 0 and removed == added) {
            for (0..removed) |offset| {
                out[at + offset] = at + removed + offset;
                out[at + removed + offset] = at + offset;
            }
        }
        at += @max(removed + added, 1);
    }
    return out;
}

fn signRun(lines: []const []const u8, start: usize, sign: u8) usize {
    var end = start;
    while (end < lines.len and lines[end].len > 0 and lines[end][0] == sign) end += 1;
    return end - start;
}

/// How many bytes `a` and `b` share at their start and at their end, at
/// whole characters, without overlap.
fn shared(a: []const u8, b: []const u8) [2]usize {
    const shortest = @min(a.len, b.len);
    var start: usize = 0;
    while (start < shortest and a[start] == b[start]) start += 1;
    while (start > 0 and start < a.len and isContinuation(a[start])) start -= 1;
    var end: usize = 0;
    while (end < shortest - start and a[a.len - 1 - end] == b[b.len - 1 - end]) end += 1;
    while (end > 0 and isContinuation(a[a.len - end])) end -= 1;
    return .{ start, end };
}

fn isContinuation(byte: u8) bool {
    return byte & 0xc0 == 0x80;
}

const testing = std.testing;

test "body.render formats code lines with right-aligned muted prefixes and trailing note" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const parts = [_]content.Part{
        try content.codePart(arena, .{ .start = 9, .text = "i\nj\nk\n" }),
        (try content.segmentsPart(arena, try content.role(arena, "[continue with offset=12]", .muted))).?,
    };
    const rendered = try render(testing.allocator, null, &parts);
    defer rendered.deinit(testing.allocator);
    const block = rendered.block;

    try testing.expectEqualStrings(" 9  i\n10  j\n11  k\n[continue with offset=12]", block.text);
    try testing.expectEqual(Role.muted, block.runs[0].style.role);
    try testing.expect(block.runs[0].style.prefix);
    try testing.expectEqualStrings(" 9  ", block.slice(block.runs[0]));
    try testing.expectEqual(Role.muted, block.runs[block.runs.len - 1].style.role);
    try testing.expectEqual(@as(usize, 0), rendered.tokens.len);
}

test "body.render shows an image part as its text" {
    var languages = try syntax.Languages.init(testing.allocator, testing.io, &.{helpers.grammars_dir});
    defer languages.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const part = try content.imagePart(arena_state.allocator(), "image/png", "iVBORw0KGgo=", "shot.png");
    const rendered = try render(testing.allocator, &languages, &.{part});
    defer rendered.deinit(testing.allocator);
    try testing.expectEqualStrings("shot.png", rendered.block.text);
}

test "body.render highlights lua code parts and keeps line-number prefixes uncolored" {
    var languages = try syntax.Languages.init(testing.allocator, testing.io, &.{helpers.grammars_dir});
    defer languages.deinit();

    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const source = "local x = \"hi\" -- note\nreturn x";
    const parts = [_]content.Part{
        try content.codePart(arena, .{ .language = "lua", .start = 1, .text = source }),
    };
    const rendered = try render(testing.allocator, &languages, &parts);
    defer rendered.deinit(testing.allocator);

    try testing.expectEqualStrings("1  local x = \"hi\" -- note\n2  return x", rendered.block.text);
    try testing.expectEqual(rendered.block.runs.len, rendered.tokens.len);
    try testing.expect(rendered.block.runs[0].style.prefix);
    try testing.expectEqual(null, rendered.tokens[0]);

    var saw_keyword = false;
    var saw_string = false;
    var saw_comment = false;
    for (rendered.block.runs, rendered.tokens) |run, token| {
        const text = rendered.block.slice(run);
        if (std.mem.eql(u8, text, "local") and token == .keyword) saw_keyword = true;
        if (std.mem.eql(u8, text, "\"hi\"") and token == .string) saw_string = true;
        if (std.mem.eql(u8, text, "-- note") and token == .comment) saw_comment = true;
    }
    try testing.expect(saw_keyword);
    try testing.expect(saw_string);
    try testing.expect(saw_comment);
}

test "body.render highlights lua diff lines and multi-line strings across context and added lines" {
    var languages = try syntax.Languages.init(testing.allocator, testing.io, &.{helpers.grammars_dir});
    defer languages.deinit();

    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const parts = [_]content.Part{
        try content.codePart(arena, .{
            .language = "lua",
            .diff = .{ .old_start = 1, .new_start = 1 },
            .text = " local s = [[hello\n-old line]]\n+new line]]\n-local x = 1\n+local y = 2",
        }),
    };
    const rendered = try render(testing.allocator, &languages, &parts);
    defer rendered.deinit(testing.allocator);

    var saw_removed_sign = false;
    var saw_added_sign = false;
    var saw_context_str = false;
    var saw_added_str = false;
    var saw_removed_local = false;
    for (rendered.block.runs, rendered.tokens) |run, token| {
        const text = rendered.block.slice(run);
        if (std.mem.eql(u8, text, "- ") and run.style.prefix and run.style.role == .removed and token == null) {
            saw_removed_sign = true;
        }
        if (std.mem.eql(u8, text, "+ ") and run.style.prefix and run.style.role == .added and token == null) {
            saw_added_sign = true;
        }
        if (std.mem.eql(u8, text, "[[hello") and token == .string) saw_context_str = true;
        if (std.mem.find(u8, text, "new") != null and token == .string) saw_added_str = true;
        if (std.mem.eql(u8, text, "local") and token == .keyword) saw_removed_local = true;
    }
    try testing.expect(saw_removed_sign);
    try testing.expect(saw_added_sign);
    try testing.expect(saw_context_str);
    try testing.expect(saw_added_str);
    try testing.expect(saw_removed_local);
}

test "body.render prefixes unnumbered bash code part with $ and highlights bash tokens" {
    var languages = try syntax.Languages.init(testing.allocator, testing.io, &.{helpers.grammars_dir});
    defer languages.deinit();

    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const parts = [_]content.Part{
        try content.codePart(arena, .{ .language = "bash", .text = "if true; then echo \"hi\"; fi" }),
    };
    const rendered = try render(testing.allocator, &languages, &parts);
    defer rendered.deinit(testing.allocator);

    try testing.expectEqualStrings("$ ", rendered.block.slice(rendered.block.runs[0]));
    try testing.expect(rendered.block.runs[0].style.prefix);
    try testing.expectEqual(null, rendered.tokens[0]);
    var saw_if = false;
    var saw_str = false;
    for (rendered.block.runs, rendered.tokens) |run, token| {
        const text = rendered.block.slice(run);
        if (std.mem.eql(u8, text, "if") and token == .keyword) saw_if = true;
        if (std.mem.eql(u8, text, "\"hi\"") and token == .string) saw_str = true;
    }
    try testing.expect(saw_if);
    try testing.expect(saw_str);
}

test "body.render highlights markdown read preserving text and coloring headings" {
    var languages = try syntax.Languages.init(testing.allocator, testing.io, &.{helpers.grammars_dir});
    defer languages.deinit();

    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const parts = [_]content.Part{
        try content.codePart(arena, .{ .language = "md", .start = 1, .text = "# Hello\n\nUse `zig`." }),
    };
    const rendered = try render(testing.allocator, &languages, &parts);
    defer rendered.deinit(testing.allocator);

    var saw_heading = false;
    var saw_code = false;
    for (rendered.block.runs, rendered.tokens) |run, token| {
        const text = rendered.block.slice(run);
        if (std.mem.eql(u8, text, "# Hello") and token == .keyword) saw_heading = true;
        if (std.mem.eql(u8, text, "`zig`") and token == .string) saw_code = true;
    }
    try testing.expect(saw_heading);
    try testing.expect(saw_code);
}

test "body.render formats text/x-diff with aligned numbers, signs, and intra-line bold" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const diff =
        \\@@ -9,2 +9,2 @@
        \\ keep
        \\-hello world
        \\+hello there
    ;
    const parts = [_]content.Part{try content.diffPart(arena, diff)};
    const rendered = try render(testing.allocator, null, &parts);
    defer rendered.deinit(testing.allocator);
    const block = rendered.block;

    try testing.expectEqualStrings(
        "@@ -9,2 +9,2 @@\n 9   keep\n10 - hello world\n10 + hello there",
        block.text,
    );
    var bolds: std.ArrayList([]const u8) = .empty;
    for (block.runs) |run| if (run.style.bold) try bolds.append(arena, block.slice(run));
    try testing.expectEqual(@as(usize, 2), bolds.items.len);
    try testing.expectEqualStrings("world", bolds.items[0]);
    try testing.expectEqualStrings("there", bolds.items[1]);
}

test "body.render keeps UTF-8 boundaries valid in intra-line diff emphasis" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const bolds = struct {
        fn of(a: Allocator, diff: []const u8) ![]const []const u8 {
            const parts = [_]content.Part{try content.diffPart(a, diff)};
            const rendered = try render(testing.allocator, null, &parts);
            defer rendered.deinit(testing.allocator);
            const block = rendered.block;
            var out: std.ArrayList([]const u8) = .empty;
            for (block.runs) |run| {
                try testing.expect(std.unicode.utf8ValidateSlice(block.slice(run)));
                if (run.style.bold) try out.append(a, try a.dupe(u8, block.slice(run)));
            }
            return out.items;
        }
    }.of;

    // Multi-byte UTF-8 pairs stay valid UTF-8.
    try testing.expectEqualDeep(
        @as([]const []const u8, &.{ "é a→", "è a⇒" }),
        try bolds(arena, "@@ -1,1 +1,1 @@\n-café a→b\n+cafè a⇒b"),
    );
    // Unpaired run (1 removed, 2 added) gets no intra-line bold.
    try testing.expectEqual(
        @as(usize, 0),
        (try bolds(arena, "@@ -1,1 +1,2 @@\n-a red dog\n+a tan dog\n+more")).len,
    );
    // Equal-length multi-line paired run highlights each pair.
    try testing.expectEqualDeep(
        @as([]const []const u8, &.{ "o", "a", "X", "Y" }),
        try bolds(arena, "@@ -1,2 +1,2 @@\n-foo\n-bar\n+fXo\n+bYr"),
    );
    // Pure mid-line insertion highlights the inserted text on the added line only.
    try testing.expectEqualDeep(
        @as([]const []const u8, &.{"X"}),
        try bolds(arena, "@@ -1,1 +1,1 @@\n-fXo\n+fXXo"),
    );
}

test "single untitled text/markdown part marks Rendered.markdown" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const body = try content.markdownBody(arena, "**Answer:** `ok`\n");
    const rendered = try render(testing.allocator, null, body);
    defer rendered.deinit(testing.allocator);
    try testing.expect(rendered.markdown);
    try testing.expectEqualStrings("**Answer:** `ok`\n", rendered.block.text);
}

test "renderCode marks highlighted lines and appends inline annotation notes" {
    const part: content.Part = .{
        .bundle = .{ .entries = &.{.{
            .mime = content.mime_code,
            .value = .{ .code = .{
                .language = "zig",
                .start = 10,
                .highlights = &.{.{ .start = 11, .end = 11, .note = "Drain loop" }},
                .text = "const a = 1;\nconst b = 2;\nconst c = 3;\n",
            } },
        }} },
    };
    const rendered = try render(testing.allocator, null, &.{part});
    defer rendered.deinit(testing.allocator);
    try testing.expect(std.mem.find(u8, rendered.block.text, "11\u{2503} const b = 2;") != null);
    try testing.expect(std.mem.find(u8, rendered.block.text, "\u{21b3} Drain loop") != null);
}
