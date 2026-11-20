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
    /// The text the model sees.
    text: []const u8,
    path: []const u8,
    /// The edits in file order.
    hunks: []const Hunk,
};

/// What `resultData` gives for an edit.
pub const Data = struct {
    path: []const u8,
    added: usize,
    removed: usize,
    /// The edits in file order.
    hunks: []const Hunk,
};

/// The path edited, how many lines the edits add and remove, and the edits.
pub fn resultData(_: std.mem.Allocator, output: Output) std.mem.Allocator.Error!Data {
    var result: Data = .{ .path = output.path, .added = 0, .removed = 0, .hunks = output.hunks };
    for (output.hunks) |hunk| {
        result.added += lineCount(hunk.new);
        result.removed += lineCount(hunk.old);
    }
    return result;
}

pub const Hunk = struct {
    /// 1-based line of the edit in the file before the call.
    line: usize,
    old: []const u8,
    new: []const u8,
};

pub fn execute(ctx: tools.Context, arena: std.mem.Allocator, args: Args) !Output {
    const path = args.path.value;
    const edits = args.edits.items;
    try tools.permit(ctx, arena, .read, path);
    try tools.permit(ctx, arena, .write, path);
    var target = tools.Target.init(ctx.io, arena, path) catch |err| return tools.pathError(ctx, arena, path, err);
    defer target.deinit(ctx.io);
    try tools.permit(ctx, arena, .read, target.path);
    try tools.permit(ctx, arena, .write, target.path);
    target.open(ctx.io) catch |err| return tools.pathError(ctx, arena, path, err);
    if (target.old == null) return tools.pathError(ctx, arena, path, error.FileNotFound);
    const data = target.read(ctx.io, arena, .limited(tools.max_file_bytes)) catch |err| return tools.pathError(ctx, arena, path, err);

    const starts = try arena.alloc(usize, edits.len);
    for (edits, starts, 1..) |edit, *start, number| {
        const old = edit.old.value;
        start.* = std.mem.indexOf(u8, data, old) orelse
            return fail(ctx, arena, "edit {d}: old was not found in the file", .{number});
        if (std.mem.indexOfPos(u8, data, start.* + 1, old) != null) {
            return fail(ctx, arena, "edit {d}: old occurs more than once in the file; include more of the surrounding text", .{number});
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
                return fail(ctx, arena, "edits {d} and {d} overlap", .{ @min(before, index) + 1, @max(before, index) + 1 });
            }
        }
        size = size - edits[index].old.value.len + edits[index].new.value.len;
    }

    var content: std.ArrayList(u8) = try .initCapacity(arena, size);
    const hunks = try arena.alloc(Hunk, edits.len);
    var cursor: usize = 0;
    var line: usize = 1;
    for (order, hunks) |index, *hunk| {
        const edit = edits[index];
        const at = starts[index];
        line += std.mem.countScalar(u8, data[cursor..at], '\n');
        hunk.* = .{ .line = line, .old = edit.old.value, .new = edit.new.value };
        content.appendSliceAssumeCapacity(data[cursor..at]);
        content.appendSliceAssumeCapacity(edit.new.value);
        cursor = at + edit.old.value.len;
        line += std.mem.countScalar(u8, edit.old.value, '\n');
    }
    content.appendSliceAssumeCapacity(data[cursor..]);

    target.replace(ctx.io, content.items) catch |err| return tools.pathError(ctx, arena, path, err);
    if (ctx.known) |known| known.recordNow(ctx.io, path) catch {};
    return .{
        .text = try std.fmt.allocPrint(arena, "edited {s}: {d} edit(s)", .{ path, edits.len }),
        .path = path,
        .hunks = hunks,
    };
}

