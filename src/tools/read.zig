const std = @import("std");
const tools = @import("../tools.zig");
const schema = @import("schema.zig");

pub const definition = .{
    .name = "read",
    .description =
    \\Read files. Each file is returned as a block: a <file path="PATH" start="A"
    \\end="B"> line, then one line per source line formatted LINE:OFFSET| text, then
    \\</file>. OFFSET is the 0-based byte offset of the first byte of that line;
    \\pass it to edit as pos. start and end are 1-based inclusive line numbers.
    \\Output is capped at 2000 lines or 50 KB per call and then names the line to
    \\continue from. A missing, unreadable or binary file gives
    \\<file path="PATH" error="MESSAGE"/> and the other files are still returned.
    ,
    .Args = Args,
    .execute = execute,
};

pub const FileSpec = struct {
    path: schema.String(.{ .description = "File path, relative to the working directory or absolute." }),
    start: ?schema.Integer(.{ .description = "First line, 1-based and inclusive.", .min = 1 }) = null,
    end: ?schema.Integer(.{ .description = "Last line, 1-based and inclusive.", .min = 1 }) = null,
};

pub const Args = struct {
    files: schema.Array(FileSpec, .{ .description = "Files to read.", .min_items = 1 }),
};

pub const Details = struct {
    files: usize,
    lines: usize,
};

pub const Output = struct {
    /// The text the model sees.
    text: []const u8,
    details: Details,
};

pub fn execute(ctx: tools.Context, arena: std.mem.Allocator, args: Args) !Output {
    const cwd = std.Io.Dir.cwd();
    var out: std.ArrayList(u8) = .empty;
    var lines: usize = 0;
    var files_read: usize = 0;
    var capped: ?struct { path: []const u8, line: i64 } = null;

    for (args.files.items) |spec| {
        if (capped != null) break;

        const path = spec.path.value;
        const data = cwd.readFileAlloc(ctx.io, path, arena, .limited(tools.max_file_bytes)) catch |err| {
            try out.print(arena, "<file path=\"{s}\" error=\"{s}\"/>\n", .{ path, @errorName(err) });
            continue;
        };
        if (std.mem.indexOfScalar(u8, data[0..@min(data.len, 8192)], 0) != null) {
            try out.print(arena, "<file path=\"{s}\" error=\"binary file\"/>\n", .{path});
            continue;
        }

        const first: i64 = if (spec.start) |start| start.value else 1;
        const last: i64 = if (spec.end) |end| end.value else std.math.maxInt(i64);
        var body: std.ArrayList(u8) = .empty;
        var last_emitted: i64 = first;
        var line: i64 = 1;
        var offset: usize = 0;
        while (offset < data.len and line <= last) : (line += 1) {
            const newline = std.mem.indexOfScalarPos(u8, data, offset, '\n') orelse data.len;
            if (line >= first) {
                const text = data[offset..newline];
                const full = lines == tools.max_output_lines or
                    out.items.len + body.items.len + text.len + 32 > tools.max_output_bytes;
                if (lines > 0 and full) {
                    capped = .{ .path = path, .line = line };
                    break;
                }
                try body.print(arena, "{d}:{d}| {s}\n", .{ line, offset, text });
                lines += 1;
                last_emitted = line;
            }
            if (newline == data.len) break;
            offset = newline + 1;
        }

        files_read += 1;
        try out.print(arena, "<file path=\"{s}\" start=\"{d}\" end=\"{d}\">\n{s}</file>\n", .{ path, first, last_emitted, body.items });
    }

    if (capped) |cap| {
        try out.print(arena, "[output capped in {s}; continue with start={d}]\n", .{ cap.path, cap.line });
    }

    return .{
        .text = out.items,
        .details = .{ .files = files_read, .lines = lines },
    };
}

const testing = std.testing;

test "read returns one block with byte offsets" {
    var dir = try tools.TestDir.init();
    defer dir.deinit();
    const path = try dir.write("hello.txt", "one\ntwo\nthree\n");

    const result = dir.call("read", .{ .files = &.{.{ .path = path }} });
    try testing.expect(!result.is_error);
    const expected = try std.fmt.allocPrint(
        dir.arena(),
        "<file path=\"{s}\" start=\"1\" end=\"3\">\n" ++
            "1:0| one\n" ++
            "2:4| two\n" ++
            "3:8| three\n" ++
            "</file>\n",
        .{path},
    );
    try testing.expectEqualStrings(expected, result.text);
    try testing.expectEqualStrings("{\"files\":1,\"lines\":3}", result.details_json);
}

test "read returns a line range" {
    var dir = try tools.TestDir.init();
    defer dir.deinit();
    const path = try dir.write("f.txt", "a\nbb\nccc\ndddd\neeeee\n");

    const result = dir.call("read", .{ .files = &.{.{ .path = path, .start = @as(u32, 2), .end = @as(u32, 3) }} });
    try testing.expect(!result.is_error);
    const expected = try std.fmt.allocPrint(
        dir.arena(),
        "<file path=\"{s}\" start=\"2\" end=\"3\">\n" ++
            "2:2| bb\n" ++
            "3:5| ccc\n" ++
            "</file>\n",
        .{path},
    );
    try testing.expectEqualStrings(expected, result.text);
}

