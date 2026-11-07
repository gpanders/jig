const std = @import("std");
const tools = @import("../tools.zig");
const schema = @import("schema.zig");

pub const definition = .{
    .name = "edit",
    .description =
    \\Replace text in an existing file. pos is a 0-based byte offset in the file as
    \\it is on disk; take it from the OFFSET column of read output. The bytes at
    \\pos with the length of old must equal old; an empty old inserts new at pos.
    \\Changes must not overlap. Nothing is written when any change fails.
    ,
    .Args = Args,
    .execute = execute,
};

pub const Change = struct {
    pos: schema.Integer(.{ .description = "0-based byte offset in the file.", .min = 0 }),
    old: schema.String(.{ .description = "Text expected at pos; empty inserts." }),
    new: schema.String(.{ .description = "Replacement text." }),
};

pub const Args = struct {
    path: schema.String(.{ .description = "File path, relative to the working directory or absolute." }),
    changes: schema.Array(Change, .{ .description = "Changes to apply, in any order.", .min_items = 1 }),
};

pub const Output = struct {
    /// The text the model sees.
    text: []const u8,
    /// The changes in file order.
    hunks: []const Hunk,
};

pub const Hunk = struct {
    /// 1-based line of the change in the file before the edit.
    line: usize,
    old: []const u8,
    new: []const u8,
};

pub fn execute(ctx: tools.Context, arena: std.mem.Allocator, args: Args) !Output {
    const path = args.path.value;
    const changes = args.changes.items;
    const data = std.Io.Dir.cwd().readFileAlloc(ctx.io, path, arena, .limited(tools.max_file_bytes)) catch |err| return tools.pathError(ctx, arena, path, err);

    for (changes, 0..) |change, index| {
        const at: usize = @intCast(change.pos.value);
        if (at > data.len) {
            return fail(ctx, arena, "change {d}: pos {d} is beyond the end of the file (length {d})", .{ index + 1, at, data.len });
        }
        const old = change.old.value;
        if (old.len == 0 and at < data.len and data[at] & 0xC0 == 0x80) {
            return fail(ctx, arena, "change {d}: pos {d} is inside a UTF-8 character", .{ index + 1, at });
        }
        if (at + old.len > data.len or !std.mem.eql(u8, data[at..][0..old.len], old)) {
            const found = data[at..@min(data.len, at + 200)];
            const first = std.mem.indexOf(u8, data, old);
            const once = if (first) |pos| std.mem.indexOfPos(u8, data, pos + 1, old) == null else false;
            const hint = if (once) try std.fmt.allocPrint(arena, "; old occurs once, at pos {d}", .{first.?}) else "";
            return fail(ctx, arena, "change {d} does not match the file contents; found at pos {d}: \"{s}\"{s}", .{ index + 1, at, found, hint });
        }
    }

    const order = try arena.alloc(usize, changes.len);
    for (order, 0..) |*slot, index| slot.* = index;
    std.mem.sort(usize, order, changes, struct {
        fn lower(list: []const Change, a: usize, b: usize) bool {
            return list[a].pos.value < list[b].pos.value;
        }
    }.lower);
    var size = data.len;
    for (order, 0..) |index, rank| {
        const change = changes[index];
        if (rank > 0) {
            const before = order[rank - 1];
            const previous = changes[before];
            const first = @min(before, index) + 1;
            const second = @max(before, index) + 1;
            if (previous.pos.value == change.pos.value) {
                return fail(ctx, arena, "changes {d} and {d} both start at pos {d}", .{ first, second, change.pos.value });
            }
            if (previous.pos.value + @as(i64, @intCast(previous.old.value.len)) > change.pos.value) {
                return fail(ctx, arena, "changes {d} and {d} overlap", .{ first, second });
            }
        }
        size = size - change.old.value.len + change.new.value.len;
    }

    var content: std.ArrayList(u8) = try .initCapacity(arena, size);
    const hunks = try arena.alloc(Hunk, changes.len);
    var cursor: usize = 0;
    var line: usize = 1;
    var counted: usize = 0;
    for (order, hunks) |index, *hunk| {
        const change = changes[index];
        const at: usize = @intCast(change.pos.value);
        line += std.mem.countScalar(u8, data[counted..at], '\n');
        counted = at;
        hunk.* = .{ .line = line, .old = change.old.value, .new = change.new.value };
        content.appendSliceAssumeCapacity(data[cursor..at]);
        content.appendSliceAssumeCapacity(change.new.value);
        cursor = at + change.old.value.len;
    }
    content.appendSliceAssumeCapacity(data[cursor..]);

    tools.replaceFile(ctx.io, arena, std.Io.Dir.cwd(), path, content.items) catch |err| return tools.pathError(ctx, arena, path, err);
    return .{
        .text = try std.fmt.allocPrint(arena, "edited {s}: {d} change(s)", .{ path, changes.len }),
        .hunks = hunks,
    };
}

