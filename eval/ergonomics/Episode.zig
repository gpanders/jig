const std = @import("std");

const Session = @import("../Session.zig");

const Episode = @This();

pub const Kind = enum {
    harness,
    domain,
    aborted,
    unknown_failure,
    timeout,
    invalid_args,
    unknown_tool,
    edit_abort,
    past_eof,
    lua_nil,
    lua_syntax,
    lua_runtime,
    auth_error,
    payload_too_large,
    soft_error,
    nested_error,
    described_error,
    repeated_failure,
    continuation,
    repeated_range,
    compaction_reread,
    poll,
    catalog,
    cd_prefix,
    cwd,
    truncated,
    wait_timeout,
    bash_sleep,
    read_limit,
    read_default,
    edit_size,
    work,
    batch,
    nested,
    described,
    recovery,
    pub fn affected(self: Kind) bool {
        return switch (self) {
            .domain, .aborted, .unknown_failure, .auth_error => false,
            .cwd, .cd_prefix, .read_limit, .read_default, .edit_size => false,
            .truncated, .wait_timeout, .bash_sleep, .compaction_reread => false,
            .recovery, .work, .batch, .nested, .described => false,
            else => true,
        };
    }
};

pub const Outcome = enum { unknown, unresolved, direct, after_read };
pub const List = std.ArrayList(Episode);
kind: Kind,
call: Session.Call,
magnitude: u64,
outcome: Outcome = .unknown,
distance: ?u32 = null,
calls: ?u32 = null,
tokens: ?u64 = null,
ms: ?u64 = null,

pub fn add(arena: std.mem.Allocator, out: *List, kind: Kind, call: Session.Call, magnitude: u64) !void {
    try out.append(arena, .{ .kind = kind, .call = call, .magnitude = magnitude });
}
