const std = @import("std");
const tools = @import("../tools.zig");
const schema = @import("schema.zig");

pub const definition = .{
    .name = "edit",
    .description =
    \\Replace text in an existing file. Each edit replaces old with new. old must
    \\match the file exactly, including whitespace, and occur exactly once; do not
    \\include the LINE| prefix of read output. Every edit matches the file as it was
    \\before the call, so edits must not overlap. Nothing is written when any edit
    \\fails.
    ,
    .prompt = &.{
        "Read the file first, and copy old from what you read, without the line numbers.",
        "Give old enough lines that it occurs once.",
        "Put all the changes to one file in one call.",
    },
    .background = .never,
    .Args = Args,
    .execute = execute,
};

pub const Edit = struct {
    old: schema.String(.{ .description = "Exact text to replace; it must occur once in the file.", .min_length = 1 }),
    new: schema.String(.{ .description = "Replacement text." }),
};

pub const Args = struct {
    path: schema.String(.{ .description = "File path, relative to the working directory or absolute." }),
    edits: schema.Array(Edit, .{ .description = "Edits to apply, in any order.", .min_items = 1 }),
};

pub const Output = struct {
    /// The text for the model.
    text: []const u8,
    path: []const u8,
    /// The changes in file order.
    hunks: []const Hunk,
};

/// What `resultData` returns for an edit.
pub const Data = struct {
    path: []const u8,
    added: usize,
    removed: usize,
    /// The changes in file order.
    hunks: []const Hunk,
};

/// Structured edit result: file path, added/removed line counts and hunks.
pub fn resultData(_: std.mem.Allocator, output: Output) std.mem.Allocator.Error!Data {
    var result: Data = .{ .path = output.path, .added = 0, .removed = 0, .hunks = output.hunks };
    for (output.hunks) |hunk| for (hunk.lines) |line| switch (line[0]) {
        '+' => result.added += 1,
        '-' => result.removed += 1,
        else => {},
    };
    return result;
}

/// The changed lines of a part of the file, with the lines around them.
pub const Hunk = struct {
    /// The first line of the hunk in the file before and after the edits.
    old_start: usize,
    new_start: usize,
    old_lines: usize,
    new_lines: usize,
    /// Each line with its sign, as `git diff` prints it: " ", "-" or "+".
    lines: []const []const u8,
};

/// How many lines a hunk shows around its changes.
const context_lines = 3;

pub fn execute(ctx: tools.Context, arena: std.mem.Allocator, args: Args) !Output {
    const path = try ctx.resolve(arena, args.path.value);
    const edits = args.edits.items;
    try tools.permit(ctx, arena, .read, path);
    try tools.permit(ctx, arena, .write, path);
    var target = tools.Target.init(arena, ctx.io, path) catch |err| return tools.pathError(ctx, arena, path, err);
    defer target.deinit(ctx.io);
    try tools.permit(ctx, arena, .read, target.path);
    try tools.permit(ctx, arena, .write, target.path);
    target.open(ctx.io) catch |err| return tools.pathError(ctx, arena, path, err);
    if (target.old == null) return tools.pathError(ctx, arena, path, error.FileNotFound);
    const data = target.read(
        arena,
        ctx.io,
        .limited(tools.max_file_bytes),
    ) catch |err| return tools.pathError(ctx, arena, path, err);

    const starts = try arena.alloc(usize, edits.len);
    for (edits, starts, 1..) |edit, *start, number| {
        const old = edit.old.value;
        start.* = std.mem.find(u8, data, old) orelse {
            const msg = try formatNotFoundError(arena, number, data, old);
            return fail(ctx, arena, "{s}", .{msg});
        };
        if (std.mem.findPos(u8, data, start.* + 1, old) != null) {
            const msg = try formatDuplicateError(arena, number, data, old, start.*);
            return fail(ctx, arena, "{s}", .{msg});
        }
    }

    const order = try arena.alloc(usize, edits.len);
    for (order, 0..) |*slot, index| {
        slot.* = index;
    }
    std.sort.insertion(usize, order, starts, struct {
        fn lower(list: []const usize, a: usize, b: usize) bool {
            return list[a] < list[b];
        }
    }.lower);
    var size = data.len;
    for (order, 0..) |index, rank| {
        if (rank > 0) {
            const before = order[rank - 1];
            if (starts[before] + edits[before].old.value.len > starts[index]) {
                return fail(
                    ctx,
                    arena,
                    "edits {d} and {d} overlap",
                    .{ @min(before, index) + 1, @max(before, index) + 1 },
                );
            }
        }
        size = size - edits[index].old.value.len + edits[index].new.value.len;
    }

    var content: std.ArrayList(u8) = try .initCapacity(arena, size);
    var cursor: usize = 0;
    for (order) |index| {
        const edit = edits[index];
        content.appendSliceAssumeCapacity(data[cursor..starts[index]]);
        content.appendSliceAssumeCapacity(edit.new.value);
        cursor = starts[index] + edit.old.value.len;
    }
    content.appendSliceAssumeCapacity(data[cursor..]);
    const hunks = try hunksOf(arena, data, edits, starts, order);

    target.replace(ctx.io, content.items) catch |err| return tools.pathError(ctx, arena, path, err);
    // ziglint-ignore: Z026
    if (ctx.seen) |seen| seen.recordNow(ctx.io, path) catch {};
    return .{
        .text = try arena.print("edited {s}: {d} edit(s)", .{ path, edits.len }),
        .path = path,
        .hunks = hunks,
    };
}

