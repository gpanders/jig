//! Counts of the detours an agent took through the installed documentation.

const std = @import("std");
const Session = @import("../Session.zig");
const Friction = @This();
const Str = Session.Str;

test "friction counts repeated pages, searches, errors, and binary inspection" {
    const calls = [_]Session.Call{
        read("/i/share/jig/doc/protocol.md"),
        read("/i/share/jig/doc/protocol.md"),
        read("/work/client.py"),
        bash("grep -n stream_discarded doc/protocol.md", 0),
        bash("grep -rn 'params.calls' doc types", 1),
        bash("grep -n main client.py", 1),
        bash("python3 client.py", 2),
        bash("strings /i/bin/jig | grep reply", 0),
        bash("jig --help", 0),
    };
    const friction = count(&.{ .calls = &calls });
    try std.testing.expectEqual(1, friction.repeated_reads);
    try std.testing.expectEqual(2, friction.searches);
    try std.testing.expectEqual(1, friction.empty_searches);
    try std.testing.expectEqual(1, friction.errors);
    try std.testing.expectEqual(1, friction.inspections);
}

repeated_reads: u32 = 0,
searches: u32 = 0,
empty_searches: u32 = 0,
errors: u32 = 0,
inspections: u32 = 0,

pub fn count(session: *const Session) Friction {
    var friction: Friction = .{};
    for (session.calls, 0..) |call, i| {
        if (call.is("read") and isDocs(call.input.path)) {
            for (session.calls[0..i]) |earlier| {
                if (!earlier.is("read") or !std.mem.eql(u8, earlier.input.path, call.input.path)) continue;
                friction.repeated_reads += 1;
                break;
            }
        }
        const command = if (call.is("bash")) call.input.command else "";
        const search = isDocs(command) and containsAny(command, &.{ "grep", "rg " });
        const empty = search and call.facts.code == 1;
        if (search) friction.searches += 1;
        if (empty) friction.empty_searches += 1;
        if (inspects(command)) friction.inspections += 1;
        const exit_failed = if (call.facts.code) |code| code != 0 else false;
        const grep_miss = call.facts.code == 1 and containsAny(command, &.{"grep"});
        if ((call.failed == true or exit_failed) and !grep_miss) friction.errors += 1;
    }
    return friction;
}

fn isDocs(text: Str) bool {
    return containsAny(text, &.{ "doc/", "types/", " doc", " types" });
}

fn inspects(command: Str) bool {
    return containsAny(command, &.{ "strings ", "otool ", "nm ", "xxd ", "hexdump " }) and
        containsAny(command, &.{ "bin/jig", "which jig" });
}

fn containsAny(text: Str, needles: []const Str) bool {
    for (needles) |needle| if (std.mem.find(u8, text, needle) != null) return true;
    return false;
}

fn read(path: Str) Session.Call {
    return .{ .id = "", .name = "read", .turn = 0, .input = .{ .path = path }, .failed = false };
}

fn bash(command: Str, code: i32) Session.Call {
    return .{
        .id = "",
        .name = "bash",
        .turn = 0,
        .input = .{ .command = command },
        .failed = false,
        .facts = .{ .recorded = true, .code = code },
    };
}
