//! A diff of two texts by lines.

const std = @import("std");
const Allocator = std.mem.Allocator;

pub const Op = enum { same, removed, added };

/// A line of a diff, without its `\n`.
pub const Line = struct {
    op: Op,
    text: []const u8,
};

/// Past this many removed and added lines, the middle of a diff is all of
/// its old lines removed, then all of its new lines added.
const max_cost = 256;

/// Computes a line-level edit script from `old` to `new` (kept lines, plus
/// removed lines before added lines per change). A trailing line without `\n`
/// still counts as a line.
pub fn lines(arena: Allocator, old: []const u8, new: []const u8) Allocator.Error![]const Line {
    const a = try split(arena, old);
    const b = try split(arena, new);
    var start: usize = 0;
    while (start < a.len and start < b.len and std.mem.eql(u8, a[start], b[start])) start += 1;
    var end: usize = 0;
    while (end < a.len - start and end < b.len - start and
        std.mem.eql(u8, a[a.len - 1 - end], b[b.len - 1 - end])) end += 1;
    var out: std.ArrayList(Line) = try .initCapacity(arena, a.len + b.len);
    for (a[0..start]) |text| out.appendAssumeCapacity(.{ .op = .same, .text = text });
    const middle_a = a[start .. a.len - end];
    const middle_b = b[start .. b.len - end];
    if (!try myers(arena, middle_a, middle_b, &out)) {
        for (middle_a) |text| out.appendAssumeCapacity(.{ .op = .removed, .text = text });
        for (middle_b) |text| out.appendAssumeCapacity(.{ .op = .added, .text = text });
    }
    for (a[a.len - end ..]) |text| out.appendAssumeCapacity(.{ .op = .same, .text = text });
    return out.items;
}

fn split(arena: Allocator, text: []const u8) Allocator.Error![]const []const u8 {
    const body = if (text.len > 0 and text[text.len - 1] == '\n') text[0 .. text.len - 1] else text;
    if (text.len == 0) return &.{};
    const list = try arena.alloc([]const u8, std.mem.countScalar(u8, body, '\n') + 1);
    var parts = std.mem.splitScalar(u8, body, '\n');
    for (list) |*part| part.* = parts.next().?;
    return list;
}

/// Appends the shortest edit script from `a` to `b` into `out`. Returns false
/// without appending if the edit distance exceeds `max_cost`.
fn myers(
    arena: Allocator,
    a: []const []const u8,
    b: []const []const u8,
    out: *std.ArrayList(Line),
) Allocator.Error!bool {
    const n: isize = @intCast(a.len);
    const m: isize = @intCast(b.len);
    const max: isize = @min(n + m, max_cost);
    // The furthest x on each diagonal k = x - y, at index k + offset.
    const offset = max + 1;
    const v = try arena.alloc(isize, @intCast(2 * max + 3));
    @memset(v, 0);
    var trace: std.ArrayList([]const isize) = .empty;
    var cost: isize = 0;
    found: while (cost <= max) : (cost += 1) {
        const snapshot: []const isize = if (cost == 0)
            &.{}
        else
            try arena.dupe(isize, v[@intCast(offset - (cost - 1))..@intCast(offset + (cost - 1) + 1)]);
        try trace.append(arena, snapshot);
        var k = -cost;
        while (k <= cost) : (k += 2) {
            const down = k == -cost or (k != cost and v[@intCast(k - 1 + offset)] < v[@intCast(k + 1 + offset)]);
            var x = if (down) v[@intCast(k + 1 + offset)] else v[@intCast(k - 1 + offset)] + 1;
            var y = x - k;
            while (x < n and y < m and std.mem.eql(u8, a[@intCast(x)], b[@intCast(y)])) {
                x += 1;
                y += 1;
            }
            v[@intCast(k + offset)] = x;
            if (x >= n and y >= m) break :found;
        }
    } else return false;

    const first = out.items.len;
    var x = n;
    var y = m;
    while (cost > 0) : (cost -= 1) {
        const before = trace.items[@intCast(cost)];
        const base = cost - 1;
        const k = x - y;
        const down = k == -cost or (k != cost and before[@intCast(k - 1 + base)] < before[@intCast(k + 1 + base)]);
        const from_k = if (down) k + 1 else k - 1;
        const from_x = before[@intCast(from_k + base)];
        const from_y = from_x - from_k;
        while (x > from_x and y > from_y) {
            x -= 1;
            y -= 1;
            out.appendAssumeCapacity(.{ .op = .same, .text = a[@intCast(x)] });
        }
        if (down) {
            y -= 1;
            out.appendAssumeCapacity(.{ .op = .added, .text = b[@intCast(y)] });
        } else {
            x -= 1;
            out.appendAssumeCapacity(.{ .op = .removed, .text = a[@intCast(x)] });
        }
    }
    while (x > 0) {
        x -= 1;
        out.appendAssumeCapacity(.{ .op = .same, .text = a[@intCast(x)] });
    }
    std.mem.reverse(Line, out.items[first..]);
    // Removed lines come before the added lines next to them.
    var at = first;
    while (at < out.items.len) {
        if (out.items[at].op == .same) {
            at += 1;
            continue;
        }
        var stop = at;
        while (stop < out.items.len and out.items[stop].op != .same) stop += 1;
        std.sort.insertion(Line, out.items[at..stop], {}, removedFirst);
        at = stop;
    }
    return true;
}

