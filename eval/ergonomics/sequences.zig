const std = @import("std");

const Session = @import("../Session.zig");
const Episode = @import("Episode.zig");

test "continuation needs the exact next offset on the next turn" {
    const a: Session.Call = .{
        .turn = 0,
        .id = "1",
        .name = "read",
        .input = .{ .path = "x" },
        .text = "[continue with offset=4; 5 lines total]",
        .failed = false,
    };
    var b: Session.Call = .{
        .turn = 1,
        .id = "2",
        .name = "read",
        .input = .{ .path = "x", .offset = 4 },
        .failed = false,
    };
    try std.testing.expect(continuation(a, b));
    b.turn = 2;
    try std.testing.expect(!continuation(a, b));
}

test "status batching does not blind recovery, repeated failures, or parallel continuations" {
    var memory: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer memory.deinit();
    const a = memory.allocator();
    const session: Session = .{
        .turns = &.{
            .{ .id = 0, .model = "m", .time = 10, .count = 2 },
            .{ .id = 1, .model = "m", .time = 20, .count = 2 },
            .{ .id = 2, .model = "m", .time = 30, .count = 2 },
            .{ .id = 3, .model = "m", .time = 40, .count = 3 },
            .{ .id = 4, .model = "m", .time = 50, .count = 3 },
            .{ .id = 5, .model = "m", .time = 60, .count = 2 },
            .{ .id = 6, .model = "m", .time = 70, .count = 2 },
        },
        .calls = &.{
            .{ .turn = 0, .id = "s0", .name = "status", .failed = false },
            .{ .turn = 0, .id = "e0", .name = "edit", .input = .{ .path = "f.zig" }, .failed = true },
            .{ .turn = 1, .id = "s1", .name = "status", .failed = false },
            .{ .turn = 1, .id = "r1", .name = "read", .input = .{ .path = "f.zig", .offset = 1 }, .failed = false },
            .{ .turn = 2, .id = "s2", .name = "status", .failed = false },
            .{ .turn = 2, .id = "e2", .name = "edit", .input = .{ .path = "f.zig" }, .failed = false },
            .{ .turn = 3, .id = "s3", .name = "status", .failed = false },
            .{
                .turn = 3,
                .id = "ra1",
                .name = "read",
                .input = .{ .path = "a.zig", .offset = 1 },
                .text = "[continue with offset=5; 10 lines total]",
                .failed = false,
            },
            .{
                .turn = 3,
                .id = "rb1",
                .name = "read",
                .input = .{ .path = "b.zig", .offset = 1 },
                .text = "[continue with offset=8; 12 lines total]",
                .failed = false,
            },
            .{ .turn = 4, .id = "s4", .name = "status", .failed = false },
            .{ .turn = 4, .id = "ra2", .name = "read", .input = .{ .path = "a.zig", .offset = 5 }, .failed = false },
            .{ .turn = 4, .id = "rb2", .name = "read", .input = .{ .path = "b.zig", .offset = 8 }, .failed = false },
            .{ .turn = 5, .id = "s5", .name = "status", .failed = false },
            .{ .turn = 5, .id = "b5", .name = "bash", .args = "{\"command\":\"x\"}", .failed = true },
            .{ .turn = 6, .id = "s6", .name = "status", .failed = false },
            .{ .turn = 6, .id = "b6", .name = "bash", .args = "{\"command\":\"x\"}", .failed = true },
        },
    };
    var list: Episode.List = .empty;
    try detect(a, session, &list);
    var saw_recovery = false;
    var continuations: usize = 0;
    var repeated: usize = 0;
    for (list.items) |item| {
        if (item.kind == .recovery and std.mem.eql(u8, item.call.id, "e0")) {
            try std.testing.expectEqual(.after_read, item.outcome);
            saw_recovery = true;
        }
        if (item.kind == .continuation) continuations += 1;
        if (item.kind == .repeated_failure and std.mem.eql(u8, item.call.id, "b6")) repeated += 1;
    }
    try std.testing.expect(saw_recovery);
    try std.testing.expectEqual(2, continuations);
    try std.testing.expectEqual(1, repeated);
}