fn fail(ctx: tools.Context, arena: std.mem.Allocator, comptime fmt: []const u8, args: anytype) error{InvalidChange} {
    if (ctx.detail) |slot| {
        slot.* = std.fmt.allocPrint(arena, fmt, args) catch null;
    }
    return error.InvalidChange;
}

const testing = std.testing;

test "edit replaces bytes at a position" {
    var dir = try tools.TestDir.init();
    defer dir.deinit();
    const path = try dir.write("f.txt", "hello world");

    const changes = &.{.{ .pos = @as(u32, 6), .old = "world", .new = "there" }};
    const result = dir.call("edit", .{ .path = path, .changes = changes });
    try testing.expect(!result.is_error);
    try testing.expectEqualStrings(try std.fmt.allocPrint(dir.arena(), "edited {s}: 1 change(s)", .{path}), result.text);
    try testing.expectEqualStrings("hello there", try dir.read("f.txt"));
}

test "the expanded edit result shows each change by line number as removed and added lines" {
    var dir = try tools.TestDir.init();
    defer dir.deinit();
    const path = try dir.write("f.txt", "one\ntwo\r\nthree\n");

    const changes = &.{
        .{ .pos = @as(u32, 9), .old = "three\n", .new = "3" },
        .{ .pos = @as(u32, 4), .old = "two\r\n", .new = "2\r\n2b\r\n" },
        .{ .pos = @as(u32, 15), .old = "", .new = "four" },
    };
    const result = dir.call("edit", .{ .path = path, .changes = changes });
    try testing.expect(!result.is_error);
    try testing.expectEqualStrings(
        "line 2\n-two\n+2\n+2b\nline 3\n-three\n+3\nline 4\n+four",
        try tools.content.plain(dir.arena(), result.expanded),
    );
}

test "edit applies several changes from the original positions" {
    var dir = try tools.TestDir.init();
    defer dir.deinit();
    const path = try dir.write("f.txt", "abcdef");

    const changes = &.{
        .{ .pos = @as(u32, 0), .old = "ab", .new = "XY" },
        .{ .pos = @as(u32, 4), .old = "ef", .new = "Z" },
    };
    const result = dir.call("edit", .{ .path = path, .changes = changes });
    try testing.expect(!result.is_error);
    try testing.expectEqualStrings("XYcdZ", try dir.read("f.txt"));
}

test "edit inserts with an empty old at start, middle and end" {
    var dir = try tools.TestDir.init();
    defer dir.deinit();
    const path = try dir.write("ins.txt", "abc");

    const changes = &.{
        .{ .pos = @as(u32, 1), .old = "", .new = "X" },
        .{ .pos = @as(u32, 0), .old = "", .new = "0" },
        .{ .pos = @as(u32, 3), .old = "", .new = "Z" },
    };
    const result = dir.call("edit", .{ .path = path, .changes = changes });
    try testing.expect(!result.is_error);
    try testing.expectEqualStrings("0aXbcZ", try dir.read("ins.txt"));
}

test "edit mismatch reports the found text, names the one position of old and writes nothing" {
    var dir = try tools.TestDir.init();
    defer dir.deinit();
    const path = try dir.write("f.txt", "hello world");

    const changes = &.{.{ .pos = @as(u32, 6), .old = "there", .new = "x" }};
    const result = dir.call("edit", .{ .path = path, .changes = changes });
    try testing.expect(result.is_error);
    try testing.expect(std.mem.indexOf(u8, result.text, "change 1") != null);
    try testing.expect(std.mem.indexOf(u8, result.text, "does not match") != null);
    try testing.expect(std.mem.indexOf(u8, result.text, "\"world\"") != null);
    try testing.expect(std.mem.indexOf(u8, result.text, "occurs") == null);

    const moved = &.{.{ .pos = @as(u32, 0), .old = "world", .new = "x" }};
    const hinted = dir.call("edit", .{ .path = path, .changes = moved });
    try testing.expect(hinted.is_error);
    try testing.expectStringEndsWith(hinted.text, "; old occurs once, at pos 6");
    try testing.expectEqualStrings("hello world", try dir.read("f.txt"));
}

test "edit rejects an insert inside a UTF-8 character" {
    var dir = try tools.TestDir.init();
    defer dir.deinit();
    const path = try dir.write("f.txt", "h\u{e9}llo");

    const changes = &.{.{ .pos = @as(u32, 2), .old = "", .new = "x" }};
    const result = dir.call("edit", .{ .path = path, .changes = changes });
    try testing.expect(result.is_error);
    try testing.expectEqualStrings("change 1: pos 2 is inside a UTF-8 character", result.text);
    try testing.expectEqualStrings("h\u{e9}llo", try dir.read("f.txt"));
}