/// Builds diff hunks for `edits` against `data`. Adjacent edits merge into one
/// change; changes with overlapping context share a hunk.
fn hunksOf(
    arena: std.mem.Allocator,
    data: []const u8,
    edits: []const Edit,
    starts: []const usize,
    order: []const usize,
) std.mem.Allocator.Error![]const Hunk {
    var hunks: std.ArrayList(Hunk) = .empty;
    var lines: std.ArrayList([]const u8) = .empty;
    var hunk: ?Hunk = null;
    // How many more lines the file has after the edits than before, above the change.
    var delta: isize = 0;
    var last_end: usize = 0;
    var rank: usize = 0;
    while (rank < order.len) {
        // The whole lines of the edits that touch.
        const start = lineStart(data, starts[order[rank]]);
        var end = start;
        var cursor = start;
        var new: std.ArrayList(u8) = .empty;
        const first_rank = rank;
        while (rank < order.len) : (rank += 1) {
            const edit = edits[order[rank]];
            const at = starts[order[rank]];
            if (rank > first_rank and at >= end) break;
            try new.appendSlice(arena, data[cursor..at]);
            try new.appendSlice(arena, edit.new.value);
            cursor = at + edit.old.value.len;
            end = @max(end, lineEnd(data, cursor));
            if (end < data.len and cursor == end and new.items.len > 0 and new.items[new.items.len - 1] != '\n') {
                end = lineEnd(data, end + 1);
            }
        }
        try new.appendSlice(arena, data[cursor..end]);

        if (hunk != null and std.mem.countScalar(u8, data[last_end..start], '\n') > 2 * context_lines) {
            try appendContext(arena, &lines, data[last_end..contextEnd(data, last_end)], &hunk.?);
            try finish(arena, &hunks, &lines, &hunk.?);
            hunk = null;
        }
        if (hunk) |*open| {
            try appendContext(arena, &lines, data[last_end..start], open);
        } else {
            const from = contextStart(data, start);
            const first = 1 + std.mem.countScalar(u8, data[0..from], '\n');
            hunk = .{
                .old_start = first,
                .new_start = @intCast(@as(isize, @intCast(first)) + delta),
                .old_lines = 0,
                .new_lines = 0,
                .lines = &.{},
            };
            try appendContext(arena, &lines, data[from..start], &hunk.?);
        }
        const open = &hunk.?;
        for (try tools.diff.lines(arena, data[start..end], new.items)) |line| {
            const sign = switch (line.op) {
                .same => " ",
                .removed => "-",
                .added => "+",
            };
            try lines.append(arena, try std.mem.concat(arena, u8, &.{ sign, line.text }));
            open.old_lines += @intFromBool(line.op != .added);
            open.new_lines += @intFromBool(line.op != .removed);
        }
        delta += @as(isize, @intCast(lineCount(new.items))) - @as(isize, @intCast(lineCount(data[start..end])));
        last_end = end;
    }
    if (hunk) |*open| {
        try appendContext(arena, &lines, data[last_end..contextEnd(data, last_end)], open);
        try finish(arena, &hunks, &lines, open);
    }
    return hunks.items;
}

