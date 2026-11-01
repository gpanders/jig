const std = @import("std");
const tools = @import("../tools.zig");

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
    .run = run,
};

pub const FileSpec = struct {
    path: []const u8,
    start: ?u32 = null,
    end: ?u32 = null,

    pub const field_docs = .{
        .path = "File path, relative to the working directory or absolute.",
        .start = "First line, 1-based and inclusive.",
        .end = "Last line, 1-based and inclusive.",
    };
};

pub const Args = struct {
    files: []const FileSpec,

    pub const field_docs = .{
        .files = "Files to read.",
    };
};

fn run(ctx: tools.Context, arena: std.mem.Allocator, args: Args) !tools.Output {
    const cwd = std.Io.Dir.cwd();
    var out: std.ArrayList(u8) = .empty;
    var lines: usize = 0;
    var files_read: usize = 0;
    var capped: ?struct { path: []const u8, line: u32 } = null;

    for (args.files) |spec| {
        if (capped != null) break;

        const data = cwd.readFileAlloc(ctx.io, spec.path, arena, .limited(tools.max_file_bytes)) catch |err| {
            try out.print(arena, "<file path=\"{s}\" error=\"{s}\"/>\n", .{ spec.path, tools.message(err) });
            continue;
        };
        if (std.mem.indexOfScalar(u8, data[0..@min(data.len, 8192)], 0) != null) {
            try out.print(arena, "<file path=\"{s}\" error=\"binary file\"/>\n", .{spec.path});
            continue;
        }

        const first: u32 = @max(spec.start orelse 1, 1);
        const last: u32 = spec.end orelse std.math.maxInt(u32);
        var body: std.ArrayList(u8) = .empty;
        var last_emitted: u32 = first;
        var line: u32 = 1;
        var offset: usize = 0;
        while (offset < data.len and line <= last) : (line += 1) {
            const newline = std.mem.indexOfScalarPos(u8, data, offset, '\n') orelse data.len;
            if (line >= first) {
                const text = data[offset..newline];
                const full = lines == tools.max_output_lines or
                    out.items.len + body.items.len + text.len + 32 > tools.max_output_bytes;
                if (lines > 0 and full) {
                    capped = .{ .path = spec.path, .line = line };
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
        try out.print(arena, "<file path=\"{s}\" start=\"{d}\" end=\"{d}\">\n{s}</file>\n", .{ spec.path, first, last_emitted, body.items });
    }

    if (capped) |cap| {
        try out.print(arena, "[output capped in {s}; continue with start={d}]\n", .{ cap.path, cap.line });
    }

    return .{
        .text = out.items,
        .display = try std.fmt.allocPrint(arena, "read {d} file(s), {d} lines", .{ files_read, lines }),
    };
}

const testing = std.testing;
const support = @import("test_support.zig");

test "read returns one block with byte offsets" {
    var dir = try support.Dir.init();
    defer dir.deinit();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const path = try dir.write(arena, "hello.txt", "one\ntwo\nthree\n");

    const args = try std.fmt.allocPrint(arena, "{{\"files\":[{{\"path\":\"{s}\"}}]}}", .{path});
    const result = dir.call(arena, "read", args);
    try testing.expect(!result.is_error);
    const expected = try std.fmt.allocPrint(
        arena,
        "<file path=\"{s}\" start=\"1\" end=\"3\">\n" ++
            "1:0| one\n" ++
            "2:4| two\n" ++
            "3:8| three\n" ++
            "</file>\n",
        .{path},
    );
    try testing.expectEqualStrings(expected, result.text);
    try testing.expectEqualStrings("read 1 file(s), 3 lines", result.display);
}

test "read returns a line range" {
    var dir = try support.Dir.init();
    defer dir.deinit();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const path = try dir.write(arena, "f.txt", "a\nbb\nccc\ndddd\neeeee\n");

    const args = try std.fmt.allocPrint(arena, "{{\"files\":[{{\"path\":\"{s}\",\"start\":2,\"end\":3}}]}}", .{path});
    const result = dir.call(arena, "read", args);
    try testing.expect(!result.is_error);
    const expected = try std.fmt.allocPrint(
        arena,
        "<file path=\"{s}\" start=\"2\" end=\"3\">\n" ++
            "2:2| bb\n" ++
            "3:5| ccc\n" ++
            "</file>\n",
        .{path},
    );
    try testing.expectEqualStrings(expected, result.text);
}

test "read returns several files in one call" {
    var dir = try support.Dir.init();
    defer dir.deinit();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const first = try dir.write(arena, "x.txt", "alpha\nbeta\n");
    const second = try dir.write(arena, "y.txt", "gamma\n");

    const args = try std.fmt.allocPrint(arena, "{{\"files\":[{{\"path\":\"{s}\"}},{{\"path\":\"{s}\"}}]}}", .{ first, second });
    const result = dir.call(arena, "read", args);
    try testing.expect(!result.is_error);
    const expected = try std.fmt.allocPrint(
        arena,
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
    try testing.expectEqualStrings("read 2 file(s), 3 lines", result.display);
}

test "read offsets are byte offsets for multibyte text and a last line without newline" {
    var dir = try support.Dir.init();
    defer dir.deinit();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const path = try dir.write(arena, "u.txt", "h\u{e9}llo\nw\u{f6}rld");

    const args = try std.fmt.allocPrint(arena, "{{\"files\":[{{\"path\":\"{s}\"}}]}}", .{path});
    const result = dir.call(arena, "read", args);
    try testing.expect(!result.is_error);
    const expected = try std.fmt.allocPrint(
        arena,
        "<file path=\"{s}\" start=\"1\" end=\"2\">\n" ++
            "1:0| h\u{e9}llo\n" ++
            "2:7| w\u{f6}rld\n" ++
            "</file>\n",
        .{path},
    );
    try testing.expectEqualStrings(expected, result.text);
}

test "read cap names the line to continue from" {
    var dir = try support.Dir.init();
    defer dir.deinit();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var content: std.ArrayList(u8) = .empty;
    for (1..2501) |i| {
        try content.appendSlice(arena, try std.fmt.allocPrint(arena, "L{d}\n", .{i}));
    }
    const path = try dir.write(arena, "big.txt", content.items);

    const args = try std.fmt.allocPrint(arena, "{{\"files\":[{{\"path\":\"{s}\"}}]}}", .{path});
    const capped = dir.call(arena, "read", args);
    try testing.expect(!capped.is_error);
    const header = try std.fmt.allocPrint(arena, "<file path=\"{s}\" start=\"1\" end=\"2000\">\n1:0| L1\n", .{path});
    try testing.expect(std.mem.startsWith(u8, capped.text, header));
    const hint = try std.fmt.allocPrint(arena, "[output capped in {s}; continue with start=2001]\n", .{path});
    try testing.expect(std.mem.endsWith(u8, capped.text, hint));

    const rest_args = try std.fmt.allocPrint(arena, "{{\"files\":[{{\"path\":\"{s}\",\"start\":2001}}]}}", .{path});
    const rest = dir.call(arena, "read", rest_args);
    try testing.expect(!rest.is_error);
    const rest_header = try std.fmt.allocPrint(arena, "<file path=\"{s}\" start=\"2001\" end=\"2500\">\n", .{path});
    try testing.expect(std.mem.startsWith(u8, rest.text, rest_header));
    try testing.expect(std.mem.indexOf(u8, rest.text, "[output capped") == null);
    try testing.expect(std.mem.endsWith(u8, rest.text, "\n</file>\n"));
}

test "read keeps good files when one file is missing" {
    var dir = try support.Dir.init();
    defer dir.deinit();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const good = try dir.write(arena, "good.txt", "ok\n");
    const missing = try dir.path(arena, "missing.txt");

    const args = try std.fmt.allocPrint(arena, "{{\"files\":[{{\"path\":\"{s}\"}},{{\"path\":\"{s}\"}}]}}", .{ missing, good });
    const result = dir.call(arena, "read", args);
    try testing.expect(!result.is_error);
    const error_block = try std.fmt.allocPrint(arena, "<file path=\"{s}\" error=\"no such file or directory\"/>\n", .{missing});
    try testing.expect(std.mem.startsWith(u8, result.text, error_block));
    const good_block = try std.fmt.allocPrint(arena, "<file path=\"{s}\" start=\"1\" end=\"1\">\n1:0| ok\n</file>\n", .{good});
    try testing.expect(std.mem.indexOf(u8, result.text, good_block) != null);
    try testing.expectEqualStrings("read 1 file(s), 1 lines", result.display);
}

test "read reports a binary file" {
    var dir = try support.Dir.init();
    defer dir.deinit();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const path = try dir.write(arena, "bin.dat", "abc\x00def\n");

    const args = try std.fmt.allocPrint(arena, "{{\"files\":[{{\"path\":\"{s}\"}}]}}", .{path});
    const result = dir.call(arena, "read", args);
    const block = try std.fmt.allocPrint(arena, "<file path=\"{s}\" error=\"binary file\"/>\n", .{path});
    try testing.expect(std.mem.startsWith(u8, result.text, block));
}