fn removedFirst(_: void, left: Line, right: Line) bool {
    return left.op == .removed and right.op == .added;
}

const testing = std.testing;

/// Verifies that `script` reproduces `old` and `new`, returning counts of kept,
/// removed and added lines.
fn expectScript(old: []const u8, new: []const u8) ![3]usize {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const script = try lines(arena, old, new);
    var before: std.ArrayList(u8) = .empty;
    var after: std.ArrayList(u8) = .empty;
    var counts: [3]usize = @splat(0);
    for (script) |line| {
        counts[@backingInt(line.op)] += 1;
        if (line.op != .added) try before.print(arena, "{s}\n", .{line.text});
        if (line.op != .removed) try after.print(arena, "{s}\n", .{line.text});
    }
    try testing.expectEqualStrings(
        std.mem.cutSuffix(u8, old, "\n") orelse old,
        std.mem.cutSuffix(u8, before.items, "\n") orelse before.items,
    );
    try testing.expectEqualStrings(
        std.mem.cutSuffix(u8, new, "\n") orelse new,
        std.mem.cutSuffix(u8, after.items, "\n") orelse after.items,
    );
    return counts;
}

test "a diff keeps the lines that both texts have and gives back both texts" {
    try testing.expectEqual([3]usize{ 0, 0, 0 }, try expectScript("", ""));
    try testing.expectEqual([3]usize{ 3, 0, 0 }, try expectScript("a\nb\nc\n", "a\nb\nc\n"));
    try testing.expectEqual([3]usize{ 1, 1, 0 }, try expectScript("a\n\n", "a\n"));
    try testing.expectEqual([3]usize{ 0, 0, 2 }, try expectScript("", "a\nb\n"));
    try testing.expectEqual([3]usize{ 0, 2, 0 }, try expectScript("a\nb\n", ""));
    try testing.expectEqual(
        [3]usize{ 9, 1, 1 },
        try expectScript("a\nb\nc\nd\ne\nf\ng\nh\ni\nj\n", "a\nb\nc\nd\nE\nf\ng\nh\ni\nj\n"),
    );
    // A line removed near the start, and a line added near the end.
    try testing.expectEqual(
        [3]usize{ 9, 1, 1 },
        try expectScript("a\nb\nc\nd\ne\nf\ng\nh\ni\nj\n", "a\nc\nd\ne\nf\ng\nh\nx\ni\nj\n"),
    );
    try testing.expectEqual([3]usize{ 1, 1, 1 }, try expectScript("a\nb\n", "b\na\n"));
    try testing.expectEqual([3]usize{ 2, 0, 0 }, try expectScript("a\nb", "a\nb\n"));
}

test "a diff gives the removed lines of a change before its added lines" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const script = try lines(arena_state.allocator(), "a\nb\nc\nd\n", "a\nB\nC\nd\n");
    const ops = [_]Op{ .same, .removed, .removed, .added, .added, .same };
    for (ops, script) |op, line| try testing.expectEqual(op, line.op);
}

test "a diff that costs too much removes all of the old middle and adds all of the new" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var old: std.ArrayList(u8) = .empty;
    var new: std.ArrayList(u8) = .empty;
    try old.appendSlice(arena, "head\n");
    try new.appendSlice(arena, "head\n");
    for (0..200) |index| {
        try old.print(arena, "old {d}\n", .{index});
        try new.print(arena, "new {d}\n", .{index});
    }
    try old.appendSlice(arena, "tail\n");
    try new.appendSlice(arena, "tail\n");
    try testing.expectEqual([3]usize{ 2, 200, 200 }, try expectScript(old.items, new.items));
    const script = try lines(arena, old.items, new.items);
    try testing.expectEqual(Op.same, script[0].op);
    for (script[1..201]) |line| try testing.expectEqual(Op.removed, line.op);
    try testing.expectEqual(Op.same, script[script.len - 1].op);
}
