name: []const u8,
task: []const u8,
expected: []const u8,
fixture: []const u8 = "",
path: []const u8 = "input",
answer: []const u8 = "answer",
tools: []const u8 = "'read','write','edit','lua'",
settings: []const u8 = "",
seconds: u32 = 90,
turns: u32 = 12,
requirement: enum { none, read, edit, cwd, job, fanout, mcp } = .none,
const std = @import("std");
const Session = @import("Session.zig");
const Case = @This();

pub fn matches(self: Case, session: Session) bool {
    if (self.requirement == .none) return true;
    for (session.calls) |call| {
        if (call.failed != false) continue;
        switch (self.requirement) {
            .none => unreachable,
            .read => if (call.is("read")) return true,
            .edit => if (call.is("edit")) return true,
            .cwd => if (call.is("bash") and call.input.cwd != null and
                std.mem.find(u8, call.input.command, "cat data") != null) return true,
            .job => if (call.is("bash") and call.input.background and call.completion != null) return true,
            .fanout => if (call.is("lua") and std.mem.find(u8, call.input.script, "parallel") != null and
                std.mem.find(u8, call.input.script, "jig.catalog") != null) return true,
            .mcp => if (call.is("parcel-test__lookup") and call.parent != null) return true,
        }
    }
    return false;
}