test "read returns several files in one call" {
    var dir = try tools.TestDir.init();
    defer dir.deinit();
    const first = try dir.write("x.txt", "alpha\nbeta\n");
    const second = try dir.write("y.txt", "gamma\n");

    const result = dir.call("read", .{ .files = &.{ .{ .path = first }, .{ .path = second } } });
    try testing.expect(!result.is_error);
    const expected = try std.fmt.allocPrint(
        dir.arena(),
        "<file path=\"{s}\" start=\"1\" end=\"2\">\n" ++
            "1:0| alpha\n" ++
            "2:6| beta\n" ++
            "</file>\n" ++
            "<file path=\"{s}\" start=\"1\" end=\"1\">\n" ++
            "1:0| gamma\n" ++
            "</file>\n",
        .{ first, second },
    );
    try testing.expectEqualStrings(expected, result.text);
    try testing.expectEqualStrings("{\"files\":2,\"lines\":3}", result.details_json);
}

test "read offsets are byte offsets for multibyte text and a last line without newline" {
    var dir = try tools.TestDir.init();
    defer dir.deinit();
    const path = try dir.write("u.txt", "h\u{e9}llo\nw\u{f6}rld");

    const result = dir.call("read", .{ .files = &.{.{ .path = path }} });
    try testing.expect(!result.is_error);
    const expected = try std.fmt.allocPrint(
        dir.arena(),
        "<file path=\"{s}\" start=\"1\" end=\"2\">\n" ++
            "1:0| h\u{e9}llo\n" ++
            "2:7| w\u{f6}rld\n" ++
            "</file>\n",
        .{path},
    );
    try testing.expectEqualStrings(expected, result.text);
}

test "read cap names the line to continue from" {
    var dir = try tools.TestDir.init();
    defer dir.deinit();

    var content: std.ArrayList(u8) = .empty;
    for (1..2501) |i| {
        try content.appendSlice(dir.arena(), try std.fmt.allocPrint(dir.arena(), "L{d}\n", .{i}));
    }
    const path = try dir.write("big.txt", content.items);

    const capped = dir.call("read", .{ .files = &.{.{ .path = path }} });
    try testing.expect(!capped.is_error);
    const header = try std.fmt.allocPrint(dir.arena(), "<file path=\"{s}\" start=\"1\" end=\"2000\">\n1:0| L1\n", .{path});
    try testing.expect(std.mem.startsWith(u8, capped.text, header));
    const hint = try std.fmt.allocPrint(dir.arena(), "[output capped in {s}; continue with start=2001]\n", .{path});
    try testing.expect(std.mem.endsWith(u8, capped.text, hint));

    const rest = dir.call("read", .{ .files = &.{.{ .path = path, .start = @as(u32, 2001) }} });
    try testing.expect(!rest.is_error);
    const rest_header = try std.fmt.allocPrint(dir.arena(), "<file path=\"{s}\" start=\"2001\" end=\"2500\">\n", .{path});
    try testing.expect(std.mem.startsWith(u8, rest.text, rest_header));
    try testing.expect(std.mem.indexOf(u8, rest.text, "[output capped") == null);
    try testing.expect(std.mem.endsWith(u8, rest.text, "\n</file>\n"));
}

test "read keeps good files when one file is missing" {
    var dir = try tools.TestDir.init();
    defer dir.deinit();
    const good = try dir.write("good.txt", "ok\n");
    const missing = try dir.path("missing.txt");

    const result = dir.call("read", .{ .files = &.{ .{ .path = missing }, .{ .path = good } } });
    try testing.expect(!result.is_error);
    const error_block = try std.fmt.allocPrint(dir.arena(), "<file path=\"{s}\" error=\"FileNotFound\"/>\n", .{missing});
    try testing.expectStringStartsWith(result.text, error_block);
    const good_block = try std.fmt.allocPrint(dir.arena(), "<file path=\"{s}\" start=\"1\" end=\"1\">\n1:0| ok\n</file>\n", .{good});
    try testing.expect(std.mem.indexOf(u8, result.text, good_block) != null);
    try testing.expectEqualStrings("{\"files\":1,\"lines\":1}", result.details_json);
}

test "read reports a binary file" {
    var dir = try tools.TestDir.init();
    defer dir.deinit();
    const path = try dir.write("bin.dat", "abc\x00def\n");

    const result = dir.call("read", .{ .files = &.{.{ .path = path }} });
    const block = try std.fmt.allocPrint(dir.arena(), "<file path=\"{s}\" error=\"binary file\"/>\n", .{path});
    try testing.expect(std.mem.startsWith(u8, result.text, block));
}

/// The paths with their line ranges.
pub fn renderCall(ctx: tools.CallContext) std.mem.Allocator.Error!tools.Render {
    const args = std.json.parseFromSliceLeaky(Args, ctx.arena, ctx.args_json, .{ .ignore_unknown_fields = true }) catch
        return .{ .content = try tools.content.callLine(ctx.arena, ctx.name, ctx.args_json) };

    var out: std.ArrayList(u8) = .empty;
    for (args.files.items, 0..) |file, index| {
        if (index > 0) try out.appendSlice(ctx.arena, ", ");
        try out.appendSlice(ctx.arena, file.path.value);
        if (file.start) |start| {
            try out.print(ctx.arena, ":{d}", .{start.value});
            if (file.end) |end| try out.print(ctx.arena, "-{d}", .{end.value});
        }
    }
    return .{ .content = try tools.content.callLine(ctx.arena, ctx.name, out.items) };
}

/// How much was read, or the file blocks once the user expands the call.
pub fn renderResult(ctx: tools.ResultContext) std.mem.Allocator.Error!tools.Render {
    if (ctx.expanded) return .{ .content = try tools.content.text(ctx.arena, ctx.text) };
    const details = std.json.parseFromSliceLeaky(Details, ctx.arena, ctx.details_json, .{ .ignore_unknown_fields = true }) catch return .none;
    const line = try std.fmt.allocPrint(ctx.arena, "{d} file(s), {d} lines", .{ details.files, details.lines });
    return .{ .content = try tools.content.text(ctx.arena, line) };
}
