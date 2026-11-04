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
};

pub fn execute(ctx: tools.Context, arena: std.mem.Allocator, args: Args) !Output {
    const path = args.path.value;
    const changes = args.changes.items;
    const data = try std.Io.Dir.cwd().readFileAlloc(ctx.io, path, arena, .limited(tools.max_file_bytes));

    for (changes, 0..) |change, index| {
        const at: usize = @intCast(change.pos.value);
        if (at > data.len) return fail(ctx, arena, "change {d}: pos {d} is beyond the end of the file (length {d})", .{ index + 1, at, data.len });
        const old = change.old.value;
        if (at + old.len > data.len or !std.mem.eql(u8, data[at..][0..old.len], old)) {
            const found = data[at..@min(data.len, at + 200)];
            return fail(ctx, arena, "change {d} does not match the file contents; found at pos {d}: \"{s}\"", .{ index + 1, at, found });
        }
    }

    for (changes, 0..) |a, i| {
        for (changes[i + 1 ..], i + 1..) |b, j| {
            if (a.pos.value == b.pos.value) return fail(ctx, arena, "changes {d} and {d} both start at pos {d}", .{ i + 1, j + 1, a.pos.value });
            if (a.pos.value < b.pos.value + @as(i64, @intCast(b.old.value.len)) and b.pos.value < a.pos.value + @as(i64, @intCast(a.old.value.len))) {
                return fail(ctx, arena, "changes {d} and {d} overlap", .{ i + 1, j + 1 });
            }
        }
    }

    var content: std.ArrayList(u8) = .empty;
    try content.appendSlice(arena, data);
    const sorted = try arena.dupe(Change, changes);
    std.mem.sort(Change, sorted, {}, struct {
        fn higher(_: void, a: Change, b: Change) bool {
            return a.pos.value > b.pos.value;
        }
    }.higher);
    for (sorted) |change| {
        try content.replaceRange(arena, @intCast(change.pos.value), change.old.value.len, change.new.value);
    }

    try tools.replaceFile(ctx.io, arena, std.Io.Dir.cwd(), path, content.items);
    return .{ .text = try std.fmt.allocPrint(arena, "edited {s}: {d} change(s)", .{ path, changes.len }) };
}

fn fail(ctx: tools.Context, arena: std.mem.Allocator, comptime fmt: []const u8, args: anytype) anyerror {
    if (ctx.detail) |slot| slot.* = std.fmt.allocPrint(arena, fmt, args) catch null;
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

test "edit mismatch reports the found text and writes nothing" {
    var dir = try tools.TestDir.init();
    defer dir.deinit();
    const path = try dir.write("f.txt", "hello world");

    const changes = &.{.{ .pos = @as(u32, 6), .old = "there", .new = "x" }};
    const result = dir.call("edit", .{ .path = path, .changes = changes });
    try testing.expect(result.is_error);
    try testing.expect(std.mem.indexOf(u8, result.text, "change 1") != null);
    try testing.expect(std.mem.indexOf(u8, result.text, "does not match") != null);
    try testing.expect(std.mem.indexOf(u8, result.text, "\"world\"") != null);
    try testing.expectEqualStrings("hello world", try dir.read("f.txt"));
}

test "edit rejects overlapping changes" {
    var dir = try tools.TestDir.init();
    defer dir.deinit();
    const path = try dir.write("f.txt", "abcdef");

    const changes = &.{
        .{ .pos = @as(u32, 0), .old = "abc", .new = "x" },
        .{ .pos = @as(u32, 1), .old = "bcd", .new = "y" },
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

/// Nothing: the call line says what changed.
pub fn renderResult(arena: std.mem.Allocator, output: Output) std.mem.Allocator.Error!tools.content.Content {
    _ = arena;
    _ = output;
    return &.{};
}