fn finish(
    arena: std.mem.Allocator,
    hunks: *std.ArrayList(Hunk),
    lines: *std.ArrayList([]const u8),
    hunk: *Hunk,
) std.mem.Allocator.Error!void {
    hunk.lines = try lines.toOwnedSlice(arena);
    try hunks.append(arena, hunk.*);
}

/// Adds the whole lines of `text` to the hunk as context.
fn appendContext(
    arena: std.mem.Allocator,
    lines: *std.ArrayList([]const u8),
    text: []const u8,
    hunk: *Hunk,
) std.mem.Allocator.Error!void {
    if (text.len == 0) return;
    var parts = std.mem.splitScalar(u8, std.mem.cutSuffix(u8, text, "\n") orelse text, '\n');
    while (parts.next()) |part| {
        try lines.append(arena, try std.mem.concat(arena, u8, &.{ " ", part }));
        hunk.old_lines += 1;
        hunk.new_lines += 1;
    }
}

/// The start of the line that holds `at`.
fn lineStart(data: []const u8, at: usize) usize {
    return if (std.mem.findScalarLast(u8, data[0..at], '\n')) |newline| newline + 1 else 0;
}

/// The end of the line that holds the byte before `at`, after its newline.
fn lineEnd(data: []const u8, at: usize) usize {
    if (at > 0 and data[at - 1] == '\n') return at;
    return if (std.mem.findScalarPos(u8, data, at, '\n')) |newline| newline + 1 else data.len;
}

/// The start of the context before the line at `start`.
fn contextStart(data: []const u8, start: usize) usize {
    var at = start;
    for (0..context_lines) |_| {
        if (at == 0) break;
        at = lineStart(data, at - 1);
    }
    return at;
}

/// The end of the context after the line that ends at `end`.
fn contextEnd(data: []const u8, end: usize) usize {
    var at = end;
    for (0..context_lines) |_| {
        if (at == data.len) break;
        at = lineEnd(data, at + 1);
    }
    return at;
}

fn fail(
    ctx: tools.Context,
    arena: std.mem.Allocator,
    comptime fmt: []const u8, // ziglint-ignore: Z023
    args: anytype,
) error{InvalidEdit} {
    if (ctx.detail) |slot| {
        slot.* = arena.print(fmt, args) catch null;
    }
    return error.InvalidEdit;
}

const max_reported_lines = 8;

fn formatDuplicateError(
    arena: std.mem.Allocator,
    number: usize,
    data: []const u8,
    old: []const u8,
    first_pos: usize,
) std.mem.Allocator.Error![]const u8 {
    var count: usize = 0;
    var lines: [max_reported_lines]usize = undefined;
    var line_count: usize = 0;
    var cur_line: usize = 1;
    var prev_pos: usize = 0;
    var pos: ?usize = first_pos;
    while (pos) |at| {
        count += 1;
        cur_line += std.mem.countScalar(u8, data[prev_pos..at], '\n');
        prev_pos = at;
        if (line_count < max_reported_lines and (line_count == 0 or lines[line_count - 1] != cur_line)) {
            lines[line_count] = cur_line;
            line_count += 1;
        }
        pos = if (at + 1 < data.len) std.mem.findPos(u8, data, at + 1, old) else null;
    }

    var out: std.ArrayList(u8) = .empty;
    try out.print(arena, "edit {d}: old occurs {d} times in the file (", .{ number, count });
    try out.appendSlice(arena, if (line_count == 1) "line " else "lines ");
    for (lines[0..line_count], 0..) |ln, i| {
        if (i > 0) try out.appendSlice(arena, ", ");
        try out.print(arena, "{d}", .{ln});
    }
    if (count > line_count and line_count == max_reported_lines) {
        try out.appendSlice(arena, ", ...");
    }
    try out.appendSlice(arena, "); include more of the surrounding text");
    return out.items;
}

fn trimLine(line: []const u8) []const u8 {
    return std.mem.trim(u8, line, " \t\r");
}

