const std = @import("std");

const Session = @import("../Session.zig");
const Episode = @import("Episode.zig");
const failures = @import("failures.zig");

test "continuation needs the exact next offset on the next step" {
    const a: Session.Call = .{
        .step = 0,
        .id = "1",
        .name = "read",
        .input = .{ .path = "x" },
        .text = "[continue with offset=4; 5 lines total]",
        .failed = false,
    };
    var b: Session.Call = .{
        .step = 1,
        .id = "2",
        .name = "read",
        .input = .{ .path = "x", .offset = 4 },
        .failed = false,
    };
    try std.testing.expect(continuation(a, b));
    b.step = 2;
    try std.testing.expect(!continuation(a, b));
}

test "status batching does not blind recovery, repeated failures, or parallel continuations" {
    var memory: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer memory.deinit();
    const a = memory.allocator();
    const session: Session = .{
        .steps = &.{
            .{ .id = 0, .model = "m", .time = 10, .count = 2 },
            .{ .id = 1, .model = "m", .time = 20, .count = 2 },
            .{ .id = 2, .model = "m", .time = 30, .count = 2 },
            .{ .id = 3, .model = "m", .time = 40, .count = 3 },
            .{ .id = 4, .model = "m", .time = 50, .count = 3 },
            .{ .id = 5, .model = "m", .time = 60, .count = 2 },
            .{ .id = 6, .model = "m", .time = 70, .count = 2 },
        },
        .calls = &.{
            .{ .step = 0, .id = "s0", .name = "status", .failed = false },
            .{ .step = 0, .id = "e0", .name = "edit", .input = .{ .path = "f.zig" }, .failed = true },
            .{ .step = 1, .id = "s1", .name = "status", .failed = false },
            .{ .step = 1, .id = "r1", .name = "read", .input = .{ .path = "f.zig", .offset = 1 }, .failed = false },
            .{ .step = 2, .id = "s2", .name = "status", .failed = false },
            .{ .step = 2, .id = "e2", .name = "edit", .input = .{ .path = "f.zig" }, .failed = false },
            .{ .step = 3, .id = "s3", .name = "status", .failed = false },
            .{
                .step = 3,
                .id = "ra1",
                .name = "read",
                .input = .{ .path = "a.zig", .offset = 1 },
                .text = "[continue with offset=5; 10 lines total]",
                .failed = false,
            },
            .{
                .step = 3,
                .id = "rb1",
                .name = "read",
                .input = .{ .path = "b.zig", .offset = 1 },
                .text = "[continue with offset=8; 12 lines total]",
                .failed = false,
            },
            .{ .step = 4, .id = "s4", .name = "status", .failed = false },
            .{ .step = 4, .id = "ra2", .name = "read", .input = .{ .path = "a.zig", .offset = 5 }, .failed = false },
            .{ .step = 4, .id = "rb2", .name = "read", .input = .{ .path = "b.zig", .offset = 8 }, .failed = false },
            .{ .step = 5, .id = "s5", .name = "status", .failed = false },
            .{ .step = 5, .id = "b5", .name = "bash", .args = "{\"command\":\"x\"}", .failed = true },
            .{ .step = 6, .id = "s6", .name = "status", .failed = false },
            .{ .step = 6, .id = "b6", .name = "bash", .args = "{\"command\":\"x\"}", .failed = true },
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

test "recovery tracks batched steps and non-path tools and repeated_range survives bash" {
    var memory: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer memory.deinit();
    const a = memory.allocator();
    const session: Session = .{
        .steps = &.{
            .{ .id = 0, .model = "m", .time = 10, .tokens = 100, .count = 2 },
            .{ .id = 1, .model = "m", .time = 20, .tokens = 200, .count = 2 },
            .{ .id = 2, .model = "m", .time = 30, .tokens = 300, .count = 2 },
        },
        .calls = &.{
            .{
                .step = 0,
                .id = "r0",
                .name = "read",
                .input = .{ .path = "f.zig", .offset = 1, .limit = 50 },
                .failed = false,
            },
            .{ .step = 0, .id = "e0", .name = "edit", .input = .{ .path = "g.zig" }, .failed = true },
            .{ .step = 1, .id = "b1", .name = "bash", .input = .{ .command = "rg foo" }, .failed = false },
            .{ .step = 1, .id = "l1", .name = "lua", .failed = true },
            .{
                .step = 2,
                .id = "r2",
                .name = "read",
                .input = .{ .path = "f.zig", .offset = 1, .limit = 50 },
                .failed = false,
            },
            .{ .step = 2, .id = "e2", .name = "edit", .input = .{ .path = "g.zig" }, .failed = false },
            .{ .step = 2, .id = "l2", .name = "lua", .failed = false },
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

test "sequences detect overlapping re-reads, compaction rereads, non-adjacent repeated failures, and gate recovery" {
    var memory: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer memory.deinit();
    const a = memory.allocator();
    const session: Session = .{
        .compactions = &.{3},
        .steps = &.{
            .{ .id = 0, .model = "m", .time = 10, .count = 2 },
            .{ .id = 1, .model = "m", .time = 20, .count = 2 },
            .{ .id = 2, .model = "m", .time = 30, .count = 2 },
            .{ .id = 3, .model = "m", .time = 40, .count = 1 },
        },
        .calls = &.{
            .{
                .step = 0,
                .id = "r0",
                .name = "read",
                .input = .{ .path = "a.zig", .offset = 1, .limit = 200 },
                .facts = .{ .recorded = true, .last = 200 },
                .failed = false,
            },
            .{
                .step = 0,
                .id = "e0",
                .name = "edit",
                .input = .{ .path = "b.zig" },
                .text = "edit 1: old not found",
                .failed = true,
            },
            .{
                .step = 1,
                .id = "r1",
                .name = "read",
                .input = .{ .path = "a.zig", .offset = 20, .limit = 80 },
                .facts = .{ .recorded = true, .last = 99 },
                .failed = false,
            },
            .{
                .step = 1,
                .id = "nf1",
                .name = "read",
                .input = .{ .path = "missing.zig" },
                .text = "missing.zig: FileNotFound",
                .failed = true,
            },
            .{
                .step = 1,
                .id = "n1",
                .name = "svc__get",
                .parent = "l1",
                .text = "Input validation error: Invalid arguments",
                .failed = true,
            },
            .{
                .step = 2,
                .id = "e2",
                .name = "edit",
                .input = .{ .path = "b.zig" },
                .text = "edit 1: old not found",
                .failed = true,
            },
            .{
                .step = 2,
                .id = "n2",
                .name = "svc__get",
                .parent = "l2",
                .text = "Input validation error: Invalid arguments",
                .failed = true,
            },
            .{
                .step = 3,
                .id = "r3",
                .name = "read",
                .input = .{ .path = "a.zig", .offset = 1, .limit = 100 },
                .facts = .{ .recorded = true, .last = 100 },
                .failed = false,
            },
        },
    };
    var list: Episode.List = .empty;
    try detect(a, session, &list);
    var overlap: usize = 0;
    var compaction_rereads: usize = 0;
    var repeated_edit = false;
    var repeated_nested = false;
    var missing_file_recovery = false;
    var nested_recovery = false;
    for (list.items) |item| {
        if (item.kind == .repeated_range and std.mem.eql(u8, item.call.id, "r1")) overlap += 1;
        if (item.kind == .compaction_reread and std.mem.eql(u8, item.call.id, "r3")) compaction_rereads += 1;
        if (item.kind == .repeated_failure and std.mem.eql(u8, item.call.id, "e2")) repeated_edit = true;
        if (item.kind == .repeated_failure and std.mem.eql(u8, item.call.id, "n2")) repeated_nested = true;
        if (item.kind == .recovery and std.mem.eql(u8, item.call.id, "nf1")) missing_file_recovery = true;
        if (item.kind == .recovery and std.mem.eql(u8, item.call.id, "n1")) nested_recovery = true;
    }
    try std.testing.expectEqual(1, overlap);
    try std.testing.expectEqual(1, compaction_rereads);
    try std.testing.expect(repeated_edit);
    try std.testing.expect(repeated_nested);
    try std.testing.expect(!missing_file_recovery);
    try std.testing.expect(nested_recovery);
}

fn samePath(a: Session.Call, b: Session.Call) bool {
    return a.input.path.len != 0 and std.mem.eql(u8, a.input.path, b.input.path);
}

fn continuation(a: Session.Call, b: Session.Call) bool {
    if (a.step + 1 != b.step or !samePath(a, b) or a.failed != false) return false;
    if (a.facts.truncated == true) return (a.facts.last orelse return false) +| 1 == b.input.offset;
    const prefix = "[continue with offset=";
    const pos = std.mem.findLast(u8, a.text, prefix) orelse return false;
    var parts = std.mem.tokenizeAny(u8, a.text[pos + prefix.len ..], ";]");
    const offset = std.fmt.parseInt(u64, parts.next() orelse return false, 10) catch return false;
    return offset == b.input.offset;
}

const max_recovery_steps: u32 = 6;
const max_repeated_range_steps: u32 = 10;
const max_repeat_steps: u32 = 3;
const max_compaction_reread_steps: u32 = 5;
const max_ranges_per_path: usize = 8;

const ReadRange = struct {
    step: u32,
    start: u64,
    end: u64,
    limit: ?u64,
};

const RangeList = struct {
    items: [max_ranges_per_path]ReadRange = undefined,
    len: usize = 0,

    fn push(self: *RangeList, item: ReadRange) void {
        if (self.len < max_ranges_per_path) {
            self.items[self.len] = item;
            self.len += 1;
            return;
        }
        @memmove(self.items[0 .. max_ranges_per_path - 1], self.items[1..max_ranges_per_path]);
        self.items[max_ranges_per_path - 1] = item;
    }

    fn slice(self: *const RangeList) []const ReadRange {
        return self.items[0..self.len];
    }
};

fn readEnd(call: Session.Call) u64 {
    if (call.facts.last) |last| return @max(last, call.input.offset);
    const limit = call.input.limit orelse 2000;
    if (limit == 0) return call.input.offset;
    return call.input.offset +| (limit - 1);
}

fn overlapsPrior(prior: ReadRange, start: u64, end: u64, limit: ?u64) bool {
    if (prior.start == start and prior.limit == limit) return true;
    const lo = @max(prior.start, start);
    const hi = @min(prior.end, end);
    if (hi < lo) return false;
    const overlap = hi - lo + 1;
    const cur_len = end - start + 1;
    return overlap >= 20 and overlap *| 2 >= cur_len;
}

fn isWatchCall(name: []const u8) bool {
    return std.mem.find(u8, name, "__watch_") != null;
}

fn isTrackableFailure(call: Session.Call) bool {
    if (call.failed != true) return false;
    if (call.parent != null and isWatchCall(call.name)) return false;
    if (call.is("job__stop") and std.mem.find(u8, call.text, "is not running") != null) return false;
    const kind = failures.classify(call) orelse return false;
    return switch (kind) {
        .domain, .aborted, .auth_error => false,
        else => true,
    };
}

fn failureKey(arena: std.mem.Allocator, call: Session.Call) ![]const u8 {
    if (call.parent == null and call.input.path.len > 0)
        return arena.print("{s}\x00{s}", .{ call.name, call.input.path });
    return call.name;
}

fn failureKeyBuf(buf: []u8, arena: std.mem.Allocator, call: Session.Call) ![]const u8 {
    if (call.parent == null and call.input.path.len > 0) {
        return std.mem.print(buf, "{s}\x00{s}", .{ call.name, call.input.path }) catch
            failureKey(arena, call);
    }
    return call.name;
}

pub fn detect(arena: std.mem.Allocator, session: Session, out: *Episode.List) !void {
    const ReadState = struct { call: Session.Call, chain: u32 };
    var reads: std.StringHashMapUnmanaged(ReadState) = .empty;
    var ranges: std.StringHashMapUnmanaged(RangeList) = .empty;
    var compacted_paths: std.StringHashMapUnmanaged(void) = .empty;
    var last_fail: std.StringHashMapUnmanaged(u32) = .empty;
    var compaction_idx: usize = 0;
    var last_compaction_step: ?u32 = null;

    for (session.calls, 0..) |call, i| {
        while (compaction_idx < session.compactions.len and call.step >= session.compactions[compaction_idx]) {
            var it = ranges.keyIterator();
            while (it.next()) |key| try compacted_paths.put(arena, key.*, {});
            ranges.clearRetainingCapacity();
            last_compaction_step = session.compactions[compaction_idx];
            compaction_idx += 1;
        }
        if (call.isUi()) continue;
        if (isTrackableFailure(call)) {
            try recovery(arena, session, out, i);
            const key = try failureKey(arena, call);
            if (last_fail.get(key)) |prior_step| {
                if (call.step >= prior_step and call.step - prior_step <= max_repeat_steps)
                    try Episode.add(arena, out, .repeated_failure, call, 2);
            }
            try last_fail.put(arena, key, call.step);
        } else if (call.failed == false and last_fail.count() > 0) {
            var key_buf: [512]u8 = undefined;
            const key = try failureKeyBuf(&key_buf, arena, call);
            _ = last_fail.remove(key);
        }
        if (call.parent != null) continue;
        if (call.is("read") and call.input.path.len > 0) {
            const start = call.input.offset;
            const end = readEnd(call);
            var repeated = false;
            if (ranges.get(call.input.path)) |list| {
                for (list.slice()) |prior| {
                    if (call.step >= prior.step and call.step - prior.step <= max_repeated_range_steps and
                        overlapsPrior(prior, start, end, call.input.limit))
                    {
                        repeated = true;
                        break;
                    }
                }
            }
            if (repeated) {
                try Episode.add(arena, out, .repeated_range, call, 1);
            } else if (last_compaction_step) |ct| {
                if (call.step >= ct and call.step - ct <= max_compaction_reread_steps and
                    compacted_paths.remove(call.input.path))
                {
                    try Episode.add(arena, out, .compaction_reread, call, 1);
                }
            }
            const entry = try ranges.getOrPut(arena, call.input.path);
            if (!entry.found_existing) entry.value_ptr.* = .{};
            entry.value_ptr.push(.{ .step = call.step, .start = start, .end = end, .limit = call.input.limit });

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
            _ = compacted_paths.remove(call.input.path);
        }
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
    const is_nested = call.parent != null;
    const has_path = !is_nested and call.input.path.len > 0;
    var read = false;
    var count: u32 = 0;
    for (session.calls[index + 1 ..]) |next| {
        if (next.isUi()) continue;
        if ((next.parent != null) != is_nested) continue;
        if (next.step > call.step + max_recovery_steps) return;
        if (next.step == call.step) continue;
        count += 1;
        if (has_path) {
            if (!samePath(call, next)) continue;
            if (next.is("read") and call.is("edit")) {
                read = true;
                continue;
            }
        }
        if (!call.is(next.name) or next.failed == null) continue;
        item.distance = next.step - call.step;
        item.calls = count;
        item.outcome = if (next.failed == true) .unresolved else if (read) .after_read else .direct;
        const start = session.steps[call.step].time;
        const end = session.steps[next.step].time;
        if (end >= start) item.ms = @intCast(end - start);
        var total: u64 = 0;
        for (session.steps[call.step + 1 .. next.step + 1]) |step| total += step.tokens orelse return;
        item.tokens = total;
        return;
    }
    if (has_path and !session.partial) item.outcome = .unresolved;
}
