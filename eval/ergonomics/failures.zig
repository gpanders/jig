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

test "classify distinguishes lua timeout, runtime, syntax checks, auth, oversize, missing cwd, soft errors" {
    const lua_timeout: Session.Call = .{
        .name = "lua",
        .turn = 0,
        .id = "a",
        .failed = true,
        .facts = .{ .recorded = true },
        .text = "stopped: time limit",
    };
    try std.testing.expectEqual(.timeout, classify(lua_timeout).?);

    const lua_runtime: Session.Call = .{
        .name = "lua",
        .turn = 0,
        .id = "b",
        .failed = true,
        .text = "script:14: invalid pattern capture\nstack traceback:\n\tscript:14: in main chunk",
    };
    try std.testing.expectEqual(.lua_runtime, classify(lua_runtime).?);

    const checked_file_syntax: Session.Call = .{
        .name = "lua",
        .turn = 0,
        .id = "c",
        .failed = true,
        .text = "script:4: SYNTAX_ERR: app.lua:876: 'end' expected near <eof>\nstack traceback:",
    };
    try std.testing.expectEqual(.lua_runtime, classify(checked_file_syntax).?);

    const auth_err: Session.Call = .{
        .name = "svc__query",
        .turn = 0,
        .id = "d",
        .parent = "p",
        .failed = true,
        .text = "user Access token has expired. Sign in again.",
    };
    try std.testing.expectEqual(.auth_error, classify(auth_err).?);

    const oversize: Session.Call = .{
        .name = "svc__list",
        .turn = 0,
        .id = "e",
        .parent = "p",
        .failed = true,
        .text = "Response too large: page=1 returned 30000 characters, over the 24000-character limit",
    };
    try std.testing.expectEqual(.payload_too_large, classify(oversize).?);

    const missing_cwd: Session.Call = .{
        .name = "bash",
        .turn = 0,
        .id = "f",
        .failed = true,
        .text = "/tmp/deleted-dir: FileNotFound",
    };
    try std.testing.expectEqual(.invalid_args, classify(missing_cwd).?);

    const masked_bash: Session.Call = .{
        .name = "bash",
        .turn = 0,
        .id = "g",
        .failed = false,
        .input = .{ .command = "api get | jq .id" },
        .text = "jq: parse error: Invalid numeric literal at line 1",
    };
    try std.testing.expectEqual(.soft_error, classify(masked_bash).?);

    const json_soft_err: Session.Call = .{
        .name = "svc__query",
        .turn = 0,
        .id = "h",
        .parent = "p",
        .failed = false,
        .text = "{\"error\":\"syntax error in query\"}",
    };
    try std.testing.expectEqual(.soft_error, classify(json_soft_err).?);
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

fn isSearchCommand(command: []const u8) bool {
    const trimmed = std.mem.trimStart(u8, command, " \t");
    return std.mem.startsWith(u8, trimmed, "rg ") or
        std.mem.startsWith(u8, trimmed, "grep ") or
        std.mem.startsWith(u8, trimmed, "find ");
}

fn isMaskedBashError(call: Session.Call) bool {
    if (call.text.len == 0 or isSearchCommand(call.input.command)) return false;
    return has(u8, call.text, ": command not found") != null or
        has(u8, call.text, "jq: parse error:") != null or
        has(u8, call.text, "connection reset by peer") != null or
        (has(u8, call.text, "Error: Revision ") != null and has(u8, call.text, " doesn't exist") != null);
}

fn isJsonSoftError(call: Session.Call) bool {
    if (has(u8, call.name, "__") == null) return false;
    const trimmed = std.mem.trimStart(u8, call.text, " \t\r\n");
    if (trimmed.len < 2 or trimmed[0] != '{') return false;
    if (has(u8, trimmed, "\"error\":\"") != null and has(u8, trimmed, "\"error\":\"\"") == null) return true;
    if (has(u8, trimmed, "\"error\": \"") != null and has(u8, trimmed, "\"error\": \"\"") == null) return true;
    if (has(u8, trimmed, "\"source_errors\":{\"") != null or
        has(u8, trimmed, "\"source_errors\": {\"") != null) return true;
    return false;
}

fn isAuthError(text: []const u8) bool {
    return hasIgnoreCase(text, "auth expired") or
        hasIgnoreCase(text, "token has expired") or
        hasIgnoreCase(text, "authentication required") or
        hasIgnoreCase(text, "oauth may be expired");
}

fn isPayloadTooLarge(text: []const u8) bool {
    return hasIgnoreCase(text, "response too large") or
        hasIgnoreCase(text, "exceeded supported limits");
}

fn isInvalidArgs(text: []const u8) bool {
    return hasIgnoreCase(text, "invalid arguments") or
        hasIgnoreCase(text, "validation error") or
        hasIgnoreCase(text, "missing required argument") or
        hasIgnoreCase(text, "unrecognized key:") or
        hasIgnoreCase(text, "provide either '");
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
        if (isMaskedBashError(call)) return .soft_error;
        return null;
    }
    if (call.failed == false) {
        if (isJsonSoftError(call)) return .soft_error;
        return null;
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
    if (call.is("lua") and has(u8, text, "stopped: time limit") != null) return .timeout;
    if (!call.facts.recorded) {
        if (has(u8, text, "aborted by user") != null or has(u8, text, "stopped by user") != null) return .aborted;
        if (has(u8, text, "timed out") != null) return .timeout;
        if (call.parent != null and trimmed.len == 0 and
            has(u8, call.name, "__watch_") != null and (call.elapsed_ms orelse 0) >= 60_000) return .aborted;
    }
    if (has(u8, text, "unknown tool") != null or has(u8, text, "did not offer") != null) return .unknown_tool;
    if (isInvalidArgs(text)) return .invalid_args;
    if (isAuthError(text)) return .auth_error;
    if (isPayloadTooLarge(text)) return .payload_too_large;
    if (call.is("bash")) {
        if (has(u8, text, ": FileNotFound") != null or has(u8, text, ": NotDir") != null) return .invalid_args;
        if ((call.facts.code orelse 0) != 0 or has(u8, text, "exit code") != null) return .domain;
        return .unknown_failure;
    }
    if (call.is("read")) {
        if (has(u8, text, "past the last line") != null) return .past_eof;
        if (has(u8, text, ": FileNotFound") != null or has(u8, text, ": IsDir") != null) return .domain;
    }
    if (call.is("lua")) {
        if (has(u8, text, "call a nil value") != null or has(u8, text, "index a nil value") != null) return .lua_nil;
        if (has(u8, text, "SYNTAX_ERR:") == null and
            (has(u8, text, "script:") != null or has(u8, text, "[string ") != null) and
            (has(u8, text, "syntax") != null or has(u8, text, "near '") != null or
                has(u8, text, "near <eof>") != null or has(u8, text, "' expected") != null))
            return .lua_syntax;
        if (has(u8, text, "script:") != null or has(u8, text, "stack traceback:") != null) return .lua_runtime;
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
