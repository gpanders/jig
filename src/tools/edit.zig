const std = @import("std");
const tools = @import("../tools.zig");

pub const definition = .{
    .name = "edit",
    .description =
    \\Replace text in existing files. pos is a 0-based byte offset in the file as
    \\it is on disk; take it from the OFFSET column of read output. The bytes at
    \\pos with the length of old must equal old; an empty old inserts new at pos.
    \\Changes in one file must not overlap. All changes are validated first and
    \\nothing is written when any change fails.
    ,
    .Args = Args,
    .run = run,
};

pub const Change = struct {
    pos: u32,
    old: []const u8,
    new: []const u8,

    pub const field_docs = .{
        .pos = "0-based byte offset in the file.",
        .old = "Text expected at pos; empty inserts.",
        .new = "Replacement text.",
    };
};

pub const FileEdit = struct {
    path: []const u8,
    changes: []const Change,

    pub const field_docs = .{
        .path = "File path, relative to the working directory or absolute.",
        .changes = "Changes to apply, in any order.",
    };
};

pub const Args = struct {
    files: []const FileEdit,

    pub const field_docs = .{
        .files = "Files to edit.",
    };
};

const Plan = struct {
    path: []const u8,
    data: []const u8,
    changes: []const Change,
};

fn run(ctx: tools.Context, arena: std.mem.Allocator, args: Args) !tools.Output {
    const cwd = std.Io.Dir.cwd();

    var plans: std.ArrayList(Plan) = .empty;
    for (args.files) |file| {
        const data = try cwd.readFileAlloc(ctx.io, file.path, arena, .limited(tools.max_file_bytes));

        for (plans.items) |plan| {
            if (std.mem.eql(u8, plan.path, file.path)) return fail(ctx, arena, "{s} appears twice in one call", .{file.path});
        }

        for (file.changes, 0..) |change, index| {
            const at: usize = change.pos;
            if (at > data.len) return fail(ctx, arena, "{s} change {d}: pos {d} is beyond the end of the file (length {d})", .{ file.path, index + 1, at, data.len });
            if (at + change.old.len > data.len or !std.mem.eql(u8, data[at..][0..change.old.len], change.old)) {
                const found = data[at..@min(data.len, at + 200)];
                return fail(ctx, arena, "{s} change {d} does not match the file contents; found at pos {d}: \"{s}\"", .{ file.path, index + 1, at, found });
            }
        }

        for (file.changes, 0..) |a, i| {
            for (file.changes[i + 1 ..], i + 1..) |b, j| {
                if (a.pos == b.pos) return fail(ctx, arena, "{s} changes {d} and {d} both start at pos {d}", .{ file.path, i + 1, j + 1, a.pos });
                if (a.pos < b.pos + b.old.len and b.pos < a.pos + a.old.len) return fail(ctx, arena, "{s} changes {d} and {d} overlap", .{ file.path, i + 1, j + 1 });
            }
        }

        try plans.append(arena, .{ .path = file.path, .data = data, .changes = file.changes });
    }

    var out: std.ArrayList(u8) = .empty;
    for (plans.items) |plan| {
        var content: std.ArrayList(u8) = .empty;
        try content.appendSlice(arena, plan.data);

        const order = try arena.alloc(usize, plan.changes.len);
        for (order, 0..) |*slot, i| slot.* = i;
        std.mem.sort(usize, order, plan.changes, struct {
            fn lessThan(changes: []const Change, a: usize, b: usize) bool {
                return changes[a].pos > changes[b].pos;
            }
        }.lessThan);
        for (order) |index| {
            const change = plan.changes[index];
            try content.replaceRange(arena, change.pos, change.old.len, change.new);
        }

        try cwd.writeFile(ctx.io, .{ .sub_path = plan.path, .data = content.items });
        try out.print(arena, "edited {s}: {d} change(s)\n", .{ plan.path, plan.changes.len });
    }

    if (out.items.len > 0) out.items.len -= 1;
    return .{ .text = out.items, .display = out.items };
}

fn fail(ctx: tools.Context, arena: std.mem.Allocator, comptime fmt: []const u8, args: anytype) anyerror {
    if (ctx.message) |slot| slot.* = std.fmt.allocPrint(arena, fmt, args) catch null;
    return error.InvalidChange;
}

const testing = std.testing;
const support = @import("test_support.zig");

fn editJson(arena: std.mem.Allocator, path: []const u8, changes: []const u8) ![]const u8 {
    return std.fmt.allocPrint(arena, "{{\"files\":[{{\"path\":\"{s}\",\"changes\":[{s}]}}]}}", .{ path, changes });
}

test "edit replaces bytes at a position" {
    var dir = try support.Dir.init();
    defer dir.deinit();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const path = try dir.write(arena, "f.txt", "hello world");

    const result = dir.call(arena, "edit", try editJson(arena, path, "{\"pos\":6,\"old\":\"world\",\"new\":\"there\"}"));
    try testing.expect(!result.is_error);
    try testing.expectEqualStrings(try std.fmt.allocPrint(arena, "edited {s}: 1 change(s)", .{path}), result.text);
    try testing.expectEqualStrings("hello there", try dir.read(arena, "f.txt"));
}

