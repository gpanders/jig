const std = @import("std");
const Io = std.Io;

const ir = @import("codegen/ir.zig");
const json = @import("codegen/json.zig");
const markdown = @import("codegen/markdown.zig");
const protocol = @import("codegen/reader.zig");
const typescript = @import("codegen/typescript.zig");

const backends = [_]ir.Backend{
    typescript.backend,
    json.backend,
    markdown.backend,
};

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const io = init.io;
    const argv = try init.minimal.args.toSlice(arena);
    if (argv.len != 2) return error.ExpectedOutputDirectory;
    var dir = try Io.Dir.cwd().createDirPathOpen(io, argv[1], .{});
    defer dir.close(io);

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

test "protocol backends propagate writer errors" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const schema = try protocol.read(arena.allocator());
    for (backends) |backend| {
        var writer: Io.Writer = .failing;
        try std.testing.expectError(error.WriteFailed, backend.write(&writer, &schema));
    }
}

test "every request, result, message, error, type, and field has a doc comment" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const schema = try protocol.read(arena.allocator());
    var missing: std.ArrayList(u8) = .empty;
    const groups = [_][]const ir.Node{ schema.requests, schema.results, schema.messages, schema.errors, schema.types };
    for (groups) |nodes| {
        for (nodes) |node| try undocumented(arena.allocator(), &missing, node, "");
    }
    try std.testing.expectEqualStrings("", missing.items);
}

fn undocumented(arena: std.mem.Allocator, out: *std.ArrayList(u8), node: ir.Node, parent: []const u8) !void {
    const path = if (node.name.len == 0)
        parent
    else if (parent.len == 0)
        node.name
    else
        try std.mem.join(arena, ".", &.{ parent, node.name });
    if (node.name.len != 0 and node.doc.len == 0) try out.print(arena, "{s}\n", .{path});
    switch (node.kind) {
        .object, .variant, .nullable, .or_false, .array, .map => for (node.fields) |field| {
            try undocumented(arena, out, field, path);
        },
        else => {},
    }
}
