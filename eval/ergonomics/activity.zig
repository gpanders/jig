const std = @import("std");
const Session = @import("Session.zig");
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
    var discovery = try arena.alloc(u32, session.turns.len);
    var polls = try arena.alloc(u32, session.turns.len);
    @memset(discovery, 0);
    @memset(polls, 0);
    var scripts: std.StringHashMapUnmanaged([]const u8) = .empty;
    for (session.calls) |call| {
        const args = call.input;
        const turn = session.turns[call.turn];
        if (call.parent) |parent| {
            try Episode.add(arena, out, .nested, call, 1);
            const script = scripts.get(parent) orelse continue;
            if (described(script, call.name)) {
                try Episode.add(arena, out, .described, call, 1);
                if (call.failed == true) try Episode.add(arena, out, .described_error, call, 1);
            }
            continue;
        }
        if (call.is("lua")) {
            try scripts.put(arena, call.id, args.script);
            if (catalog(args.script)) discovery[call.turn] += 1;
        }
        if (call.is("job__status") or call.is("job__output")) polls[call.turn] += 1;
        if (discovery[call.turn] == turn.count) try Episode.add(arena, out, .catalog, call, 1);
        if (polls[call.turn] == turn.count) try Episode.add(arena, out, .poll, call, 1);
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
        if (call.parent != null or call.turn == last) continue;
        last = call.turn;
        const n = session.turns[call.turn].count;
        if (discovery[call.turn] == n or polls[call.turn] == n) continue;
        try Episode.add(arena, out, .work, call, n);
        if (n > 1) try Episode.add(arena, out, .batch, call, n);
    }
}

test "describe association requires a matching tool in the argument" {
    try std.testing.expect(described("jig.catalog.describe('sample.lookup')", "sample__lookup"));
    try std.testing.expect(!described("jig.catalog.describe('x'); f('sample__lookup')", "sample__lookup"));
}

fn described(script: []const u8, name: []const u8) bool {
    var calls = std.mem.splitSequence(u8, script, "jig.catalog.describe(");
    _ = calls.next();
    while (calls.next()) |tail| {
        const end = std.mem.findScalar(u8, tail, ')') orelse continue;
        const arg = std.mem.trim(u8, tail[0..end], " \t'\"");
        if (std.mem.eql(u8, arg, name)) return true;
        const sep = std.mem.find(u8, name, "__") orelse continue;
        if (arg.len == name.len - 1 and arg[sep] == '.' and std.mem.eql(u8, arg[0..sep], name[0..sep]) and
            std.mem.eql(u8, arg[sep + 1 ..], name[sep + 2 ..])) return true;
    }
    return false;
}

test "unavailable arguments do not count as a default read limit" {
    var memory = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer memory.deinit();
    var list: Episode.List = .empty;
    try detect(memory.allocator(), .{
        .turns = &.{.{ .model = "m", .id = 1, .time = 0, .count = 1 }},
        .calls = &.{.{ .name = "read", .id = "a", .turn = 0 }},
    }, &list);
    for (list.items) |item| try std.testing.expect(item.kind != .read_default);
}
