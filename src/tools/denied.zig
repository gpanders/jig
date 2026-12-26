const std = @import("std");

const denials = @import("../sandbox/denials.zig");
const sandbox = @import("../sandbox/sandbox.zig");
const tools = @import("tools.zig");

/// At most this many denials show, so that a command that is denied in a
/// loop does not fill the result.
const max_explained = 8;

/// A line for each thing that the sandbox denied.
pub fn explain(
    env: tools.Env,
    arena: std.mem.Allocator,
    denied: []const denials.Denial,
) std.mem.Allocator.Error![]const []const u8 {
    var lines: std.ArrayList([]const u8) = .empty;
    const render: tools.RenderContext = .{ .cwd = if (env.sandbox) |limits| limits.cwd else "" };
    for (denied[0..@min(denied.len, max_explained)]) |denial| {
        const access: ?sandbox.Access = if (std.mem.startsWith(u8, denial.operation, "file-write"))
            .write
        else if (std.mem.startsWith(u8, denial.operation, "file-read"))
            .read
        else
            null;
        const what = if (access) |given| switch (given) {
            .write => "a write to",
            .read => "a read of",
        } else if (std.mem.startsWith(u8, denial.operation, "network"))
            "a connection to"
        else if (std.mem.startsWith(u8, denial.operation, "process-exec"))
            "running"
        else if (std.mem.eql(u8, denial.operation, "signal"))
            "a signal to"
        else
            denial.operation;
        const target = if (std.mem.eql(u8, denial.operation, "signal"))
            signalled(denial.target)
        else
            render.path(denial.target);
        var out: std.ArrayList(u8) = .empty;
        try out.print(
            arena,
            "sandbox denied {s}{s}{s} by {s}",
            .{ what, if (target.len == 0) "" else " ", target, denial.process },
        );
        if (env.sandbox) |limits| {
            if (limits.hints) |hints| {
                if (access) |given| {
                    if (denial.target.len > 0) {
                        const names = try hints.may(hints.ctx, arena, limits.places, given, denial.target);
                        if (names.len > 0) {
                            try out.print(
                                arena,
                                "; {s} may {s} there",
                                .{ try std.mem.join(arena, ", ", names), if (given == .write) "write" else "read" },
                            );
                        }
                    }
                }
            }
        }
        try lines.append(arena, out.items);
    }
    if (denied.len > max_explained) {
        try lines.append(arena, try arena.print("sandbox denied {d} more", .{denied.len - max_explained}));
    }
    return lines.items;
}

/// The process in the target of a signal denial, such as `others [sleep(12)] signum:15`.
fn signalled(target: []const u8) []const u8 {
    const start = std.mem.findScalar(u8, target, '[') orelse return target;
    const end = std.mem.findScalarPos(u8, target, start, ']') orelse return target;
    return target[start + 1 .. end];
}
