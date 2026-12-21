const std = @import("std");
const Session = @import("Session.zig");
const Episode = @import("Episode.zig");

test "failure distinguishes shell exit, timeout and missing results" {
    const shell: Session.Call = .{ .name = "bash", .turn = 0, .id = "a", .failed = false, .facts = .{ .code = 1 } };
    try std.testing.expectEqual(.domain, classify(shell).?);
    var timed = shell;
    timed.failed = true;
    timed.text = "[timed out after 10s]";
    try std.testing.expectEqual(.timeout, classify(timed).?);
    timed.failed = null;
    try std.testing.expect(classify(timed) == null);
}

test "a kill reason from the collector decides the failure over the result text" {
    const killed: Session.Call = .{
        .name = "bash",
        .turn = 0,
        .id = "a",
        .failed = true,
        .text = "retrying: aborted by user\n[timed out after 5s, killed, elapsed 5.00s]",
        .facts = .{ .recorded = true, .killed = .timed_out },
    };
    try std.testing.expectEqual(.timeout, classify(killed).?);
    var interrupted = killed;
    interrupted.facts.killed = .aborted;
    interrupted.text = "curl: (28) Operation timed out";
    try std.testing.expectEqual(.aborted, classify(interrupted).?);
}

test "result text that mentions a timeout is not a timeout when structured details are recorded" {
    const call: Session.Call = .{
        .name = "lua",
        .turn = 0,
        .id = "a",
        .failed = true,
        .text = "script error: lock wait timed out, request aborted",
        .facts = .{ .recorded = true, .code = 1 },
    };
    try std.testing.expectEqual(.unknown_failure, classify(call).?);
}

test "a nested call the harness did not run is a harness failure" {
    const call: Session.Call = .{
        .name = "read",
        .turn = 0,
        .id = "a",
        .parent = "p",
        .failed = true,
        .text = "not run: tool call nesting limit reached",
    };
    try std.testing.expectEqual(.harness, classify(call).?);
}

const has = std.mem.find;

pub fn classify(call: Session.Call) ?Episode.Kind {
    if (call.failed == false and call.is("bash")) {
        if ((call.facts.code orelse 0) != 0) return .domain;
        const prefix = "[exit code ";
        if (std.mem.findLast(u8, call.text, prefix)) |pos| {
            var parts = std.mem.tokenizeScalar(u8, call.text[pos + prefix.len ..], ',');
            const code = std.fmt.parseInt(u32, parts.next() orelse return null, 10) catch return null;
            if (code != 0) return .domain;
        }
    }
    if (call.failed != true) return null;
    if (call.facts.killed) |killed| return switch (killed) {
        .timed_out => .timeout,
        .aborted, .stopped => .aborted,
    };
    const text = call.text;
    if (!call.facts.recorded) {
        if (has(u8, text, "aborted by user") != null or has(u8, text, "stopped by user") != null) return .aborted;
        if (has(u8, text, "timed out") != null) return .timeout;
    }
    if (has(u8, text, "unknown tool") != null or has(u8, text, "did not offer") != null) return .unknown_tool;
    if (has(u8, text, "invalid arguments") != null) return .invalid_args;
    if (call.is("bash")) {
        if ((call.facts.code orelse 0) != 0 or has(u8, text, "exit code") != null) return .domain;
        return .unknown_failure;
    }
    if (call.is("read") and has(u8, text, "past the last line") != null) return .past_eof;
    if (call.is("lua")) {
        if (has(u8, text, "call a nil value") != null) return .lua_nil;
        if (has(u8, text, "syntax") != null or has(u8, text, "near '") != null) return .lua_syntax;
    }
    if (call.is("edit") and has(u8, text, "edit ") != null) return .edit_abort;
    if (std.mem.startsWith(u8, text, "not run:")) return .harness;
    if (call.parent != null) return .nested_error;
    return .unknown_failure;
}

pub fn detect(arena: std.mem.Allocator, session: Session, out: *Episode.List) !void {
    for (session.calls) |call| {
        if (classify(call)) |kind| try Episode.add(arena, out, kind, call, 1);
    }
}
