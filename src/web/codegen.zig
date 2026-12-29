const std = @import("std");

const codegen = @import("../protocol/codegen/reader.zig");
const typescript = @import("../protocol/codegen/typescript.zig");
const languages = @import("../protocol/languages.zig");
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
    try writer.writeAll(
        \\
        \\/** The language for each known name, file extension, file name, and MIME type, in lowercase. */
        \\export const languages: ReadonlyMap<string, string> = new Map([
        \\
    );
    for (languages.by_hint.keys(), languages.by_hint.values()) |hint, language| {
        try writer.print("  [\"{s}\", \"{s}\"],\n", .{ hint, language });
    }
    try writer.writeAll("]);\n");
}

test "proxy declarations propagate writer errors" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var writer: std.Io.Writer = .failing;
    try std.testing.expectError(error.WriteFailed, write(arena.allocator(), &writer));
}