test "recovery tracks batched turns and non-path tools and repeated_range survives bash" {
    var memory: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer memory.deinit();
    const a = memory.allocator();
    const session: Session = .{
        .turns = &.{
            .{ .id = 0, .model = "m", .time = 10, .tokens = 100, .count = 2 },
            .{ .id = 1, .model = "m", .time = 20, .tokens = 200, .count = 2 },
            .{ .id = 2, .model = "m", .time = 30, .tokens = 300, .count = 2 },
        },
        .calls = &.{
            .{
                .turn = 0,
                .id = "r0",
                .name = "read",
                .input = .{ .path = "f.zig", .offset = 1, .limit = 50 },
                .failed = false,
            },
            .{ .turn = 0, .id = "e0", .name = "edit", .input = .{ .path = "g.zig" }, .failed = true },
            .{ .turn = 1, .id = "b1", .name = "bash", .input = .{ .command = "rg foo" }, .failed = false },
            .{ .turn = 1, .id = "l1", .name = "lua", .failed = true },
            .{
                .turn = 2,
                .id = "r2",
                .name = "read",
                .input = .{ .path = "f.zig", .offset = 1, .limit = 50 },
                .failed = false,
            },
            .{ .turn = 2, .id = "e2", .name = "edit", .input = .{ .path = "g.zig" }, .failed = false },
            .{ .turn = 2, .id = "l2", .name = "lua", .failed = false },
        },
    };
    var list: Episode.List = .empty;
    try detect(a, session, &list);
    var edit_recovered = false;
    var lua_recovered = false;
    var repeated_ranges: usize = 0;
    for (list.items) |item| {
        if (item.kind == .recovery and std.mem.eql(u8, item.call.id, "e0")) {
            try std.testing.expectEqual(.direct, item.outcome);
            try std.testing.expectEqual(2, item.distance.?);
            edit_recovered = true;
        }
        if (item.kind == .recovery and std.mem.eql(u8, item.call.id, "l1")) {
            try std.testing.expectEqual(.direct, item.outcome);
            try std.testing.expectEqual(1, item.distance.?);
            lua_recovered = true;
        }
        if (item.kind == .repeated_range) repeated_ranges += 1;
    }
    try std.testing.expect(edit_recovered);
    try std.testing.expect(lua_recovered);
    try std.testing.expectEqual(1, repeated_ranges);
}

fn samePath(a: Session.Call, b: Session.Call) bool {
    return a.input.path.len != 0 and std.mem.eql(u8, a.input.path, b.input.path);
}

fn continuation(a: Session.Call, b: Session.Call) bool {
    if (a.turn + 1 != b.turn or !samePath(a, b) or a.failed != false) return false;
    if (a.facts.truncated == true) return (a.facts.last orelse return false) +| 1 == b.input.offset;
    const prefix = "[continue with offset=";
    const pos = std.mem.findLast(u8, a.text, prefix) orelse return false;
    var parts = std.mem.tokenizeAny(u8, a.text[pos + prefix.len ..], ";]");
    const offset = std.fmt.parseInt(u64, parts.next() orelse return false, 10) catch return false;
    return offset == b.input.offset;
}

const max_recovery_turns: u32 = 6;
const max_repeated_range_turns: u32 = 10;

pub fn detect(arena: std.mem.Allocator, session: Session, out: *Episode.List) !void {
    const ReadState = struct { call: Session.Call, chain: u32 };
    var reads: std.StringHashMapUnmanaged(ReadState) = .empty;
    var ranges: std.StringHashMapUnmanaged(Session.Call) = .empty;
    var previous: ?Session.Call = null;
    for (session.calls, 0..) |call, i| {
        if (call.parent != null or call.isUi()) continue;
        if (call.failed == true) try recovery(arena, session, out, i);
        if (call.is("read") and call.input.path.len > 0) {
            if (ranges.get(call.input.path)) |prior| {
                if (call.turn >= prior.turn and call.turn - prior.turn <= max_repeated_range_turns and
                    prior.input.offset == call.input.offset and prior.input.limit == call.input.limit)
                    try Episode.add(arena, out, .repeated_range, call, 1);
            }
            try ranges.put(arena, call.input.path, call);
            var chain: u32 = 1;
            if (reads.get(call.input.path)) |prior| {
                if (continuation(prior.call, call)) {
                    chain = prior.chain + 1;
                    try Episode.add(arena, out, .continuation, call, chain);
                }
            }
            try reads.put(arena, call.input.path, .{ .call = call, .chain = chain });
        } else if (call.is("write") or call.is("edit")) {
            _ = ranges.remove(call.input.path);
        }
        if (previous) |prior| {
            if (prior.failed == true and call.failed == true and prior.is(call.name) and
                (samePath(prior, call) or std.mem.eql(u8, prior.args, call.args)))
                try Episode.add(arena, out, .repeated_failure, call, 2);
        }
        previous = call;
    }
}

fn recovery(
    arena: std.mem.Allocator,
    session: Session,
    out: *Episode.List,
    index: usize,
) !void {
    const call = session.calls[index];
    try Episode.add(arena, out, .recovery, call, 1);
    const item = &out.items[out.items.len - 1];
    const has_path = call.input.path.len > 0;
    var read = false;
    var count: u32 = 0;
    for (session.calls[index + 1 ..]) |next| {
        if (next.parent != null or next.isUi()) continue;
        if (next.turn > call.turn + max_recovery_turns) return;
        if (next.turn == call.turn) continue;
        count += 1;
        if (has_path) {
            if (!samePath(call, next)) continue;
            if (next.is("read") and call.is("edit")) {
                read = true;
                continue;
            }
        }
        if (!call.is(next.name) or next.failed == null) continue;
        item.distance = next.turn - call.turn;
        item.calls = count;
        item.outcome = if (next.failed == true) .unresolved else if (read) .after_read else .direct;
        const start = session.turns[call.turn].time;
        const end = session.turns[next.turn].time;
        if (end >= start) item.ms = @intCast(end - start);
        var total: u64 = 0;
        for (session.turns[call.turn + 1 .. next.turn + 1]) |turn| total += turn.tokens orelse return;
        item.tokens = total;
        return;
    }
    if (has_path and !session.partial) item.outcome = .unresolved;
}
