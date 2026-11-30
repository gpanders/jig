//! The benchmarks. Each one builds its fixture, then measures the work.

const std = @import("std");

const harness = @import("harness.zig");
const journal = @import("../src/journal.zig");
const markdown = @import("../src/tui/markdown.zig");
const protocol = @import("../src/protocol.zig");
const wire = @import("../src/wire.zig");

const Harness = harness.Harness;
const Result = harness.Result;
const Allocator = std.mem.Allocator;

/// A session id of the shape jig writes.
const session_id = "20260102T030405-0123abcd";
const model = "bench";
/// Where the fixtures are written. The build directory is not in the source.
const fixture_dir = "zig-out/bench";
/// The longest file that `journal.read` accepts here.
const file_limit = 1 << 30;

/// A tool result of this many bytes is like the ones jig writes.
const result_bytes = 100 * 1024;
/// How many lines the markdown fixture holds.
const markdown_lines = 2000;

pub fn journalOpen1(h: *Harness) !Result {
    return journalOpen(h, 1 << 20);
}

pub fn journalOpen8(h: *Harness) !Result {
    return journalOpen(h, 8 << 20);
}

pub fn journalOpen32(h: *Harness) !Result {
    return journalOpen(h, 32 << 20);
}

const Open = struct {
    h: *Harness,
    dir: std.Io.Dir,
};

fn journalOpen(h: *Harness, bytes: usize) !Result {
    const dir = try openFixtureDir(h);
    defer removeFixtureDir(h, dir);
    try writeSession(h, dir, bytes);
    var ctx: Open = .{ .h = h, .dir = dir };
    return h.measure(&ctx, openRun);
}

fn openRun(ctx: *Open) !void {
    var file: journal.Journal = undefined;
    const loaded = try file.open(ctx.h.allocator(), ctx.h.io, ctx.dir, session_id, null);
    defer file.close();
    defer loaded.deinit(ctx.h.allocator());
}

pub fn journalRead8(h: *Harness) !Result {
    return journalRead(h, 8 << 20);
}

const Read = struct {
    h: *Harness,
    text: []const u8,
};

/// Reads a session file into its records, as the replay does for the second
/// time at startup.
fn journalRead(h: *Harness, bytes: usize) !Result {
    const dir = try openFixtureDir(h);
    defer removeFixtureDir(h, dir);
    try writeSession(h, dir, bytes);
    const text = try dir.readFileAlloc(
        h.io,
        session_id ++ journal.extension,
        h.setup,
        .limited(file_limit),
    );
    defer h.setup.free(text);
    var ctx: Read = .{ .h = h, .text = text };
    return h.measure(&ctx, readRun);
}

fn readRun(ctx: *Read) !void {
    var arena_state: std.heap.ArenaAllocator = .init(ctx.h.allocator());
    defer arena_state.deinit();
    const file = try journal.read(arena_state.allocator(), ctx.text);
    std.mem.doNotOptimizeAway(file.path.len);
}

pub fn wireEncode(h: *Harness) !Result {
    const text = try h.setup.alloc(u8, result_bytes);
    defer h.setup.free(text);
    for (text, 0..) |*byte, index| byte.* = if (index % 64 == 63) '\n' else 'x';
    const runs = try h.setup.alloc(protocol.Block.Run, 16);
    defer h.setup.free(runs);
    for (runs, 0..) |*run, index| run.* = .{
        .start = @intCast(index * (result_bytes / runs.len)),
        .len = @intCast(result_bytes / runs.len),
        .style = .{ .bold = index % 2 == 0 },
    };
    const buffer = try h.setup.alloc(u8, result_bytes * 2);
    defer h.setup.free(buffer);
    var ctx: Encode = .{
        .message = .{ .tool_result = .{
            .call_id = "call-1",
            .is_error = false,
            .summary = .{ .text = "a result" },
            .expanded = .{ .text = text, .runs = runs },
        } },
        .buffer = buffer,
    };
    return h.measure(&ctx, encodeRun);
}

const Encode = struct {
    message: protocol.Message,
    buffer: []u8,
};

fn encodeRun(ctx: *Encode) !void {
    var discarding = std.Io.Writer.Discarding.init(ctx.buffer);
    try wire.writeMessage(&discarding.writer, ctx.message);
    std.mem.doNotOptimizeAway(discarding.fullCount());
}