fn formatNotFoundError(
    arena: std.mem.Allocator,
    number: usize,
    data: []const u8,
    old: []const u8,
) std.mem.Allocator.Error![]const u8 {
    var old_lines: std.ArrayList([]const u8) = .empty;
    var old_iter = std.mem.splitScalar(u8, old, '\n');
    var has_nonempty = false;
    while (old_iter.next()) |line| {
        const trimmed = trimLine(line);
        if (trimmed.len > 0) has_nonempty = true;
        try old_lines.append(arena, trimmed);
    }
    if (old_lines.items.len > 0 and old_lines.items[old_lines.items.len - 1].len == 0 and
        std.mem.endsWith(u8, old, "\n"))
    {
        _ = old_lines.pop();
    }

    if (has_nonempty and old_lines.items.len > 0) {
        var file_lines: std.ArrayList([]const u8) = .empty;
        var file_iter = std.mem.splitScalar(u8, data, '\n');
        while (file_iter.next()) |line| try file_lines.append(arena, line);

        if (file_lines.items.len >= old_lines.items.len) {
            const limit = file_lines.items.len - old_lines.items.len + 1;
            for (0..limit) |start_idx| {
                var matched = true;
                for (old_lines.items, 0..) |want, offset| {
                    if (!std.mem.eql(u8, trimLine(file_lines.items[start_idx + offset]), want)) {
                        matched = false;
                        break;
                    }
                }
                if (matched) {
                    return arena.print(
                        "edit {d}: old was not found in the file (matches at line {d} when ignoring " ++
                            "leading/trailing whitespace)",
                        .{ number, start_idx + 1 },
                    );
                }
            }
        }

        const anchor: ?[]const u8 = for (old_lines.items) |trimmed| {
            if (trimmed.len >= 6) break trimmed;
        } else null;
        if (anchor) |needle| {
            for (file_lines.items, 1..) |raw_line, line_no| {
                const trimmed = trimLine(raw_line);
                if (std.mem.find(u8, trimmed, needle) != null) {
                    const snippet = trimmed[0..@min(trimmed.len, 100)];
                    return arena.print(
                        "edit {d}: old was not found in the file (line {d} has similar text: {s})",
                        .{ number, line_no, snippet },
                    );
                }
            }
        }
    }
    return arena.print("edit {d}: old was not found in the file", .{number});
}

const testing = std.testing;

test "edit replaces text that occurs once" {
    var dir = try tools.TestDir.init();
    defer dir.deinit();
    const path = try dir.write("f.txt", "hello world");

    const edits = &.{.{ .old = "world", .new = "there" }};
    const result = dir.call("edit", .{ .path = path, .edits = edits });
    try testing.expect(!result.is_error);
    try testing.expectEqualStrings(try dir.arena().print("edited {s}: 1 edit(s)", .{path}), result.text);
    try testing.expectEqualStrings("hello there", try dir.read("f.txt"));
}

/// The numbered lines of the file `l1` to `l<count>`.
fn numbered(arena: std.mem.Allocator, count: usize) ![]const u8 {
    var text: std.ArrayList(u8) = .empty;
    for (1..count + 1) |number| try text.print(arena, "l{d}\n", .{number});
    return text.items;
}

/// The header rows of the hunks that `result` shows.
fn headers(arena: std.mem.Allocator, result: tools.Result) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    for (result.body) |part| if (part.title) |title| try out.append(arena, title);
    return out.items;
}

/// Formats `result`'s code-hunk body back into unified diff lines for assertions.
fn diffText(arena: std.mem.Allocator, result: tools.Result) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (result.body, 0..) |part, idx| {
        if (idx > 0) try out.appendSlice(arena, "\n\n");
        if (part.title) |title| try out.appendSlice(arena, title);
        const code = part.bundle.code() orelse continue;
        for (code.lines) |line| {
            const sign: u8 = if (line.change) |ch| switch (ch) {
                .added => '+',
                .removed => '-',
            } else ' ';
            try out.print(arena, "\n{c}{s}", .{ sign, line.text });
        }
    }
    return out.items;
}

