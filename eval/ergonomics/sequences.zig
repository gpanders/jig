const std = @import("std");
const Session = @import("Session.zig");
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

pub fn detect(arena: std.mem.Allocator, session: Session, out: *Episode.List) !void {
    var ranges: std.StringHashMapUnmanaged(Session.Call) = .empty;
    var previous: ?Session.Call = null;
    var chain: u32 = 1;
    for (session.calls, 0..) |call, i| {
        if (call.parent != null) continue;
        if (call.failed == true) try recovery(arena, session, out, i);
        if (call.is("read") and call.input.path.len > 0) {
            const last = ranges.get(call.input.path);
            if (last) |prior| {
                if (prior.input.offset == call.input.offset and prior.input.limit == call.input.limit)
                    try Episode.add(arena, out, .repeated_range, call, 1);
            }
            try ranges.put(arena, call.input.path, call);
        } else if (call.is("write") or call.is("edit")) {
            _ = ranges.remove(call.input.path);
        } else if (call.is("bash") or call.is("lua")) ranges.clearRetainingCapacity();
        if (previous) |prior| {
            if (prior.is("read") and call.is("read") and continuation(prior, call)) {
                chain += 1;
                try Episode.add(arena, out, .continuation, call, chain);
            } else chain = 1;
            if (prior.failed == true and call.failed == true and prior.is(call.name) and
                (samePath(prior, call) or std.mem.eql(u8, prior.args, call.args)))
                try Episode.add(arena, out, .repeated_failure, call, 2);
        }
        previous = call;
    }
}

fn recovery(arena: std.mem.Allocator, session: Session, out: *Episode.List, index: usize) !void {
    const call = session.calls[index];
    try Episode.add(arena, out, .recovery, call, 1);
    const item = &out.items[out.items.len - 1];
    if (call.input.path.len == 0 or session.turns[call.turn].count != 1) return;
    var read = false;
    var count: u32 = 0;
    for (session.calls[index + 1 ..]) |next| {
        if (next.parent != null) continue;
        count += 1;
        if (!samePath(call, next) or session.turns[next.turn].count != 1) return;
        if (next.is("read") and call.is("edit")) {
            read = true;
            continue;
        }
        if (!call.is(next.name) or next.failed == null) return;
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
    if (!session.partial) item.outcome = .unresolved;
}
