const std = @import("std");

const Session = @import("../Session.zig");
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

test "classify detects capitalized MCP invalid arguments, lua nil-index, and legacy bash timeouts" {
    const mcp_err: Session.Call = .{
        .name = "api__get",
        .turn = 0,
        .id = "a",
        .parent = "p",
        .failed = true,
        .text = "Input validation error: Invalid arguments for tool get: missing id",
    };
    try std.testing.expectEqual(.invalid_args, classify(mcp_err).?);

    const lua_index: Session.Call = .{
        .name = "lua",
        .turn = 0,
        .id = "b",
        .failed = true,
        .text = "script:1: attempt to index a nil value (field 'portal')",
    };
    try std.testing.expectEqual(.lua_nil, classify(lua_index).?);

    const legacy_timeout: Session.Call = .{
        .name = "bash",
        .turn = 0,
        .id = "c",
        .failed = false,
        .text = "output\n[timed out after 120s, killed, elapsed 120.00s]",
    };
    try std.testing.expectEqual(.timeout, classify(legacy_timeout).?);

    const legacy_abort: Session.Call = .{
        .name = "bash",
        .turn = 0,
        .id = "d",
        .failed = false,
        .text = "[aborted by user, elapsed 0.96s]",
    };
    try std.testing.expectEqual(.aborted, classify(legacy_abort).?);
}

test "classify detects Pydantic validation errors, read FileNotFound as domain, core stop, and lua eof syntax" {
    const pydantic: Session.Call = .{
        .name = "api__search",
        .turn = 0,
        .id = "a",
        .parent = "p",
        .failed = true,
        .text = "1 validation error for search\nquery: Field required",
    };
    try std.testing.expectEqual(.invalid_args, classify(pydantic).?);

    const missing: Session.Call = .{
        .name = "read",
        .turn = 0,
        .id = "b",
        .failed = true,
        .text = "/repo/BUILD.bazel: FileNotFound",
    };
    try std.testing.expectEqual(.domain, classify(missing).?);

    const is_dir: Session.Call = .{
        .name = "read",
        .turn = 0,
        .id = "c",
        .failed = true,
        .text = "/repo/src: IsDir",
    };
    try std.testing.expectEqual(.domain, classify(is_dir).?);

    const stopped: Session.Call = .{
        .name = "lua",
        .turn = 0,
        .id = "d",
        .failed = true,
        .text = "result unknown: the core stopped",
    };
    try std.testing.expectEqual(.aborted, classify(stopped).?);

    const eof_syntax: Session.Call = .{
        .name = "lua",
        .turn = 0,
        .id = "e",
        .failed = true,
        .text = "script:13: '}' expected (to close '{' at line 883) near '='",
    };
    try std.testing.expectEqual(.lua_syntax, classify(eof_syntax).?);

    const nested_aborted: Session.Call = .{
        .name = "svc__watch_event",
        .turn = 0,
        .id = "f",
        .parent = "p",
        .failed = true,
        .facts = .{ .recorded = true, .killed = .aborted },
    };
    try std.testing.expectEqual(.aborted, classify(nested_aborted).?);

    const legacy_hidden_watch: Session.Call = .{
        .name = "svc__watch_event",
        .turn = 0,
        .id = "g",
        .parent = "p",
        .failed = true,
        .elapsed_ms = 600_000,
    };
    try std.testing.expectEqual(.aborted, classify(legacy_hidden_watch).?);

    const short_hidden_watch: Session.Call = .{
        .name = "svc__watch_event",
        .turn = 0,
        .id = "h",
        .parent = "p",
        .failed = true,
        .elapsed_ms = 2_000,
    };
    try std.testing.expectEqual(.nested_error, classify(short_hidden_watch).?);

    const hidden_non_watch: Session.Call = .{
        .name = "svc__fetch",
        .turn = 0,
        .id = "i",
        .parent = "p",
        .failed = true,
        .elapsed_ms = 600_000,
    };
    try std.testing.expectEqual(.nested_error, classify(hidden_non_watch).?);
}

const has = std.mem.find;

fn hasIgnoreCase(haystack: []const u8, needle: []const u8) bool {
    if (needle.len == 0) return true;
    if (haystack.len < needle.len) return false;
    for (0..haystack.len - needle.len + 1) |i| {
        if (std.ascii.eqlIgnoreCase(haystack[i .. i + needle.len], needle)) return true;
    }
    return false;
}

pub fn classify(call: Session.Call) ?Episode.Kind {
    if (call.failed == false and call.is("bash")) {
        if (call.facts.killed) |killed| return switch (killed) {
            .timed_out => .timeout,
            .aborted, .stopped => .aborted,
        };
        if (!call.facts.recorded) {
            if (has(u8, call.text, "[aborted by user") != null or
                has(u8, call.text, "[stopped by user") != null) return .aborted;
            if (has(u8, call.text, "[timed out after ") != null) return .timeout;
        }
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
    const trimmed = std.mem.trim(u8, text, " \t\r\n");
    if (std.mem.eql(u8, trimmed, "interrupted") or
        std.mem.eql(u8, trimmed, "result unknown: the core stopped")) return .aborted;
    if (!call.facts.recorded) {
        if (has(u8, text, "aborted by user") != null or has(u8, text, "stopped by user") != null) return .aborted;
        if (has(u8, text, "timed out") != null) return .timeout;
        if (call.parent != null and trimmed.len == 0 and
            has(u8, call.name, "__watch_") != null and (call.elapsed_ms orelse 0) >= 60_000) return .aborted;
    }
    if (has(u8, text, "unknown tool") != null or has(u8, text, "did not offer") != null) return .unknown_tool;
    if (hasIgnoreCase(text, "invalid arguments") or hasIgnoreCase(text, "validation error")) return .invalid_args;
    if (call.is("bash")) {
        if ((call.facts.code orelse 0) != 0 or has(u8, text, "exit code") != null) return .domain;
        return .unknown_failure;
    }
    if (call.is("read")) {
        if (has(u8, text, "past the last line") != null) return .past_eof;
        if (has(u8, text, ": FileNotFound") != null or has(u8, text, ": IsDir") != null) return .domain;
    }
    if (call.is("lua")) {
        if (has(u8, text, "call a nil value") != null or has(u8, text, "index a nil value") != null) return .lua_nil;
        if (has(u8, text, "syntax") != null or has(u8, text, "near '") != null or
            has(u8, text, "near <eof>") != null or has(u8, text, "' expected") != null) return .lua_syntax;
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
