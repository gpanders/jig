const std = @import("std");

const codegen = @import("../protocol/codegen/reader.zig");
const typescript = @import("../protocol/codegen/typescript.zig");
const Cores = @import("Cores.zig");

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const argv = try init.minimal.args.toSlice(arena);
    if (argv.len != 2) return error.ExpectedOutputFile;
    const file = try std.Io.Dir.cwd().createFile(init.io, argv[1], .{});
    defer file.close(init.io);
    var buffer: [8192]u8 = undefined;
    var writer = file.writer(init.io, &buffer);
    try write(arena, &writer.interface);
    try writer.flush();
}

fn write(arena: std.mem.Allocator, writer: *std.Io.Writer) !void {
    const declarations = try codegen.fromTypes(&.{
        .{ Cores.SessionJson, "SessionEntry" },
        .{ Cores.Live, "LiveStatus" },
        .{ Cores.Live.State, "LiveState" },
    }, arena);
    try typescript.writeDeclarations(writer, declarations);
}

test "proxy declarations propagate writer errors" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var writer: std.Io.Writer = .failing;
    try std.testing.expectError(error.WriteFailed, write(arena.allocator(), &writer));
}