test "the edit result counts the changed lines and shows them in a hunk with three lines of context" {
    var dir = try tools.TestDir.init();
    defer dir.deinit();
    const arena = dir.arena();
    const path = try dir.write("f.txt", try numbered(arena, 20));

    const result = dir.call("edit", .{ .path = path, .edits = &.{.{ .old = "l10", .new = "L10" }} });
    try testing.expect(!result.is_error);
    try testing.expectEqualStrings("+1/-1", try tools.content.plain(arena, result.summary));
    try testing.expectEqual(.added, result.summary[0].style.role);
    try testing.expectEqual(.removed, result.summary[result.summary.len - 1].style.role);
    try testing.expectEqualStrings(
        try arena.print(
            "{{\"path\":\"{s}\",\"added\":1,\"removed\":1,\"hunks\":[{{\"old_start\":7,\"new_start\":7," ++
                "\"old_lines\":7,\"new_lines\":7,\"lines\":[\" l7\",\" l8\",\" l9\",\"-l10\",\"+L10\",\" l11\",\" " ++
                "l12\",\" l13\"]}}]}}",
            .{path},
        ),
        result.details_json,
    );
    try testing.expectEqualStrings(
        "@@ -7,7 +7,7 @@\n l7\n l8\n l9\n-l10\n+L10\n l11\n l12\n l13",
        try diffText(arena, result),
    );
    const code = result.body[0].bundle.code().?;
    try testing.expectEqualStrings("txt", code.language);
    try testing.expectEqual(@as(?u32, 10), code.lines[3].number);
    try testing.expectEqual(tools.content.Code.Line.Change.removed, code.lines[3].change.?);
    try testing.expectEqual(@as(?u32, 10), code.lines[4].number);
    try testing.expectEqual(tools.content.Code.Line.Change.added, code.lines[4].change.?);
    try testing.expectEqualStrings(result.text, result.body[0].bundle.plain().?);
}

test "nearby edits share a hunk while distant edits get separate hunks" {
    var dir = try tools.TestDir.init();
    defer dir.deinit();
    const arena = dir.arena();
    const path = try dir.write("f.txt", try numbered(arena, 40));

    const edits = &.{
        .{ .old = "l30\n", .new = "C\n" },
        .{ .old = "l5\n", .new = "A\nA2\n" },
        .{ .old = "l9\n", .new = "B\n" },
    };
    const result = dir.call("edit", .{ .path = path, .edits = edits });
    try testing.expect(!result.is_error);
    try testing.expectEqualStrings("+4/-3", try tools.content.plain(arena, result.summary));
    try testing.expectEqualDeep(
        @as([]const []const u8, &.{ "@@ -2,11 +2,12 @@", "@@ -27,7 +28,7 @@" }),
        try headers(arena, result),
    );
    try testing.expectEqual(@as(usize, 2), result.body.len);
    try testing.expectEqualStrings("@@ -27,7 +28,7 @@", result.body[1].title.?);
    try testing.expectEqual(null, result.body[1].bundle.plain());
}

test "an edit at an end of the file has less context" {
    var dir = try tools.TestDir.init();
    defer dir.deinit();
    const arena = dir.arena();
    const path = try dir.write("f.txt", std.mem.trimEnd(u8, try numbered(arena, 10), "\n"));

    const edits = &.{ .{ .old = "l1\n", .new = "x\n" }, .{ .old = "l10", .new = "y" } };
    const result = dir.call("edit", .{ .path = path, .edits = edits });
    try testing.expect(!result.is_error);
    try testing.expectEqualDeep(
        @as([]const []const u8, &.{ "@@ -1,4 +1,4 @@", "@@ -7,4 +7,4 @@" }),
        try headers(arena, result),
    );
    try testing.expectStringEndsWith(try diffText(arena, result), "\n-l10\n+y");
}

test "an edit whose old text holds the lines around one change shows only that change" {
    var dir = try tools.TestDir.init();
    defer dir.deinit();
    const arena = dir.arena();
    const path = try dir.write("f.txt", "a\r\nb\r\nc\r\nd\r\ne\r\n");

    const result = dir.call("edit", .{ .path = path, .edits = &.{.{ .old = "b\r\nc\r\nd", .new = "b\r\nC\r\nd" }} });
    try testing.expect(!result.is_error);
    try testing.expectEqualStrings("+1/-1", try tools.content.plain(arena, result.summary));
    try testing.expectEqualStrings(
        "@@ -1,5 +1,5 @@\n a\n b\n-c\n+C\n d\n e",
        try diffText(arena, result),
    );
}

