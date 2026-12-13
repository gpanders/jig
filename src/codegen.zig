const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const ir = @import("protocol/codegen/ir.zig");
const protocol = @import("protocol/codegen/codegen.zig");
const json = @import("protocol/codegen/json.zig");
const typescript = @import("protocol/codegen/typescript.zig");
const web = @import("web/codegen.zig");

const backends = [_]ir.Backend{
    typescript.backend,
    json.backend,
};

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const io = init.io;
    const argv = try init.minimal.args.toSlice(arena);
    if (argv.len != 2) return error.ExpectedOutputDirectory;
    var dir = try Io.Dir.cwd().createDirPathOpen(io, argv[1], .{});
    defer dir.close(io);

    try generateProtocol(arena, io, dir);
    try generateProxy(arena, io, dir);
}

fn generateProtocol(arena: Allocator, io: Io, dir: Io.Dir) !void {
    const schema = try protocol.read(arena);
    for (backends) |backend| {
        const file = try dir.createFile(io, backend.filename, .{});
        defer file.close(io);
        var buffer: [8192]u8 = undefined;
        var writer = file.writer(io, &buffer);
        try backend.write(&writer.interface, &schema);
        try writer.flush();
    }
}

fn generateProxy(arena: Allocator, io: Io, dir: Io.Dir) !void {
    const declarations = try web.declarations(arena);
    const file = try dir.createFile(io, "proxy.ts", .{});
    defer file.close(io);
    var buffer: [8192]u8 = undefined;
    var writer = file.writer(io, &buffer);
    try typescript.writeDeclarations(&writer.interface, declarations);
    try writer.flush();
}

test "protocol backends propagate writer errors" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const schema = try protocol.read(arena.allocator());
    for (backends) |backend| {
        var writer: Io.Writer = .failing;
        try std.testing.expectError(error.WriteFailed, backend.write(&writer, &schema));
    }
}
