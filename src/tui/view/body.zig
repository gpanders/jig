//! Renders MIME-bundled tool bodies (`[]const content.Part`) into styled
//! `content.Block` values for the TUI.

const std = @import("std");
const content = @import("../../ui/content.zig");

const Allocator = std.mem.Allocator;
const Block = content.Block;
const Span = content.Span;
const Role = content.Role;

/// Renders `body` into one owned `Block`. Returns an empty block when `body`
/// has no displayable content.
pub fn render(gpa: Allocator, body: content.Body) Allocator.Error!Block {
    if (body.len == 0) return .{};
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var spans: std.ArrayList(Span) = .empty;
    var wrote_any = false;
    for (body) |part| {
        const start_len = spans.items.len;
        if (wrote_any) try spans.append(arena, .{ .text = "\n" });
        const after_sep = spans.items.len;
        if (part.title) |title| {
            if (title.len > 0) {
                try spans.append(arena, .{ .text = title, .style = .{ .role = .muted } });
                try spans.append(arena, .{ .text = "\n" });
            }
        }
        try renderBundle(arena, &spans, part.bundle);
        if (spans.items.len == after_sep) {
            spans.shrinkRetainingCapacity(start_len);
        } else {
            wrote_any = true;
        }
    }
    if (spans.items.len == 0) return .{};
    return Block.init(gpa, spans.items);
}

fn renderBundle(arena: Allocator, out: *std.ArrayList(Span), bundle: content.Bundle) Allocator.Error!void {
    if (bundle.code()) |code| return renderCode(arena, out, code);
    if (bundle.diff()) |diff_text| return renderDiff(arena, out, diff_text);
    if (bundle.segments()) |seg| return appendBlock(arena, out, seg);
    if (bundle.plain()) |plain_text| {
        if (plain_text.len > 0) try out.append(arena, .{ .text = plain_text });
    }
}

fn appendBlock(arena: Allocator, out: *std.ArrayList(Span), block: Block) Allocator.Error!void {
    for (block.runs) |run| {
        try out.append(arena, .{ .text = block.slice(run), .style = run.style });
    }
}

fn renderCode(arena: Allocator, out: *std.ArrayList(Span), code: content.Code) Allocator.Error!void {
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

    for (code.lines, 0..) |line, idx| {
        if (idx > 0) try out.append(arena, .{ .text = "\n" });
        if (has_numbers) {
            const prefix = if (line.number) |n|
                try arena.print("{d: >[1]}  ", .{ n, width })
            else
                try spaces(arena, width + 2);
            try out.append(arena, .{ .text = prefix, .style = .{ .role = .muted, .prefix = true } });
        }
        if (line.text.len > 0) try out.append(arena, .{ .text = line.text });
    }
}

fn renderCodeDiff(
    arena: Allocator,
    out: *std.ArrayList(Span),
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
        if (idx > 0) try out.append(arena, .{ .text = "\n" });
        const role: Role, const sign: u8 = if (line.change) |ch| switch (ch) {
            .added => .{ .added, '+' },
            .removed => .{ .removed, '-' },
        } else .{ .normal, ' ' };
        if (has_numbers) {
            const num = if (line.number) |n|
                try arena.print("{d: >[1]} ", .{ n, width })
            else
                try spaces(arena, width + 1);
            try out.append(arena, .{ .text = num, .style = .{ .role = .muted, .prefix = true } });
        }
        try out.append(arena, .{
            .text = try arena.print("{c} ", .{sign}),
            .style = .{ .role = role, .prefix = true },
        });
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

fn renderDiff(arena: Allocator, out: *std.ArrayList(Span), diff_text: []const u8) Allocator.Error!void {
    const hunks = try parseDiffHunks(arena, diff_text);
    if (hunks.len == 0) {
        if (diff_text.len > 0) try out.append(arena, .{ .text = diff_text });
        return;
    }
    var last_line: usize = 0;
    for (hunks) |hunk| {
        last_line = @max(last_line, hunk.old_start + hunk.old_lines -| 1, hunk.new_start + hunk.new_lines -| 1);
    }
    const width = std.fmt.count("{d}", .{last_line});
    for (hunks, 0..) |hunk, index| {
        if (index > 0) try out.append(arena, .{ .text = "\n\n" });
        try out.append(arena, .{ .text = hunk.header, .style = .{ .role = .muted } });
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
            try out.appendSlice(arena, &.{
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
    out: *std.ArrayList(Span),
    text: []const u8,
    other: []const u8,
    paired: bool,
    role: Role,
) Allocator.Error!void {
    const same = if (paired) shared(text, other) else .{ 0, 0 };
    if (same[0] + same[1] == 0) {
        try out.append(arena, .{ .text = text, .style = .{ .role = role } });
        return;
    }
    const parts = [_]Span{
        .{ .text = text[0..same[0]], .style = .{ .role = role } },
        .{ .text = text[same[0] .. text.len - same[1]], .style = .{ .role = role, .bold = true } },
        .{ .text = text[text.len - same[1] ..], .style = .{ .role = role } },
    };
    for (parts) |part| if (part.text.len > 0) try out.append(arena, part);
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
    const block = try render(testing.allocator, &parts);
    defer block.deinit(testing.allocator);

    try testing.expectEqualStrings(" 9  i\n10  j\n11  k\n[continue with offset=12]", block.text);
    try testing.expectEqual(Role.muted, block.runs[0].style.role);
    try testing.expect(block.runs[0].style.prefix);
    try testing.expectEqualStrings(" 9  ", block.slice(block.runs[0]));
    try testing.expectEqual(Role.muted, block.runs[block.runs.len - 1].style.role);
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
    const block = try render(testing.allocator, &parts);
    defer block.deinit(testing.allocator);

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
            const block = try render(testing.allocator, &parts);
            defer block.deinit(testing.allocator);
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