test "deleting a line's trailing newline merges with the next line in the hunk and updates line numbers" {
    var dir = try tools.TestDir.init();
    defer dir.deinit();
    const arena = dir.arena();
    const path = try dir.write("m.txt", "a\nb\nc\nd\ne\nf\ng\nh\ni\nj\n");

    const merged = dir.call("edit", .{
        .path = path,
        .edits = &.{
            .{ .old = "a\n", .new = "a" },
            .{ .old = "j", .new = "J" },
        },
    });
    try testing.expect(!merged.is_error);
    try testing.expectEqualStrings("ab\nc\nd\ne\nf\ng\nh\ni\nJ\n", try dir.read("m.txt"));
    try testing.expectEqualStrings("+2/-3", try tools.content.plain(arena, merged.summary));
    const shown = try diffText(arena, merged);
    try testing.expect(std.mem.find(u8, shown, "@@ -1,5 +1,4 @@\n-a\n-b\n+ab\n") != null);
    try testing.expect(std.mem.find(u8, shown, "@@ -7,4 +6,4 @@\n") != null);

    const partial = try dir.write("p.txt", "foo\nbar\n");
    const joined = dir.call("edit", .{ .path = partial, .edits = &.{.{ .old = "o\n", .new = "" }} });
    try testing.expectEqualStrings("fobar\n", try dir.read("p.txt"));
    try testing.expectEqualStrings("+1/-2", try tools.content.plain(arena, joined.summary));
    try testing.expectEqualStrings(
        "@@ -1,2 +1,1 @@\n-foo\n-bar\n+fobar",
        try diffText(arena, joined),
    );
}

test "edits match the original file, so two edits can swap text" {
    var dir = try tools.TestDir.init();
    defer dir.deinit();
    const path = try dir.write("f.txt", "abcdef");

    const edits = &.{
        .{ .old = "ab", .new = "cd" },
        .{ .old = "cd", .new = "ab" },
    };
    const result = dir.call("edit", .{ .path = path, .edits = edits });
    try testing.expect(!result.is_error);
    try testing.expectEqualStrings("cdabef", try dir.read("f.txt"));
}

test "edit rejects old text that is missing or occurs more than once and writes nothing" {
    var dir = try tools.TestDir.init();
    defer dir.deinit();
    const path = try dir.write("f.txt", "aaa b");

    const cases = [_]struct { []const u8, []const u8 }{
        .{ "c", "edit 2: old was not found in the file" },
        .{ "aa", "edit 2: old occurs 2 times in the file (line 1); include more of the surrounding text" },
    };
    for (cases) |case| {
        const edits = &.{ .{ .old = "b", .new = "x" }, .{ .old = case[0], .new = "x" } };
        const result = dir.call("edit", .{ .path = path, .edits = edits });
        try testing.expect(result.is_error);
        try testing.expectEqualStrings(case[1], result.text);
    }
    try testing.expectEqualStrings("aaa b", try dir.read("f.txt"));
}

test "edit diagnostics report duplicate line numbers, whitespace hints, and similar-line hints" {
    var dir = try tools.TestDir.init();
    defer dir.deinit();
    const path = try dir.write(
        "f.txt",
        "alpha\n    const count = 1;\n    return count;\nalpha\n    const total = 2;\nalpha\n",
    );

    const dup = dir.call("edit", .{ .path = path, .edits = &.{.{ .old = "alpha", .new = "beta" }} });
    try testing.expect(dup.is_error);
    try testing.expectEqualStrings(
        "edit 1: old occurs 3 times in the file (lines 1, 4, 6); include more of the surrounding text",
        dup.text,
    );

    const ws = dir.call("edit", .{
        .path = path,
        .edits = &.{.{ .old = "  const count = 1;\n  return count;", .new = "x" }},
    });
    try testing.expect(ws.is_error);
    try testing.expectEqualStrings(
        "edit 1: old was not found in the file (matches at line 2 when ignoring leading/trailing whitespace)",
        ws.text,
    );

    const drift = dir.call("edit", .{
        .path = path,
        .edits = &.{.{ .old = "    const count = 1;\n    return wrong;", .new = "x" }},
    });
    try testing.expect(drift.is_error);
    try testing.expectEqualStrings(
        "edit 1: old was not found in the file (line 2 has similar text: const count = 1;)",
        drift.text,
    );
}

