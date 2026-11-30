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
        start.* = std.mem.find(u8, data, old) orelse
            return fail(ctx, arena, "edit {d}: old was not found in the file", .{number});
        if (std.mem.findPos(u8, data, start.* + 1, old) != null) {
            return fail(
                ctx,
                arena,
                "edit {d}: old occurs more than once in the file; include more of the surrounding text",
                .{number},
            );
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
    var rows = std.mem.splitScalar(u8, try tools.content.plain(arena, result.expanded), '\n');
    while (rows.next()) |row| if (std.mem.startsWith(u8, row, "@@")) try out.append(arena, row);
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
        "@@ -7,7 +7,7 @@\n 7   l7\n 8   l8\n 9   l9\n10 - l10\n10 + L10\n11   l11\n12   l12\n13   l13",
        try tools.content.plain(arena, result.expanded),
    );
    var roles: std.ArrayList(tools.content.Role) = .empty;
    var prefix: std.ArrayList(u8) = .empty;
    for (result.expanded) |span| {
        if (span.style.prefix) {
            try prefix.appendSlice(arena, span.text);
        } else if (span.style.role != .normal) {
            try roles.append(arena, span.style.role);
        }
    }
    // The part that changed is bold: `l` and `L`.
    try testing.expectEqualSlices(tools.content.Role, &.{ .muted, .removed, .removed, .added, .added }, roles.items);
    try testing.expectEqualStrings(" 7    8    9   10 - 10 + 11   12   13   ", prefix.items);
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
    try testing.expect(std.mem.find(u8, try tools.content.plain(arena, result.expanded), "\n\n@@ -27") != null);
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
    try testing.expectStringEndsWith(try tools.content.plain(arena, result.expanded), "\n10 - l10\n10 + y");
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
        "@@ -1,5 +1,5 @@\n1   a\n2   b\n3 - c\n3 + C\n4   d\n5   e",
        try tools.content.plain(arena, result.expanded),
    );
}

/// The text of the bold spans of `result`.
fn boldTexts(arena: std.mem.Allocator, result: tools.Result) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    for (result.expanded) |span| if (span.style.bold) try out.append(arena, span.text);
    return out.items;
}

