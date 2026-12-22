const std = @import("std");

const Session = @import("../Session.zig");
const Episode = @import("Episode.zig");

test "catalog and work in one script are not pure discovery" {
    try std.testing.expect(catalog("print(jig.catalog.list())"));
    try std.testing.expect(!catalog("jig.catalog.list(); jig.tools.read{}"));
}

fn catalog(script: []const u8) bool {
    return std.mem.find(u8, script, "jig.catalog.") != null and
        std.mem.find(u8, script, "jig.tools") == null and std.mem.find(u8, script, "jig.models") == null;
}

pub fn detect(arena: std.mem.Allocator, session: Session, out: *Episode.List) !void {
    const work_counts = try arena.alloc(u32, session.turns.len);
    const discovery = try arena.alloc(u32, session.turns.len);
    const polls = try arena.alloc(u32, session.turns.len);
    @memset(work_counts, 0);
    @memset(discovery, 0);
    @memset(polls, 0);
    for (session.calls) |call| {
        if (call.parent == null and !call.isUi()) work_counts[call.turn] += 1;
    }

    var described_tools: std.StringHashMapUnmanaged(void) = .empty;
    for (session.calls) |call| {
        const args = call.input;
        if (call.parent != null) {
            try Episode.add(arena, out, .nested, call, 1);
            if (isDescribed(described_tools, call.name)) {
                try Episode.add(arena, out, .described, call, 1);
                if (call.failed == true) try Episode.add(arena, out, .described_error, call, 1);
            }
            continue;
        }
        if (call.isUi()) continue;
        if (call.is("lua")) {
            try recordDescribed(arena, &described_tools, args.script);
            if (catalog(args.script)) discovery[call.turn] += 1;
        }
        if (call.is("job__status") or call.is("job__output")) polls[call.turn] += 1;
        if (!call.parsed) continue;
        if (call.is("read")) {
            if (args.limit) |limit| {
                try Episode.add(arena, out, .read_limit, call, limit);
            } else try Episode.add(arena, out, .read_default, call, 1);
        }
        if (call.is("edit")) try Episode.add(arena, out, .edit_size, call, args.edits.len);
        if (call.is("bash")) {
            if (args.cwd != null) try Episode.add(arena, out, .cwd, call, 1);
            if (std.mem.startsWith(u8, std.mem.trimStart(u8, args.command, " \t"), "cd "))
                try Episode.add(arena, out, .cd_prefix, call, 1);
        }
    }
    var last: ?u32 = null;
    for (session.calls) |call| {
        if (call.parent != null or call.isUi() or call.turn == last) continue;
        last = call.turn;
        const n = work_counts[call.turn];
        if (n == 0) continue;
        if (discovery[call.turn] == n) {
            try Episode.add(arena, out, .catalog, call, 1);
            continue;
        }
        if (polls[call.turn] == n) {
            try Episode.add(arena, out, .poll, call, 1);
            continue;
        }
        try Episode.add(arena, out, .work, call, n);
        if (n > 1) try Episode.add(arena, out, .batch, call, n);
    }
}

test "describe association requires a matching tool in the argument" {
    var memory: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer memory.deinit();
    var seen: std.StringHashMapUnmanaged(void) = .empty;
    try recordDescribed(memory.allocator(), &seen, "jig.catalog.describe('sample.lookup')");
    try std.testing.expect(isDescribed(seen, "sample__lookup"));

    var other: std.StringHashMapUnmanaged(void) = .empty;
    try recordDescribed(memory.allocator(), &other, "jig.catalog.describe('x'); f('sample__lookup')");
    try std.testing.expect(!isDescribed(other, "sample__lookup"));
}

fn recordDescribed(
    arena: std.mem.Allocator,
    seen: *std.StringHashMapUnmanaged(void),
    script: []const u8,
) !void {
    var calls = std.mem.splitSequence(u8, script, "jig.catalog.describe(");
    _ = calls.next();
    while (calls.next()) |tail| {
        const end = std.mem.findScalar(u8, tail, ')') orelse continue;
        const arg = std.mem.trim(u8, tail[0..end], " \t'\"");
        if (arg.len == 0) continue;
        try seen.put(arena, arg, {});
        if (std.mem.findScalar(u8, arg, '.')) |dot| {
            const wire = try arena.print("{s}__{s}", .{ arg[0..dot], arg[dot + 1 ..] });
            try seen.put(arena, wire, {});
        }
    }
}

fn isDescribed(seen: std.StringHashMapUnmanaged(void), name: []const u8) bool {
    return seen.contains(name);
}

test "unavailable arguments do not count as a default read limit" {
    var memory: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer memory.deinit();
    var list: Episode.List = .empty;
    try detect(memory.allocator(), .{
        .turns = &.{.{ .model = "m", .id = 1, .time = 0, .count = 1 }},
        .calls = &.{.{ .name = "read", .id = "a", .turn = 0 }},
    }, &list);
    for (list.items) |item| try std.testing.expect(item.kind != .read_default);
}

test "status batching preserves catalog/poll turns and cross-turn describe associates later calls" {
    var memory: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer memory.deinit();
    const a = memory.allocator();
    const session: Session = .{
        .turns = &.{
            .{ .id = 0, .model = "m", .time = 1, .count = 2 },
            .{ .id = 1, .model = "m", .time = 2, .count = 2 },
            .{ .id = 2, .model = "m", .time = 3, .count = 1 },
        },
        .calls = &.{
            .{ .turn = 0, .id = "s0", .name = "status", .failed = false },
            .{
                .turn = 0,
                .id = "l0",
                .name = "lua",
                .input = .{ .script = "print(jig.catalog.describe('sample.lookup'))" },
                .parsed = true,
                .failed = false,
            },
            .{ .turn = 1, .id = "s1", .name = "status", .failed = false },
            .{ .turn = 1, .id = "j1", .name = "job__status", .failed = false },
            .{
                .turn = 2,
                .id = "l2",
                .name = "lua",
                .input = .{ .script = "jig.tools.sample.lookup({})" },
                .parsed = true,
                .failed = false,
            },
            .{ .turn = 2, .id = "n2", .name = "sample__lookup", .parent = "l2", .failed = false },
        },
    };
    var list: Episode.List = .empty;
    try detect(a, session, &list);
    var catalogs: usize = 0;
    var polls: usize = 0;
    var described_calls: usize = 0;
    for (list.items) |item| switch (item.kind) {
        .catalog => catalogs += 1,
        .poll => polls += 1,
        .described => described_calls += 1,
        else => {},
    };
    try std.testing.expectEqual(1, catalogs);
    try std.testing.expectEqual(1, polls);
    try std.testing.expectEqual(1, described_calls);
}
