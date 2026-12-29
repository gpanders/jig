//! Draws Mermaid diagrams as SVG for the web UI.
//!
//! The host writes the source to the buffer that `input` returns and calls
//! `render`. It then reads the SVG from the output buffer.

const std = @import("std");
const gpa = std.heap.wasm_allocator;

const mermaid = @import("../mermaid/mermaid.zig");

const host = struct {
    /// Returns the number of character cells that a UTF-8 text takes.
    extern "host" fn measure(ptr: [*]const u8, len: usize) u32;
};

var source: std.ArrayList(u8) = .empty;
var output: std.ArrayList(u8) = .empty;
var arena: std.heap.ArenaAllocator = .init(gpa);

/// Returns the address of a buffer for a source of `len` bytes.
export fn input(len: usize) [*]u8 {
    source.clearRetainingCapacity();
    source.resize(gpa, len) catch @trap();
    return source.items.ptr;
}

/// Draws the source in at most `cols` cells when it fits. The cell size is in
/// CSS pixels. `partial` is true while more text can follow. Returns the length
/// of the SVG, or zero when the source is not a supported diagram.
export fn render(cols: u32, cell_width: f32, cell_height: f32, partial: bool) usize {
    _ = arena.reset(.retain_capacity);
    output.clearRetainingCapacity();
    const size: mermaid.scene.Cell = .{ .width = cell_width, .height = cell_height };
    draw(std.math.lossyCast(u16, cols), size, partial) catch @trap();
    return output.items.len;
}

/// Returns the address of the output buffer.
export fn outputPtr() [*]const u8 {
    return output.items.ptr;
}

fn draw(cols: u16, cell: mermaid.scene.Cell, partial: bool) !void {
    const diagram = (try mermaid.parse(arena.allocator(), source.items, .{ .partial = partial })) orelse return;
    const drawn = try diagram.layout(arena.allocator(), cols, &measure);
    var out: std.Io.Writer.Allocating = .fromArrayList(gpa, &output);
    defer output = out.toArrayList();
    try mermaid.svg.write(arena.allocator(), &out.writer, &drawn, cell);
}

fn measure(text: []const u8) u16 {
    return std.math.lossyCast(u16, host.measure(text.ptr, text.len));
}