test "a changed line shows the part that changed in bold, when it pairs with one added line" {
    var dir = try tools.TestDir.init();
    defer dir.deinit();
    const arena = dir.arena();
    const path = try dir.write("f.txt", "a big dog\nx\n");

    const paired = dir.call("edit", .{ .path = path, .edits = &.{.{ .old = "big", .new = "red" }} });
    try testing.expectEqualDeep(@as([]const []const u8, &.{ "big", "red" }), try boldTexts(arena, paired));
    try testing.expectEqualStrings(
        "@@ -1,2 +1,2 @@\n1 - a big dog\n1 + a red dog\n2   x",
        try tools.content.plain(arena, paired.expanded),
    );

    const unpaired = dir.call(
        "edit",
        .{ .path = path, .edits = &.{.{ .old = "a red dog", .new = "a tan dog\nmore" }} },
    );
    try testing.expectEqual(@as(usize, 0), (try boldTexts(arena, unpaired)).len);

    // Multi-byte UTF-8 pairs sharing lead or continuation bytes stay valid UTF-8.
    const utf8 = try dir.write("u.txt", "café a→b\nfoo\nbar\n");
    const u_res = dir.call("edit", .{ .path = utf8, .edits = &.{.{ .old = "café a→b", .new = "cafè a⇒b" }} });
    for (u_res.expanded) |span| try testing.expect(std.unicode.utf8ValidateSlice(span.text));
    try testing.expectEqualDeep(@as([]const []const u8, &.{ "é a→", "è a⇒" }), try boldTexts(arena, u_res));

    // Equal-length multi-line paired run highlights each pair.
    const multi = dir.call("edit", .{ .path = utf8, .edits = &.{.{ .old = "foo\nbar", .new = "fXo\nbYr" }} });
    try testing.expectEqualDeep(@as([]const []const u8, &.{ "o", "a", "X", "Y" }), try boldTexts(arena, multi));

    // Pure mid-line insertion highlights the inserted text on the added line only.
    const ins = dir.call("edit", .{ .path = utf8, .edits = &.{.{ .old = "fXo", .new = "fXXo" }} });
    try testing.expectEqualDeep(@as([]const []const u8, &.{"X"}), try boldTexts(arena, ins));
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
    const shown = try tools.content.plain(arena, merged.expanded);
    try testing.expect(std.mem.find(u8, shown, "@@ -1,5 +1,4 @@\n 1 - a\n 2 - b\n 1 + ab\n") != null);
    try testing.expect(std.mem.find(u8, shown, "@@ -7,4 +6,4 @@\n") != null);

    const partial = try dir.write("p.txt", "foo\nbar\n");
    const joined = dir.call("edit", .{ .path = partial, .edits = &.{.{ .old = "o\n", .new = "" }} });
    try testing.expectEqualStrings("fobar\n", try dir.read("p.txt"));
    try testing.expectEqualStrings("+1/-2", try tools.content.plain(arena, joined.summary));
    try testing.expectEqualStrings(
        "@@ -1,2 +1,1 @@\n1 - foo\n2 - bar\n1 + fobar",
        try tools.content.plain(arena, joined.expanded),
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
        .{ "aa", "edit 2: old occurs more than once in the file; include more of the surrounding text" },
    };
    for (cases) |case| {
        const edits = &.{ .{ .old = "b", .new = "x" }, .{ .old = case[0], .new = "x" } };
        const result = dir.call("edit", .{ .path = path, .edits = edits });
        try testing.expect(result.is_error);
        try testing.expectEqualStrings(case[1], result.text);
    }
    try testing.expectEqualStrings("aaa b", try dir.read("f.txt"));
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

/// Renders added/removed counts for the summary and line-numbered hunks when
/// expanded.
pub fn renderResult(arena: std.mem.Allocator, _: []const u8, data: Data) std.mem.Allocator.Error!tools.RenderedResult {
    var last_line: usize = 0;
    for (data.hunks) |hunk| {
        last_line = @max(last_line, hunk.old_start + hunk.old_lines -| 1, hunk.new_start + hunk.new_lines -| 1);
    }
    const width = std.fmt.count("{d}", .{last_line});
    var spans: std.ArrayList(tools.content.Span) = .empty;
    for (data.hunks, 0..) |hunk, index| {
        if (index > 0) try spans.append(arena, .{ .text = "\n\n" });
        const header = try arena.print(
            "@@ -{d},{d} +{d},{d} @@",
            .{ hunk.old_start, hunk.old_lines, hunk.new_start, hunk.new_lines },
        );
        try spans.append(arena, .{ .text = header, .style = .{ .role = .muted } });
        const partners = try partnersOf(arena, hunk.lines);
        var old_number = hunk.old_start;
        var new_number = hunk.new_start;
        for (hunk.lines, partners) |line, partner| {
            if (line.len == 0) continue;
            const role: tools.content.Role, const number = switch (line[0]) {
                '-' => .{ .removed, old_number },
                '+' => .{ .added, new_number },
                else => .{ .normal, new_number },
            };
            old_number += @intFromBool(line[0] != '+');
            new_number += @intFromBool(line[0] != '-');
            try spans.appendSlice(arena, &.{
                .{ .text = "\n" },
                .{
                    .text = try arena.print("{d: >[1]} ", .{ number, width }),
                    .style = .{ .role = .muted, .prefix = true },
                },
                .{ .text = try arena.print("{c} ", .{line[0]}), .style = .{ .role = role, .prefix = true } },
            });
            const text = std.mem.trimEnd(u8, line[1..], "\r");
            const other = if (partner) |at| std.mem.trimEnd(u8, hunk.lines[at][1..], "\r") else "";
            const same = if (partner != null) shared(text, other) else .{ 0, 0 };
            if (same[0] + same[1] == 0) {
                try spans.append(arena, .{ .text = text, .style = .{ .role = role } });
                continue;
            }
            const parts = [_]tools.content.Span{
                .{ .text = text[0..same[0]], .style = .{ .role = role } },
                .{ .text = text[same[0] .. text.len - same[1]], .style = .{ .role = role, .bold = true } },
                .{ .text = text[text.len - same[1] ..], .style = .{ .role = role } },
            };
            for (parts) |part| if (part.text.len > 0) try spans.append(arena, part);
        }
    }
    return .{
        .summary = try tools.content.spans(arena, &.{
            .{ .text = try arena.print("+{d}", .{data.added}), .style = .{ .role = .added } },
            .{ .text = "/", .style = .{ .role = .muted } },
            .{ .text = try arena.print("-{d}", .{data.removed}), .style = .{ .role = .removed } },
        }),
        .expanded = spans.items,
    };
}

/// For each line, the line it pairs with: in a run of removed lines that
/// the same count of added lines follows, each removed line and the added
/// line at its place.
fn partnersOf(arena: std.mem.Allocator, lines: []const []const u8) std.mem.Allocator.Error![]const ?usize {
    const out = try arena.alloc(?usize, lines.len);
    @memset(out, null);
    var at: usize = 0;
    while (at < lines.len) {
        const removed = run(lines, at, '-');
        const added = run(lines, at + removed, '+');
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

fn run(lines: []const []const u8, start: usize, sign: u8) usize {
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

fn lineCount(text: []const u8) usize {
    if (text.len == 0) return 0;
    const body = std.mem.cutSuffix(u8, text, "\n") orelse text;
    return std.mem.countScalar(u8, body, '\n') + 1;
}
