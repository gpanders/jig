const std = @import("std");

const Session = @import("../Session.zig");
const Episode = @import("Episode.zig");
const failures = @import("failures.zig");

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
    var job_completion: std.AutoHashMapUnmanaged(u64, u32) = .empty;
    for (session.calls) |call| {
        if (call.parent == null and !call.isUi()) work_counts[call.turn] += 1;
        if (call.facts.job) |job| {
            if (call.completion) |done_id| {
                if (!std.mem.startsWith(u8, call.name, "job__")) try job_completion.put(arena, job, done_id);
            }
        }
    }

    var described_tools: std.StringHashMapUnmanaged(void) = .empty;
    var compaction_idx: usize = 0;
    for (session.calls) |call| {
        while (compaction_idx < session.compactions.len and call.turn >= session.compactions[compaction_idx]) {
            described_tools.clearRetainingCapacity();
            compaction_idx += 1;
        }
        const args = call.input;
        if (call.parent != null) {
            try Episode.add(arena, out, .nested, call, 1);
            if (isTruncated(call)) try Episode.add(arena, out, .truncated, call, 1);
            if (isDescribed(described_tools, call.name)) {
                try Episode.add(arena, out, .described, call, 1);
                if (call.failed == true and failures.classify(call) == .invalid_args)
                    try Episode.add(arena, out, .described_error, call, 1);
            }
            continue;
        }
        if (call.isUi()) continue;
        if (isTruncated(call)) try Episode.add(arena, out, .truncated, call, 1);
        if (call.is("job__wait") and call.failed == false and
            std.mem.find(u8, call.text, "is still running after waiting ") != null and
            (args.timeout orelse 30) >= 15 and (call.elapsed_ms orelse 15_000) >= 15_000)
            try Episode.add(arena, out, .wait_timeout, call, 1);
        if (call.is("lua")) {
            try recordDescribed(arena, &described_tools, args.script);
            if (catalog(args.script)) discovery[call.turn] += 1;
        }
        if ((call.is("job__status") or call.is("job__output")) and isPollingJob(call, job_completion))
            polls[call.turn] += 1;
        if (!call.parsed) continue;
        if (call.is("read")) {
            if (args.limit) |limit| {
                try Episode.add(arena, out, .read_limit, call, limit);
            } else try Episode.add(arena, out, .read_default, call, 1);
        }
        if (call.is("edit")) try Episode.add(arena, out, .edit_size, call, args.edits.len);
        if (call.is("bash")) {
            if (args.cwd != null) try Episode.add(arena, out, .cwd, call, 1);
            if (isAvoidableCdPrefix(args.command))
                try Episode.add(arena, out, .cd_prefix, call, 1);
            if (hasBashSleep(args.command))
                try Episode.add(arena, out, .bash_sleep, call, 1);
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

test "poll skips completed job__output, described_error resets at compaction, short wait_timeout ignored" {
    var memory: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer memory.deinit();
    const a = memory.allocator();
    const session: Session = .{
        .compactions = &.{2},
        .turns = &.{
            .{ .id = 0, .model = "m", .time = 1, .count = 2 },
            .{ .id = 1, .model = "m", .time = 2, .count = 2 },
            .{ .id = 2, .model = "m", .time = 3, .count = 1 },
            .{ .id = 3, .model = "m", .time = 4, .count = 1 },
        },
        .calls = &.{
            .{
                .turn = 0,
                .id = "sp0",
                .name = "agent__spawn",
                .facts = .{ .recorded = true, .job = 1 },
                .result = 10,
                .completion = 20,
                .failed = false,
            },
            .{
                .turn = 0,
                .id = "l0",
                .name = "lua",
                .input = .{ .script = "print(jig.catalog.describe('svc.get'))" },
                .parsed = true,
                .failed = false,
            },
            .{
                .turn = 1,
                .id = "o1",
                .name = "job__output",
                .input = .{ .id = 1 },
                .parsed = true,
                .result = 25,
                .text = "agent 1 finished\n\nreport body",
                .failed = false,
            },
            .{
                .turn = 1,
                .id = "w1",
                .name = "job__wait",
                .input = .{ .id = 2, .timeout = 5 },
                .parsed = true,
                .elapsed_ms = 5_000,
                .text = "job 2 is still running after waiting 5s",
                .failed = false,
            },
            .{
                .turn = 1,
                .id = "n1",
                .name = "svc__get",
                .parent = "l0",
                .failed = true,
                .text = "token has expired",
            },
            .{
                .turn = 2,
                .id = "l2",
                .name = "lua",
                .input = .{ .script = "jig.tools.svc.get({})" },
                .parsed = true,
                .failed = false,
            },
            .{
                .turn = 2,
                .id = "n2",
                .name = "svc__get",
                .parent = "l2",
                .failed = true,
                .text = "Input validation error: Invalid arguments for tool get: id missing",
            },
            .{
                .turn = 3,
                .id = "o3",
                .name = "job__output",
                .input = .{ .id = 1 },
                .parsed = true,
                .result = 15,
                .text = "job 1 is still running",
                .failed = false,
            },
        },
    };
    var list: Episode.List = .empty;
    try detect(a, session, &list);
    var polls_n: usize = 0;
    var described_errs: usize = 0;
    var wait_timeouts: usize = 0;
    for (list.items) |item| {
        if (item.kind == .poll) {
            try std.testing.expectEqual(3, item.call.turn);
            polls_n += 1;
        }
        if (item.kind == .described_error) described_errs += 1;
        if (item.kind == .wait_timeout) wait_timeouts += 1;
    }
    try std.testing.expectEqual(1, polls_n);
    try std.testing.expectEqual(0, described_errs);
    try std.testing.expectEqual(0, wait_timeouts);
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

fn isAvoidableCdPrefix(command: []const u8) bool {
    const trimmed = std.mem.trimStart(u8, command, " \t");
    if (!std.mem.startsWith(u8, trimmed, "cd ")) return false;
    const target = std.mem.trimStart(u8, trimmed[3..], " \t");
    if (target.len == 0) return false;
    if (target[0] == '$') return false;
    if ((target[0] == '"' or target[0] == '\'') and target.len > 1 and target[1] == '$') return false;
    return true;
}

fn isTruncated(call: Session.Call) bool {
    if (call.is("read")) {
        if (call.parsed and call.input.limit != null) return false;
        return call.facts.truncated == true or std.mem.find(u8, call.text, "[continue with offset=") != null;
    }
    const text = call.text;
    if (text.len == 0) return false;
    return std.mem.find(u8, text, "earlier bytes omitted") != null or
        std.mem.find(u8, text, "[earlier output omitted;") != null or
        std.mem.find(u8, text, "[output truncated;") != null or
        std.mem.find(u8, text, "\"_truncated\"") != null or
        std.mem.find(u8, text, "Response too large") != null or
        std.mem.find(u8, text, "exceeded supported limits") != null;
}

fn hasBashSleep(command: []const u8) bool {
    var i: usize = 0;
    while (i < command.len) : (i += 1) {
        if (!std.mem.startsWith(u8, command[i..], "sleep ")) continue;
        if (i > 0) {
            const prev = command[i - 1];
            if (prev != ' ' and prev != '\t' and prev != '\n' and prev != ';' and prev != '&' and prev != '|')
                continue;
        }
        const rest = std.mem.trimStart(u8, command[i + 6 ..], " \t");
        if (rest.len > 0 and std.ascii.isDigit(rest[0])) return true;
    }
    return false;
}

fn isPollingJob(call: Session.Call, job_completion: std.AutoHashMapUnmanaged(u64, u32)) bool {
    if (call.input.id orelse call.input.job) |job_id| {
        if (job_completion.get(job_id)) |done_id| {
            if (call.result) |res_id| {
                if (res_id > done_id) return false;
            }
        }
    }
    if (call.is("job__output") and call.text.len > 0) {
        const running = std.mem.find(u8, call.text, "still running") != null or
            std.mem.find(u8, call.text, "is running") != null or
            std.mem.find(u8, call.text, "no new output") != null;
        if (!running and (std.mem.find(u8, call.text, " finished\n") != null or
            std.mem.find(u8, call.text, "completed after ") != null or
            std.mem.find(u8, call.text, "[exit code ") != null))
            return false;
    }
    return true;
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

test "cd_prefix skips shell variables and activity records truncated, wait_timeout, and bash_sleep" {
    var memory: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer memory.deinit();
    const a = memory.allocator();
    const session: Session = .{
        .turns = &.{
            .{ .id = 0, .model = "m", .time = 1, .count = 4 },
        },
        .calls = &.{
            .{
                .turn = 0,
                .id = "b0",
                .name = "bash",
                .input = .{ .command = "cd $TMPDIR && ls" },
                .parsed = true,
                .failed = false,
            },
            .{
                .turn = 0,
                .id = "b1",
                .name = "bash",
                .input = .{ .command = "cd ~/proj && sleep 5 && echo ok" },
                .parsed = true,
                .failed = false,
                .text = "[12000 earlier bytes omitted]\nok",
            },
            .{
                .turn = 0,
                .id = "w0",
                .name = "job__wait",
                .parsed = true,
                .failed = false,
                .text = "[job 3 is still running after waiting 30s]",
            },
            .{
                .turn = 0,
                .id = "r0",
                .name = "read",
                .input = .{ .path = "a.zig", .limit = 50 },
                .parsed = true,
                .failed = false,
                .facts = .{ .recorded = true, .truncated = true },
            },
            .{
                .turn = 0,
                .id = "m0",
                .name = "api__list",
                .parent = "l0",
                .failed = true,
                .text = "Response too large: over limit",
            },
        },
    };
    var list: Episode.List = .empty;
    try detect(a, session, &list);
    var cd_prefixes: usize = 0;
    var truncated: usize = 0;
    var wait_timeouts: usize = 0;
    var bash_sleeps: usize = 0;
    for (list.items) |item| switch (item.kind) {
        .cd_prefix => cd_prefixes += 1,
        .truncated => truncated += 1,
        .wait_timeout => wait_timeouts += 1,
        .bash_sleep => bash_sleeps += 1,
        else => {},
    };
    try std.testing.expectEqual(1, cd_prefixes);
    try std.testing.expectEqual(2, truncated);
    try std.testing.expectEqual(1, wait_timeouts);
    try std.testing.expectEqual(1, bash_sleeps);
}
