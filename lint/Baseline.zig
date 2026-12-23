//! The number of uses that a check allows in each file. A file must match its
//! number, so that the baseline only goes down.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Ast = std.zig.Ast;

const Finding = @import("Finding.zig");

const Baseline = @This();

code: []const u8,
/// Names what is counted, in the plural.
subject: []const u8,
/// How to fix a use above the baseline.
fix: []const u8,

pub const Count = struct {
    path: []const u8,
    uses: u32,
};

/// Reports the file `path` in `root` when the number of `uses` is not the one in `counts`.
pub fn check(
    self: Baseline,
    arena: Allocator,
    counts: []const Count,
    root: []const u8,
    path: []const u8,
    ast: Ast,
    uses: []const Ast.TokenIndex,
    findings: *std.ArrayList(Finding),
) !void {
    const allowed = for (counts) |entry| {
        if (std.mem.eql(u8, entry.path, path)) break entry.uses;
    } else 0;
    if (uses.len == allowed) return;
    try findings.append(arena, .{
        .code = self.code,
        .path = try arena.print("{s}/{s}", .{ root, path }),
        .line = if (uses.len > 0) ast.tokenLocation(0, uses[0]).line + 1 else 1,
        .message = try arena.print("{d} uses of {s}, the baseline allows {d}: {s}", .{
            uses.len,
            self.subject,
            allowed,
            if (uses.len > allowed) self.fix else "lower it in lint/config.zon",
        }),
    });
}