test "edit rejects overlapping edits" {
    var dir = try tools.TestDir.init();
    defer dir.deinit();
    const path = try dir.write("f.txt", "abcdef");

    const pairs = [_][2][]const u8{ .{ "cdef", "abcd" }, .{ "abc", "ab" } };
    for (pairs) |pair| {
        const edits = &.{ .{ .old = pair[0], .new = "x" }, .{ .old = pair[1], .new = "y" } };
        const result = dir.call("edit", .{ .path = path, .edits = edits });
        try testing.expect(result.is_error);
        try testing.expectEqualStrings("edits 1 and 2 overlap", result.text);
    }
    try testing.expectEqualStrings("abcdef", try dir.read("f.txt"));
}

test "edit and write name the path they cannot open" {
    var dir = try tools.TestDir.init();
    defer dir.deinit();
    const missing = try dir.path("missing.txt");
    const under_file = try dir.path("f.txt/a.txt");
    _ = try dir.write("f.txt", "x");

    const edits = &.{.{ .old = "x", .new = "y" }};
    const edited = dir.call("edit", .{ .path = missing, .edits = edits });
    try testing.expectEqualStrings(try dir.arena().print("{s}: FileNotFound", .{missing}), edited.text);
    const written = dir.call("write", .{ .path = under_file, .content = "x" });
    try testing.expect(written.is_error);
    try testing.expectStringStartsWith(written.text, try dir.arena().print("{s}: ", .{under_file}));
}

/// The edited path and how many edits it makes.
pub fn renderCall(
    arena: std.mem.Allocator,
    ctx: tools.RenderContext,
    args: Args,
) std.mem.Allocator.Error!tools.content.Content {
    return tools.content.text(arena, ctx.path(args.path.value));
}

/// Renders added/removed counts for the summary and unified diff hunks as
/// `text/x-diff` for the body.
pub fn renderResult(
    arena: std.mem.Allocator,
    text: []const u8,
    data: Data,
) std.mem.Allocator.Error!tools.RenderedResult {
    const language = try tools.content.languageHint(arena, data.path);
    var parts: std.ArrayList(tools.content.Part) = .empty;
    for (data.hunks, 0..) |hunk, index| {
        const header = try arena.print(
            "@@ -{d},{d} +{d},{d} @@",
            .{ hunk.old_start, hunk.old_lines, hunk.new_start, hunk.new_lines },
        );
        var code_lines: std.ArrayList(tools.content.Code.Line) = .empty;
        var old_number = hunk.old_start;
        var new_number = hunk.new_start;
        for (hunk.lines) |raw_line| {
            if (raw_line.len == 0) continue;
            const kind = raw_line[0];
            const line_text = std.mem.trimEnd(u8, raw_line[1..], "\r");
            const change: ?tools.content.Code.Line.Change, const number: usize = switch (kind) {
                '-' => .{ .removed, old_number },
                '+' => .{ .added, new_number },
                else => .{ null, new_number },
            };
            old_number += @intFromBool(kind != '+');
            new_number += @intFromBool(kind != '-');
            try code_lines.append(arena, .{
                .number = @intCast(number),
                .text = line_text,
                .change = change,
            });
        }
        var part = try tools.content.codePart(
            arena,
            .{ .language = language, .lines = code_lines.items },
            if (index == 0) text else "",
        );
        part.title = header;
        try parts.append(arena, part);
    }
    const body = if (parts.items.len > 0) parts.items else try tools.content.plainBody(arena, text);
    return .{
        .summary = try tools.content.spans(arena, &.{
            .{ .text = try arena.print("+{d}", .{data.added}), .style = .{ .role = .added } },
            .{ .text = "/", .style = .{ .role = .muted } },
            .{ .text = try arena.print("-{d}", .{data.removed}), .style = .{ .role = .removed } },
        }),
        .body = body,
    };
}

fn lineCount(text: []const u8) usize {
    if (text.len == 0) return 0;
    const body = std.mem.cutSuffix(u8, text, "\n") orelse text;
    return std.mem.countScalar(u8, body, '\n') + 1;
}