test "edit rejects overlapping changes" {
    var dir = try tools.TestDir.init();
    defer dir.deinit();
    const path = try dir.write("f.txt", "abcdef");

    const changes = &.{
        .{ .pos = @as(u32, 0), .old = "abcdef", .new = "" },
        .{ .pos = @as(u32, 1), .old = "bcdef", .new = "y" },
    };
    const result = dir.call("edit", .{ .path = path, .changes = changes });
    try testing.expect(result.is_error);
    try testing.expect(std.mem.indexOf(u8, result.text, "overlap") != null);
    try testing.expectEqualStrings("abcdef", try dir.read("f.txt"));
}

test "edit rejects two changes at the same position" {
    var dir = try tools.TestDir.init();
    defer dir.deinit();
    const path = try dir.write("f.txt", "abc");

    const changes = &.{
        .{ .pos = @as(u32, 2), .old = "", .new = "x" },
        .{ .pos = @as(u32, 2), .old = "", .new = "y" },
    };
    const result = dir.call("edit", .{ .path = path, .changes = changes });
    try testing.expect(result.is_error);
    try testing.expect(std.mem.indexOf(u8, result.text, "pos 2") != null);
    try testing.expectEqualStrings("abc", try dir.read("f.txt"));
}

test "edit and write name the path they cannot open" {
    var dir = try tools.TestDir.init();
    defer dir.deinit();
    const missing = try dir.path("missing.txt");
    const under_file = try dir.path("f.txt/a.txt");
    _ = try dir.write("f.txt", "x");

    const changes = &.{.{ .pos = @as(u32, 0), .old = "", .new = "x" }};
    const edited = dir.call("edit", .{ .path = missing, .changes = changes });
    try testing.expectEqualStrings(try std.fmt.allocPrint(dir.arena(), "{s}: FileNotFound", .{missing}), edited.text);
    const written = dir.call("write", .{ .path = under_file, .content = "x" });
    try testing.expect(written.is_error);
    try testing.expectStringStartsWith(written.text, try std.fmt.allocPrint(dir.arena(), "{s}: ", .{under_file}));
}

test "edit rejects a position beyond the end of the file" {
    var dir = try tools.TestDir.init();
    defer dir.deinit();
    const path = try dir.write("f.txt", "abc");

    const changes = &.{.{ .pos = @as(u32, 99), .old = "", .new = "x" }};
    const result = dir.call("edit", .{ .path = path, .changes = changes });
    try testing.expect(result.is_error);
    try testing.expect(std.mem.indexOf(u8, result.text, "99") != null);
    try testing.expectEqualStrings("abc", try dir.read("f.txt"));
}

/// The edited path and how many changes it takes.
pub fn renderCall(arena: std.mem.Allocator, args: Args) std.mem.Allocator.Error!tools.content.Content {
    const line = try std.fmt.allocPrint(arena, "{s} ({d} change(s))", .{ args.path.value, args.changes.items.len });
    return tools.content.callLine(arena, definition.name, line);
}

const red = 1;
const green = 2;

/// Once expanded, each change as its line number, the removed lines and the added lines.
pub fn renderResult(arena: std.mem.Allocator, output: Output) std.mem.Allocator.Error!tools.Rendered {
    var spans: std.ArrayList(tools.content.Span) = .empty;
    for (output.hunks) |hunk| {
        const separator = if (spans.items.len == 0) "" else "\n";
        const header = try std.fmt.allocPrint(arena, "{s}line {d}", .{ separator, hunk.line });
        try spans.append(arena, .{ .text = header, .style = .{ .bold = true } });
        try appendLines(arena, &spans, "\n-", hunk.old, red);
        try appendLines(arena, &spans, "\n+", hunk.new, green);
    }
    return .{ .expanded = spans.items };
}

fn appendLines(arena: std.mem.Allocator, spans: *std.ArrayList(tools.content.Span), prefix: []const u8, text: []const u8, color: u8) std.mem.Allocator.Error!void {
    if (text.len == 0) {
        return;
    }
    var lines = std.mem.splitScalar(u8, std.mem.cutSuffix(u8, text, "\n") orelse text, '\n');
    while (lines.next()) |line| {
        const shown = try std.mem.concat(arena, u8, &.{ prefix, std.mem.trimEnd(u8, line, "\r") });
        try spans.append(arena, .{ .text = shown, .style = .{ .color = color } });
    }
}
