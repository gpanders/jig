const std = @import("std");
const codegen = @import("../protocol/codegen/codegen.zig");
const Node = @import("../protocol/codegen/ir.zig").Node;
const Cores = @import("Cores.zig");

pub fn declarations(arena: std.mem.Allocator) ![]const Node {
    return codegen.fromTypes(&.{
        .{ Cores.SessionJson, "SessionEntry" },
        .{ Cores.Live, "LiveStatus" },
        .{ Cores.Live.State, "LiveState" },
    }, arena);
}