test "edit applies several changes from the original positions" {
    var dir = try support.Dir.init();
    defer dir.deinit();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const path = try dir.write(arena, "f.txt", "abcdef");

    const changes = "{\"pos\":0,\"old\":\"ab\",\"new\":\"XY\"},{\"pos\":4,\"old\":\"ef\",\"new\":\"Z\"}";
    const result = dir.call(arena, "edit", try editJson(arena, path, changes));
    try testing.expect(!result.is_error);
    try testing.expectEqualStrings("XYcdZ", try dir.read(arena, "f.txt"));
}

test "edit inserts with an empty old at start, middle and end" {
    var dir = try support.Dir.init();
    defer dir.deinit();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const path = try dir.write(arena, "ins.txt", "abc");

    const changes = "{\"pos\":1,\"old\":\"\",\"new\":\"X\"},{\"pos\":0,\"old\":\"\",\"new\":\"0\"},{\"pos\":3,\"old\":\"\",\"new\":\"Z\"}";
    const result = dir.call(arena, "edit", try editJson(arena, path, changes));
    try testing.expect(!result.is_error);
    try testing.expectEqualStrings("0aXbcZ", try dir.read(arena, "ins.txt"));
}

test "edit mismatch reports the found text and writes nothing" {
    var dir = try support.Dir.init();
    defer dir.deinit();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const path = try dir.write(arena, "f.txt", "hello world");

    const result = dir.call(arena, "edit", try editJson(arena, path, "{\"pos\":6,\"old\":\"there\",\"new\":\"x\"}"));
    try testing.expect(result.is_error);
    try testing.expect(std.mem.indexOf(u8, result.text, path) != null);
    try testing.expect(std.mem.indexOf(u8, result.text, "change 1") != null);
    try testing.expect(std.mem.indexOf(u8, result.text, "does not match") != null);
    try testing.expect(std.mem.indexOf(u8, result.text, "\"world\"") != null);
    try testing.expectEqualStrings("hello world", try dir.read(arena, "f.txt"));
}

test "edit rejects overlapping changes" {
    var dir = try support.Dir.init();
    defer dir.deinit();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const path = try dir.write(arena, "f.txt", "abcdef");

    const changes = "{\"pos\":0,\"old\":\"abc\",\"new\":\"x\"},{\"pos\":1,\"old\":\"bcd\",\"new\":\"y\"}";
    const result = dir.call(arena, "edit", try editJson(arena, path, changes));
    try testing.expect(result.is_error);
    try testing.expect(std.mem.indexOf(u8, result.text, "overlap") != null);
    try testing.expectEqualStrings("abcdef", try dir.read(arena, "f.txt"));
}

test "edit rejects two changes at the same position" {
    var dir = try support.Dir.init();
    defer dir.deinit();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const path = try dir.write(arena, "f.txt", "abc");

    const changes = "{\"pos\":2,\"old\":\"\",\"new\":\"x\"},{\"pos\":2,\"old\":\"\",\"new\":\"y\"}";
    const result = dir.call(arena, "edit", try editJson(arena, path, changes));
    try testing.expect(result.is_error);
    try testing.expect(std.mem.indexOf(u8, result.text, "pos 2") != null);
    try testing.expectEqualStrings("abc", try dir.read(arena, "f.txt"));
}

test "edit rejects a position beyond the end of the file" {
    var dir = try support.Dir.init();
    defer dir.deinit();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const path = try dir.write(arena, "f.txt", "abc");

    const result = dir.call(arena, "edit", try editJson(arena, path, "{\"pos\":99,\"old\":\"\",\"new\":\"x\"}"));
    try testing.expect(result.is_error);
    try testing.expect(std.mem.indexOf(u8, result.text, "99") != null);
    try testing.expectEqualStrings("abc", try dir.read(arena, "f.txt"));
}

test "edit writes no file when one file fails" {
    var dir = try support.Dir.init();
    defer dir.deinit();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const first = try dir.write(arena, "a.txt", "aaa");
    const second = try dir.write(arena, "b.txt", "bbb");

    const args = try std.fmt.allocPrint(
        arena,
        "{{\"files\":[" ++
            "{{\"path\":\"{s}\",\"changes\":[{{\"pos\":0,\"old\":\"aaa\",\"new\":\"AAA\"}}]}}," ++
            "{{\"path\":\"{s}\",\"changes\":[{{\"pos\":0,\"old\":\"zzz\",\"new\":\"Z\"}}]}}]}}",
        .{ first, second },
    );
    const result = dir.call(arena, "edit", args);
    try testing.expect(result.is_error);
    try testing.expectEqualStrings("aaa", try dir.read(arena, "a.txt"));
    try testing.expectEqualStrings("bbb", try dir.read(arena, "b.txt"));
}

test "edit rejects the same file twice in one call" {
    var dir = try support.Dir.init();
    defer dir.deinit();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const path = try dir.write(arena, "d.txt", "abc");

    const args = try std.fmt.allocPrint(
        arena,
        "{{\"files\":[" ++
            "{{\"path\":\"{s}\",\"changes\":[{{\"pos\":0,\"old\":\"a\",\"new\":\"A\"}}]}}," ++
            "{{\"path\":\"{s}\",\"changes\":[{{\"pos\":1,\"old\":\"b\",\"new\":\"B\"}}]}}]}}",
        .{ path, path },
    );
    const result = dir.call(arena, "edit", args);
    try testing.expect(result.is_error);
    try testing.expectEqualStrings("abc", try dir.read(arena, "d.txt"));
}
