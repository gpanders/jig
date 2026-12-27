//! Renders Markdown as HTML for the web UI.
//!
//! The host writes the text to the buffer that `input` returns and calls
//! `render`. The result is valid until the next call of either function.

const std = @import("std");
const gpa = std.heap.wasm_allocator;
const Allocator = std.mem.Allocator;

const markdown = @import("../markdown/markdown.zig");
const Block = markdown.Block;

const host = struct {
    /// Creates the HTML of a code block and returns its length in bytes.
    extern "host" fn code(info: [*]const u8, info_len: usize, text: [*]const u8, text_len: usize, closed: bool) usize;
    /// Writes the HTML of the last code block to `out`.
    extern "host" fn take(out: [*]u8) void;
};

const Result = extern struct {
    html: [*]const u8,
    /// Where the HTML of each block ends.
    ends: [*]const u32,
    blocks: u32,
    /// The number of blocks that cannot change when text is added.
    finished_blocks: u32,
    /// The UTF-16 length of the text of those blocks.
    finished_length: u32,
    has_definitions: u32,
};

var source: std.ArrayList(u8) = .empty;
var arena_state: std.heap.ArenaAllocator = .init(gpa);
var result: Result = undefined;

/// Returns the address of a buffer for a text of `len` bytes.
export fn input(len: usize) [*]u8 {
    source.clearRetainingCapacity();
    source.resize(gpa, len) catch @trap();
    return source.items.ptr;
}

/// Renders each top-level block of the text. `breaks` shows each line end in a
/// paragraph as a line break.
export fn render(breaks: bool) *const Result {
    _ = arena_state.reset(.{ .retain_with_limit = 1 << 20 });
    write(arena_state.allocator(), source.items, breaks) catch @trap();
    return &result;
}

fn write(arena: Allocator, text: []const u8, breaks: bool) !void {
    const options: markdown.Options = .{ .sources = false, .bare_links = true, .keep_tabs = true };
    const whole = try markdown.parse(arena, text, options);
    const finished_length = try markdown.finishedLength(arena, text, whole);
    const finished = if (finished_length > 0)
        (try markdown.parse(arena, text[0..finished_length], options)).blocks
    else
        &.{};
    const rest = if (finished_length > 0)
        (try markdown.parse(arena, text[finished_length..], options)).blocks
    else
        whole.blocks;

    var html: std.ArrayList(u8) = .empty;
    const ends = try arena.alloc(u32, finished.len + rest.len);
    for (ends, 0..) |*end, i| {
        const block = if (i < finished.len) finished[i] else rest[i - finished.len];
        try html.appendSlice(arena, try markdown.toHtml(arena, &.{block}, .{
            .breaks = breaks,
            .link_attributes = " target=\"_blank\" rel=\"noopener noreferrer\"",
            .remote_images = false,
            .code = &writeCode,
        }));
        end.* = @intCast(html.items.len);
    }
    result = .{
        .html = html.items.ptr,
        .ends = ends.ptr,
        .blocks = @intCast(ends.len),
        .finished_blocks = @intCast(finished.len),
        .finished_length = @intCast(try std.unicode.calcUtf16LeLen(text[0..finished_length])),
        .has_definitions = @intFromBool(whole.has_definitions),
    };
}

fn writeCode(arena: Allocator, out: *std.ArrayList(u8), code: Block.Code) Allocator.Error!void {
    const info = code.info.text;
    const text = code.text.text;
    const len = host.code(info.ptr, info.len, text.ptr, text.len, code.closed);
    try out.ensureUnusedCapacity(arena, len);
    host.take(out.unusedCapacitySlice().ptr);
    out.items.len += len;
}