pub fn wireDecode(h: *Harness) !Result {
    const text = try h.setup.alloc(u8, result_bytes);
    defer h.setup.free(text);
    for (text, 0..) |*byte, index| byte.* = if (index % 64 == 63) '\n' else 'x';
    const message: protocol.Message = .{ .tool_result = .{
        .call_id = "call-1",
        .is_error = false,
        .summary = .{ .text = "a result" },
        .expanded = .{ .text = text },
    } };
    var encoding: std.Io.Writer.Allocating = .init(h.setup);
    defer encoding.deinit();
    try wire.writeMessage(&encoding.writer, message);
    var ctx: Decode = .{ .h = h, .line = encoding.written() };
    return h.measure(&ctx, decodeRun);
}

const Decode = struct {
    h: *Harness,
    line: []const u8,
};

/// A notification answers no request, so it needs no method of one.
fn noMethod(_: ?*anyopaque, _: protocol.RequestId) ?std.meta.Tag(protocol.Request.Method) {
    return null;
}

fn decodeRun(ctx: *Decode) !void {
    const message = try wire.readMessage(ctx.h.allocator(), ctx.line, .{ .of = noMethod });
    defer message.deinit(ctx.h.allocator());
    std.mem.doNotOptimizeAway(message.tool_result.expanded.text.len);
}

pub fn markdownParse(h: *Harness) !Result {
    const text = try markdownFixture(h.setup, markdown_lines);
    defer h.setup.free(text);
    var ctx: Parse = .{ .h = h, .text = text };
    return h.measure(&ctx, parseRun);
}

const Parse = struct {
    h: *Harness,
    text: []const u8,
};

fn parseRun(ctx: *Parse) !void {
    var arena_state: std.heap.ArenaAllocator = .init(ctx.h.allocator());
    defer arena_state.deinit();
    const document = try markdown.parse(arena_state.allocator(), ctx.text, .{});
    std.mem.doNotOptimizeAway(document.blocks.len);
}

/// Writes a session of at least `bytes` bytes into `dir`.
fn writeSession(h: *Harness, dir: std.Io.Dir, bytes: usize) !void {
    var file: journal.Journal = undefined;
    try file.create(h.io, dir, session_id, "/work");
    defer file.close();

    const text = try h.setup.alloc(u8, result_bytes);
    defer h.setup.free(text);
    for (text, 0..) |*byte, index| byte.* = if (index % 64 == 63) '\n' else 'x';

    var written: usize = 0;
    var turn: u32 = 0;
    while (written < bytes) : (turn += 1) {
        var id_buffer: [16]u8 = undefined;
        const call_id = try std.mem.print(&id_buffer, "call-{d}", .{turn});
        try file.user("a question about the code");
        try file.assistant(model, .{
            .text = "an answer",
            .tool_calls = &.{.{ .id = call_id, .name = "read", .args_json = "{\"path\":\"a\"}" }},
        }, &.{});
        try file.toolResult(
            call_id,
            false,
            text,
            &.{},
            .{ .text = "a result" },
            .{ .text = text },
        );
        written += text.len * 2;
    }
}

/// A markdown document of `lines` lines with the constructs a reply uses.
fn markdownFixture(gpa: Allocator, lines: usize) ![]u8 {
    var document: std.ArrayList(u8) = .empty;
    errdefer document.deinit(gpa);
    for (0..lines) |index| {
        try document.print(gpa, "{s}", .{switch (index % 8) {
            0 => "## A heading\n\n",
            1 => "A paragraph with `code`, a [link](https://example.com) and *emphasis*.\n\n",
            2 => "- a list item\n",
            3 => "- another item with `code`\n\n",
            4 => "```zig\nconst value = 1;\n```\n\n",
            5 => "> a quote\n\n",
            6 => "| a | b |\n| - | - |\n| 1 | 2 |\n\n",
            else => "A line of text that fills the width of a terminal at eighty columns.\n",
        }});
    }
    return document.toOwnedSlice(gpa);
}

fn openFixtureDir(h: *Harness) !std.Io.Dir {
    return std.Io.Dir.cwd().createDirPathOpen(h.io, fixture_dir, .{});
}

fn removeFixtureDir(h: *Harness, dir: std.Io.Dir) void {
    dir.close(h.io);
    // A fixture that cannot be removed is not worth failing a benchmark over.
    // ziglint-ignore: Z026
    std.Io.Dir.cwd().deleteTree(h.io, fixture_dir) catch {};
}