fn fail(ctx: tools.Context, arena: std.mem.Allocator, comptime fmt: []const u8, args: anytype) error{InvalidEdit} {
    if (ctx.detail) |slot| {
        slot.* = std.fmt.allocPrint(arena, fmt, args) catch null;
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
    try testing.expectEqualStrings(try std.fmt.allocPrint(dir.arena(), "edited {s}: 1 edit(s)", .{path}), result.text);
    try testing.expectEqualStrings("hello there", try dir.read("f.txt"));
}

test "the edit result counts the added and removed lines and shows each edit as numbered removed and added lines" {
    var dir = try tools.TestDir.init();
    defer dir.deinit();
    const path = try dir.write("f.txt", "one\ntwo\r\nthree\n");

    const edits = &.{
        .{ .old = "three\n", .new = "3" },
        .{ .old = "two\r\n", .new = "2\r\n2b\r\n" },
    };
    const result = dir.call("edit", .{ .path = path, .edits = edits });
    try testing.expect(!result.is_error);
    try testing.expectEqualStrings("+3/-2", try tools.content.plain(dir.arena(), result.summary));
    try testing.expectEqualStrings(try std.fmt.allocPrint(dir.arena(), "{{\"path\":\"{s}\",\"added\":3,\"removed\":2,\"hunks\":[{{\"line\":2,\"old\":\"two\\r\\n\",\"new\":\"2\\r\\n2b\\r\\n\"}},{{\"line\":3,\"old\":\"three\\n\",\"new\":\"3\"}}]}}", .{path}), result.details_json);
    try testing.expectEqual(.added, result.summary[0].style.role);
    try testing.expectEqual(.removed, result.summary[result.summary.len - 1].style.role);
    try testing.expectEqualStrings(
        "2 - two\n2 + 2\n3 + 2b\n\n3 - three\n3 + 3",
        try tools.content.plain(dir.arena(), result.expanded),
    );
    // The numbers and the signs are a gutter, which a selection leaves out.
    var roles: std.ArrayList(tools.content.Role) = .empty;
    var gutter: std.ArrayList(u8) = .empty;
    for (result.expanded) |span| {
        if (span.style.gutter) {
            try gutter.appendSlice(dir.arena(), span.text);
        } else if (span.style.role != .normal) {
            try roles.append(dir.arena(), span.style.role);
        }
    }
    try testing.expectEqualSlices(tools.content.Role, &.{ .removed, .added, .added, .removed, .added }, roles.items);
    try testing.expectEqualStrings("2 - 2 + 3 + 3 - 3 + ", gutter.items);
}

test "the edit result lines up line numbers of different widths" {
    var dir = try tools.TestDir.init();
    defer dir.deinit();
    const path = try dir.write("f.txt", "1\n2\n3\n4\n5\n6\n7\n8\nnine\nten\n");

    const result = dir.call("edit", .{ .path = path, .edits = &.{.{ .old = "nine\nten\n", .new = "9\n10\n" }} });
    try testing.expect(!result.is_error);
    try testing.expectEqualStrings(
        " 9 - nine\n10 - ten\n 9 + 9\n10 + 10",
        try tools.content.plain(dir.arena(), result.expanded),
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
    try testing.expectEqualStrings(try std.fmt.allocPrint(dir.arena(), "{s}: FileNotFound", .{missing}), edited.text);
    const written = dir.call("write", .{ .path = under_file, .content = "x" });
    try testing.expect(written.is_error);
    try testing.expectStringStartsWith(written.text, try std.fmt.allocPrint(dir.arena(), "{s}: ", .{under_file}));
}

/// The edited path and how many edits it makes.
pub fn renderCall(
    arena: std.mem.Allocator,
    ctx: tools.RenderContext,
    args: Args,
) std.mem.Allocator.Error!tools.content.Content {
    return tools.content.text(arena, ctx.path(args.path.value));
}

/// How many lines the edits add and remove, and once expanded each edit as
/// numbered removed and added lines.
pub fn renderResult(arena: std.mem.Allocator, _: []const u8, data: Data) std.mem.Allocator.Error!tools.RenderedResult {
    var spans: std.ArrayList(tools.content.Span) = .empty;
    var last_line: usize = 0;
    for (data.hunks) |hunk| {
        last_line = @max(last_line, hunk.line + @max(lineCount(hunk.old), lineCount(hunk.new)) -| 1);
    }
    const width = std.fmt.count("{d}", .{last_line});
    for (data.hunks) |hunk| {
        if (spans.items.len > 0) {
            try spans.append(arena, .{ .text = "\n\n" });
        }
        try appendLines(arena, &spans, hunk.line, width, "-", hunk.old, .removed);
        try appendLines(arena, &spans, hunk.line, width, "+", hunk.new, .added);
    }
    return .{
        .summary = try tools.content.spans(arena, &.{
            .{ .text = try std.fmt.allocPrint(arena, "+{d}", .{data.added}), .style = .{ .role = .added } },
            .{ .text = "/", .style = .{ .role = .muted } },
            .{ .text = try std.fmt.allocPrint(arena, "-{d}", .{data.removed}), .style = .{ .role = .removed } },
        }),
        .expanded = spans.items,
    };
}

fn lineCount(text: []const u8) usize {
    if (text.len == 0) return 0;
    const body = std.mem.cutSuffix(u8, text, "\n") orelse text;
    return std.mem.countScalar(u8, body, '\n') + 1;
}

/// Each line of `text` as its number from `first`, right-aligned in `width`,
/// the sign and the line.
fn appendLines(arena: std.mem.Allocator, spans: *std.ArrayList(tools.content.Span), first: usize, width: usize, sign: []const u8, text: []const u8, role: tools.content.Role) std.mem.Allocator.Error!void {
    if (text.len == 0) {
        return;
    }
    var number = first;
    var lines = std.mem.splitScalar(u8, std.mem.cutSuffix(u8, text, "\n") orelse text, '\n');
    while (lines.next()) |line| : (number += 1) {
        const lead = if (spans.items.len == 0 or std.mem.endsWith(u8, spans.items[spans.items.len - 1].text, "\n")) "" else "\n";
        if (lead.len > 0) try spans.append(arena, .{ .text = lead });
        try spans.append(arena, .{ .text = try std.fmt.allocPrint(arena, "{d: >[1]} ", .{ number, width }), .style = .{ .role = .muted, .gutter = true } });
        try spans.append(arena, .{ .text = try std.mem.concat(arena, u8, &.{ sign, " " }), .style = .{ .role = role, .gutter = true } });
        try spans.append(arena, .{ .text = std.mem.trimEnd(u8, line, "\r"), .style = .{ .role = role } });
    }
}
