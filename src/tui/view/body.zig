//! Renders MIME-bundled tool bodies (`[]const content.Part`) into styled
//! `content.Block` values for the TUI.

const std = @import("std");
const content = @import("../../ui/content.zig");
const syntax = @import("../syntax.zig");
const helpers = @import("../../testing.zig");

const Allocator = std.mem.Allocator;
const Block = content.Block;
const Span = content.Span;
const Role = content.Role;

/// Styled `Block` plus optional per-run syntax highlight kinds (empty when unhighlighted).
pub const Rendered = struct {
    block: Block = .{},
    tokens: []const ?syntax.Kind = &.{},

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
        try self.spans.append(arena, span);
        try self.tokens.append(arena, token);
        if (token != null) self.has_tokens = true;
    }

    fn appendPlain(self: *Out, arena: Allocator, items: []const Span) Allocator.Error!void {
        for (items) |span| try self.append(arena, span, null);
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
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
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
            if (syntax.resolve(entry.mime)) |lang| {
                const lines = try content.codeLines(arena, entry.value.text, null);
                return renderCode(arena, languages, out, .{ .language = lang, .lines = lines });
            }
        }
    }
    if (bundle.plain()) |plain_text| {
        if (plain_text.len > 0) try out.append(arena, .{ .text = plain_text }, null);
    }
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
    if (code.lines.len == 0) return;
    var max_number: u32 = 0;
    var has_numbers = false;
    var has_changes = false;
    for (code.lines) |line| {
        if (line.number) |n| {
            has_numbers = true;
            max_number = @max(max_number, n);
        }
        if (line.change != null) has_changes = true;
    }
    const width = if (has_numbers) std.fmt.count("{d}", .{max_number}) else 0;
    if (has_changes) return renderCodeDiff(arena, out, code.lines, has_numbers, width);

    const ranges = try highlightLines(arena, languages, code.language, code.lines);
    var range_idx: usize = 0;
    var line_start: usize = 0;

    for (code.lines, 0..) |line, idx| {
        if (idx > 0) {
            try out.append(arena, .{ .text = "\n" }, null);
            line_start += 1;
        }
        if (has_numbers) {
            const prefix = if (line.number) |n|
                try arena.print("{d: >[1]}  ", .{ n, width })
            else
                try spaces(arena, width + 2);
            try out.append(arena, .{ .text = prefix, .style = .{ .role = .muted, .prefix = true } }, null);
        }
        const line_end = line_start + line.text.len;
        try appendHighlightedLine(arena, out, line.text, line_start, line_end, ranges, &range_idx);
        line_start = line_end;
    }
}

fn highlightLines(
    arena: Allocator,
    languages: ?*syntax.Languages,
    language: []const u8,
    lines: []const content.Code.Line,
) Allocator.Error![]const syntax.Range {
    const langs = languages orelse return &.{};
    if (language.len == 0) return &.{};

    var total: usize = 0;
    for (lines, 0..) |line, idx| {
        if (idx > 0) total += 1;
        total += line.text.len;
    }
    if (total == 0) return &.{};

    const joined = try arena.alloc(u8, total);
    var pos: usize = 0;
    for (lines, 0..) |line, idx| {
        if (idx > 0) {
            joined[pos] = '\n';
            pos += 1;
        }
        @memcpy(joined[pos .. pos + line.text.len], line.text);
        pos += line.text.len;
    }

    return langs.highlight(arena, language, joined) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.InvalidQuery, error.ParserLanguage => return &.{},
    };
}

fn appendHighlightedLine(
    arena: Allocator,
    out: *Out,
    text: []const u8,
    line_start: usize,
    line_end: usize,
    ranges: []const syntax.Range,
    range_idx: *usize,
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
            try out.append(arena, .{ .text = text[cursor - line_start .. seg_start - line_start] }, null);
        }
        if (seg_end > seg_start) {
            try out.append(arena, .{ .text = text[seg_start - line_start .. seg_end - line_start] }, r.kind);
            cursor = seg_end;
        }
        if (r.end <= line_end) {
            range_idx.* += 1;
        } else {
            break;
        }
    }
    if (cursor < line_end) {
        try out.append(arena, .{ .text = text[cursor - line_start ..] }, null);
    }
}

fn renderCodeDiff(
    arena: Allocator,
    out: *Out,
    lines: []const content.Code.Line,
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
        const other = if (partner) |at| lines[at].text else "";
        try appendDiffText(arena, out, line.text, other, partner != null, role);
    }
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

/// Appends `text` to `out` as lines behind a muted prefix with their
/// numbers from `first`, right-aligned to the widest number.
pub fn appendNumberedLines(
    arena: Allocator,
    out: *std.ArrayList(Span),
    text: []const u8,
    first: usize,
) Allocator.Error!void {
    const count = std.mem.countScalar(u8, text, '\n') + @intFromBool(text.len > 0 and text[text.len - 1] != '\n');
    const width = std.fmt.count("{d}", .{first +| count -| 1});
    try out.ensureUnusedCapacity(arena, 2 * count);
    var rest = text;
    var number = first;
    while (rest.len > 0) : (number += 1) {
        const end = if (std.mem.findScalar(u8, rest, '\n')) |newline| newline + 1 else rest.len;
        out.appendAssumeCapacity(.{
            .text = try arena.print("{d: >[1]}  ", .{ number, width }),
            .style = .{ .role = .muted, .prefix = true },
        });
        out.appendAssumeCapacity(.{ .text = rest[0..end] });
        rest = rest[end..];
    }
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
        try content.codePart(arena, .{ .lines = try content.codeLines(arena, "i\nj\nk\n", 9) }, "i\nj\nk\n"),
        (try content.segmentsPart(
            arena,
            try content.role(arena, "[continue with offset=12]", .muted),
            "[continue with offset=12]",
        )).?,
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

test "body.render highlights lua code parts and keeps line-number prefixes uncolored" {
    if (!syntax.enabled) return error.SkipZigTest;
    var languages = try syntax.Languages.init(testing.allocator, testing.io, &.{helpers.grammars_dir});
    defer languages.deinit();

    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const source = "local x = \"hi\" -- note\nreturn x";
    const parts = [_]content.Part{
        try content.codePart(
            arena,
            .{ .language = "lua", .lines = try content.codeLines(arena, source, 1) },
            source,
        ),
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
    const parts = [_]content.Part{try content.diffPart(arena, diff, "edited")};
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
            const parts = [_]content.Part{try content.diffPart(a, diff, "edited")};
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
