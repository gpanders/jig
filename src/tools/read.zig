const std = @import("std");

const schema = @import("schema.zig");
const tools = @import("tools.zig");
const default_limit = tools.max_output_lines;

/// The most an image may hold. APIs take no more than 5 MB.
pub const max_image_bytes = tools.content.max_image_bytes;

const capped_note = std.fmt.comptimePrint("output capped at {d} KB", .{tools.max_output_bytes / 1024});
/// The most bytes scanned after the last line read to count the lines of a file.
const max_count_bytes = 8 * 1024 * 1024;

pub const definition = .{
    .name = "read",
    .icon = "file",
    .description = std.fmt.comptimePrint(
        \\Read a text file or an image. Returns one line per source line formatted
        \\LINE│ text, where LINE is the 1-based line number. Output is capped at {d} KB. A
        \\line that cannot fit is cut. When lines remain, the output ends with a note
        \\such as [continue with offset=N; T lines total]. The total is left out when
        \\more than {d} MB remain. A PNG, JPEG, GIF or WebP image of up to
        \\{d} MB comes back as an image, whatever the file is named. A missing,
        \\unreadable or other binary file, or an offset past the last line, fails the
        \\call.
    , .{ tools.max_output_bytes / 1024, max_count_bytes / (1024 * 1024), max_image_bytes / (1024 * 1024) }),
    .prompt = &.{
        "Read files before changing them. Request independent reads in one reply.",
        std.fmt.comptimePrint(
            "Omit offset and limit to read a whole file of up to {d} lines and {d} KB.",
            .{ default_limit, tools.max_output_bytes / 1024 },
        ),
        "For larger files, select the relevant lines with offset and limit.",
    },
    .annotations = tools.Annotations{ .read_only = true },
    .Args = Args,
    .execute = execute,
};

pub const Args = struct {
    path: schema.String(.{ .description = "File path, relative to the working directory or absolute." }),
    offset: ?schema.Integer(.{ .description = "First line to read. Default: 1.", .min = 1 }) = null,
    limit: ?schema.Integer(
        .{ .description = std.fmt.comptimePrint("How many lines to read. Default: {d}.", .{default_limit}), .min = 1 },
    ) = null,
};

pub const Details = struct {
    /// Path of the file read.
    path: []const u8 = "",
    /// The number of the first line read.
    first: usize,
    /// The number of the last line read, one less than `first` when none was.
    last: usize,
    /// Whether the last line read ends with a newline in the file.
    newline: bool,
    /// Whether lines remain after the last one read, or it was cut.
    truncated: bool,
    /// The size of the image read, in bytes.
    bytes: usize = 0,
};

/// What `resultData` returns: the lines of a text file, or the type and size of
/// an image.
pub const Data = struct {
    path: ?[]const u8 = null,
    /// The lines read, without their numbers.
    content: ?[]const u8 = null,
    offset: ?usize = null,
    last: ?usize = null,
    truncated: ?bool = null,
    media_type: ?[]const u8 = null,
    bytes: ?usize = null,
};

pub const Output = struct {
    /// The text for the model.
    text: []const u8,
    details: Details,
    /// The image in the file, also for the model.
    images: []const tools.Image = &.{},
};

pub fn execute(
    env: tools.Env,
    detail: tools.Detail,
    arena: std.mem.Allocator,
    args: Args,
) !Output {
    const path = try env.resolve(arena, args.path.value);
    const first: usize = if (args.offset) |offset| @intCast(offset.value) else 1;
    const end = first +| if (args.limit) |limit| @as(usize, @intCast(limit.value)) else default_limit;
    try tools.permit(env, detail, arena, .read, path);
    const file_dir = statAndOpenRegular(env.io, path) catch |err| switch (err) {
        error.NotRegularFile => return fail(detail, arena, "{s}: not a regular file", .{path}),
        else => return tools.pathError(detail, arena, path, err),
    };
    const stat = file_dir.stat;
    const file = file_dir.file;
    defer file.close(env.io);
    var reader = file.reader(env.io, try arena.alloc(u8, tools.max_output_bytes));
    const in = &reader.interface;
    in.fill(8192) catch |err| switch (err) {
        error.EndOfStream => {},
        error.ReadFailed => return tools.pathError(detail, arena, path, reader.err.?),
    };
    if (imageType(in.buffered())) |media_type| {
        if (stat.size > max_image_bytes) {
            const megabytes = @as(f64, @floatFromInt(stat.size)) / (1024 * 1024);
            return fail(
                detail,
                arena,
                "{s}: the image has {d:.1} MB, more than the {d} MB a model takes; make it smaller first",
                .{ path, megabytes, max_image_bytes / (1024 * 1024) },
            );
        }
        const bytes = in.allocRemaining(arena, .limited(max_image_bytes + 1)) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.StreamTooLong => return fail(
                detail,
                arena,
                "{s}: the image grew past {d} MB while it was read",
                .{ path, max_image_bytes / (1024 * 1024) },
            ),
            error.ReadFailed => return tools.pathError(detail, arena, path, reader.err orelse error.ReadFailed),
        };
        const encoder = std.base64.standard.Encoder;
        const data = try arena.alloc(u8, encoder.calcSize(bytes.len));
        _ = encoder.encode(data, bytes);
        const images = try arena.dupe(tools.Image, &.{.{ .media_type = media_type, .data = data }});
        return .{
            .text = try arena.print("{s}: {s}, {s}", .{ path, media_type, try tools.sizeText(arena, bytes.len) }),
            .details = .{ .first = 1, .last = 0, .newline = false, .truncated = false, .bytes = bytes.len },
            .images = images,
        };
    }
    if (std.mem.findScalar(u8, in.buffered()[0..@min(8192, in.bufferedLen())], 0) != null) {
        return fail(detail, arena, "{s}: binary file", .{path});
    }

    var line: usize = 1;
    while (line < first) : (line += 1) {
        const next = (peekLine(in) catch break) orelse break;
        takeLine(in, next) catch break;
    }
    var out: std.ArrayList(u8) = .empty;
    var cut = false;
    var newline = false;
    while (line < end) : (line += 1) {
        const next = (peekLine(in) catch break) orelse break;
        const room = reserve(line);
        var text = next.text;
        if (!std.unicode.utf8ValidateSlice(text)) text = try arena.print("{f}", .{std.unicode.fmtUtf8(text)});
        if (out.items.len + room + text.len > tools.max_output_bytes) {
            if (out.items.len > 0) {
                break;
            }
            text = text[0..tools.content.cut(text, tools.max_output_bytes - room)];
            cut = true;
        }
        try out.print(arena, "{d}│ {s}\n", .{ line, text });
        newline = next.newline and !cut;
        takeLine(in, next) catch break;
        if (cut) {
            line += 1;
            break;
        }
    }
    const more = if (in.peekByte()) |_| true else |_| false;
    const remaining: ?usize = if (more) countLines(in) catch null else 0;
    if (reader.err) |err| {
        return tools.pathError(detail, arena, path, err);
    }
    const last = line - 1;
    if (last < first and first > 1) {
        return fail(detail, arena, "{s}: offset {d} is past the last line {d}", .{ path, first, last });
    }

    if (last < first) {
        try out.appendSlice(arena, "[empty file]\n");
    } else if (cut and more) {
        try out.print(arena, "[line {d} was cut; continue with offset={d}", .{ last, line });
        try appendTotal(arena, &out, last, remaining);
    } else if (cut) {
        try out.print(arena, "[line {d} was cut]\n", .{last});
    } else if (more and line < end) {
        try out.print(arena, "[" ++ capped_note ++ "; continue with offset={d}", .{line});
        try appendTotal(arena, &out, last, remaining);
    } else if (more) {
        try out.print(arena, "[continue with offset={d}", .{line});
        try appendTotal(arena, &out, last, remaining);
    }
    return .{
        .text = out.items,
        .details = .{ .path = path, .first = first, .last = last, .newline = newline, .truncated = cut or more },
    };
}

/// Result of reading a file for an `@` prompt attachment using default `read`
/// eligibility limits without invoking tool hooks or returning partial prefixes.
pub const AttachmentRead = union(enum) {
    text: struct {
        path: []const u8,
        content: []const u8,
        lines: usize,
        bytes: u64,
    },
    path_only: struct {
        path: []const u8,
        lines: ?usize,
        bytes: u64,
    },
    image: struct {
        path: []const u8,
        media_type: []const u8,
        data: []const u8,
        bytes: usize,
    },
    err: []const u8,
};

/// Reads `raw_path` against `env` using the same sandbox, regular-file, binary,
/// image, and default-read cutoff rules as `read.execute`.
pub fn readForAttachment(
    env: tools.Env,
    arena: std.mem.Allocator,
    raw_path: []const u8,
) std.mem.Allocator.Error!AttachmentRead {
    const path = try env.resolve(arena, raw_path);
    if (try tools.refusal(env, arena, .read, path)) |reason| {
        return .{ .err = try arena.print("{s}: {s}", .{ path, reason }) };
    }
    const file_dir = statAndOpenRegular(env.io, path) catch |err| switch (err) {
        error.NotRegularFile => return .{ .err = try arena.print("{s}: not a regular file", .{path}) },
        else => return .{ .err = try arena.print("{s}: {s}", .{ path, @errorName(err) }) },
    };
    const stat = file_dir.stat;
    const file = file_dir.file;
    defer file.close(env.io);
    var reader = file.reader(env.io, try arena.alloc(u8, tools.max_output_bytes));
    const in = &reader.interface;
    in.fill(8192) catch |err| switch (err) {
        error.EndOfStream => {},
        error.ReadFailed => {
            const io_err = reader.err orelse error.ReadFailed;
            return .{ .err = try arena.print("{s}: {s}", .{ path, @errorName(io_err) }) };
        },
    };
    if (imageType(in.buffered())) |media_type| {
        return readAttachmentImage(arena, in, &reader, path, media_type, stat.size);
    }
    if (std.mem.findScalar(u8, in.buffered()[0..@min(8192, in.bufferedLen())], 0) != null) {
        return .{ .err = try arena.print("{s}: binary file", .{path}) };
    }
    return readAttachmentText(arena, in, &reader, path, stat.size);
}

fn statAndOpenRegular(io: std.Io, path: []const u8) !struct { stat: std.Io.File.Stat, file: std.Io.File } {
    const cwd: std.Io.Dir = .cwd();
    const stat = try cwd.statFile(io, path, .{});
    if (stat.kind != .file) return error.NotRegularFile;
    return .{ .stat = stat, .file = try cwd.openFile(io, path, .{}) };
}

fn readAttachmentImage(
    arena: std.mem.Allocator,
    in: *std.Io.Reader,
    reader: *std.Io.File.Reader,
    path: []const u8,
    media_type: []const u8,
    stat_size: u64,
) std.mem.Allocator.Error!AttachmentRead {
    if (stat_size > max_image_bytes) {
        const megabytes = @as(f64, @floatFromInt(stat_size)) / (1024 * 1024);
        return .{ .err = try arena.print(
            "{s}: the image has {d:.1} MB, more than the {d} MB a model takes",
            .{ path, megabytes, max_image_bytes / (1024 * 1024) },
        ) };
    }
    const bytes = in.allocRemaining(arena, .limited(max_image_bytes + 1)) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.StreamTooLong => return .{ .err = try arena.print(
            "{s}: the image grew past {d} MB while it was read",
            .{ path, max_image_bytes / (1024 * 1024) },
        ) },
        error.ReadFailed => {
            const io_err = reader.err orelse error.ReadFailed;
            return .{ .err = try arena.print("{s}: {s}", .{ path, @errorName(io_err) }) };
        },
    };
    const encoder = std.base64.standard.Encoder;
    const data = try arena.alloc(u8, encoder.calcSize(bytes.len));
    _ = encoder.encode(data, bytes);
    return .{ .image = .{ .path = path, .media_type = media_type, .data = data, .bytes = bytes.len } };
}

fn readAttachmentText(
    arena: std.mem.Allocator,
    in: *std.Io.Reader,
    reader: *std.Io.File.Reader,
    path: []const u8,
    stat_size: u64,
) std.mem.Allocator.Error!AttachmentRead {
    var raw_out: std.ArrayList(u8) = .empty;
    var formatted_len: usize = 0;
    var line: usize = 1;
    const end = 1 + default_limit;
    while (line < end) : (line += 1) {
        const next = (peekLine(in) catch break) orelse break;
        const room = reserve(line);
        var formatted = next.text;
        if (!std.unicode.utf8ValidateSlice(formatted)) {
            formatted = try arena.print("{f}", .{std.unicode.fmtUtf8(formatted)});
        }
        if (formatted_len + room + formatted.len > tools.max_output_bytes) {
            const remaining = countLines(in) catch null;
            return .{ .path_only = .{
                .path = path,
                .lines = if (remaining) |count| (line - 1) + count else null,
                .bytes = stat_size,
            } };
        }
        formatted_len += std.fmt.count("{d}│ {s}\n", .{ line, formatted });
        try raw_out.appendSlice(arena, formatted);
        if (next.newline) try raw_out.append(arena, '\n');
        takeLine(in, next) catch break;
    }
    const more = if (in.peekByte()) |_| true else |_| false;
    if (more) {
        const remaining = countLines(in) catch null;
        return .{ .path_only = .{
            .path = path,
            .lines = if (remaining) |count| (line - 1) + count else null,
            .bytes = stat_size,
        } };
    }
    if (reader.err) |err| {
        return .{ .err = try arena.print("{s}: {s}", .{ path, @errorName(err) }) };
    }
    return .{ .text = .{
        .path = path,
        .content = raw_out.items,
        .lines = line - 1,
        .bytes = stat_size,
    } };
}

/// The media type of an image that starts with `bytes`, or null.
pub const imageType = tools.content.imageType;

/// Structured read result: raw lines, start/end line numbers and whether more
/// lines follow.
pub fn resultData(arena: std.mem.Allocator, output: Output) std.mem.Allocator.Error!Data {
    const details = output.details;
    if (output.images.len > 0) return .{ .media_type = output.images[0].media_type, .bytes = details.bytes };
    const text = output.text;
    var lines: std.ArrayList(u8) = try .initCapacity(arena, text.len);
    var at: usize = 0;
    for (details.first..details.last + 1) |number| {
        const start = at + std.fmt.count("{d}│ ", .{number});
        const newline = std.mem.findScalarPos(u8, text, start, '\n') orelse text.len;
        const end = if (number < details.last or details.newline) newline + 1 else newline;
        lines.appendSliceAssumeCapacity(text[start..end]);
        at = newline + 1;
    }
    return .{
        .path = if (details.path.len > 0) details.path else null,
        .content = lines.items,
        .offset = details.first,
        .last = details.last,
        .truncated = details.truncated,
    };
}

/// Room for the prefix of `line` and the longest note that can follow it.
fn reserve(line: usize) usize {
    const cut_note = std.fmt.count("[line {d} was cut; continue with offset={d}]\n", .{ line, line + 1 });
    const capped = std.fmt.count("[" ++ capped_note ++ "; continue with offset={d}]\n", .{line + 1});
    const total = std.fmt.count("; {d} lines total", .{std.math.maxInt(usize)});
    return std.fmt.count("{d}│ \n", .{line}) + @max(cut_note, capped) + total;
}

fn appendTotal(arena: std.mem.Allocator, out: *std.ArrayList(u8), last: usize, remaining: ?usize) !void {
    if (remaining) |count| try out.print(arena, "; {d} lines total", .{last + count});
    try out.appendSlice(arena, "]\n");
}

/// The number of lines left in `in`, or null when more than `max_count_bytes`
/// remain.
fn countLines(in: *std.Io.Reader) error{ReadFailed}!?usize {
    var lines: usize = 0;
    var bytes: usize = 0;
    var newline = true;
    while (bytes <= max_count_bytes) {
        const chunk = in.buffered();
        if (chunk.len == 0) {
            in.fillMore() catch |err| switch (err) {
                error.EndOfStream => return lines + @intFromBool(!newline),
                error.ReadFailed => return error.ReadFailed,
            };
            continue;
        }
        lines += std.mem.countScalar(u8, chunk, '\n');
        newline = chunk[chunk.len - 1] == '\n';
        bytes += chunk.len;
        in.tossBuffered();
    }
    return null;
}

fn fail(
    detail: tools.Detail,
    arena: std.mem.Allocator,
    comptime fmt: []const u8,
    args: anytype,
) error{ReadFailed} {
    if (detail.slot) |slot| {
        slot.* = arena.print(fmt, args) catch null;
    }
    return error.ReadFailed;
}

const Line = struct {
    /// The line without its newline, or as much of it as the buffer holds.
    text: []const u8,
    newline: bool,
};

/// The next line, without consuming it; null at the end of the file.
fn peekLine(in: *std.Io.Reader) error{ReadFailed}!?Line {
    if (in.peekDelimiterInclusive('\n')) |line| {
        return .{ .text = line[0 .. line.len - 1], .newline = true };
    } else |err| switch (err) {
        error.EndOfStream, error.StreamTooLong => {},
        error.ReadFailed => return error.ReadFailed,
    }
    const rest = in.buffered();
    return if (rest.len == 0) null else .{ .text = rest, .newline = false };
}

/// Consumes a line from `peekLine`, newline included.
fn takeLine(in: *std.Io.Reader, line: Line) error{ReadFailed}!void {
    in.toss(line.text.len + @intFromBool(line.newline));
    if (line.newline) {
        return;
    }
    _ = try in.discardDelimiterExclusive('\n');
    in.toss(@intFromBool(in.bufferedLen() > 0));
}

const testing = std.testing;

test "read returns the lines with their numbers" {
    var dir: tools.TestDir = try .init(testing.io);
    defer dir.deinit();
    const path = try dir.write("hello.txt", "one\ntwo\nthree\n");

    const result = dir.call("read", .{ .path = path });
    try testing.expect(!result.is_error);
    try testing.expectEqualStrings("1│ one\n2│ two\n3│ three\n", result.text);
    try testing.expectEqualStrings(
        try dir.arena().print(
            "{{\"path\":\"{s}\",\"content\":\"one\\ntwo\\nthree\\n\",\"offset\":1,\"last\":3,\"truncated\":false}}",
            .{path},
        ),
        result.details_json,
    );
    try testing.expectEqualStrings("3 lines", try tools.content.plain(dir.arena(), result.summary));
    try testing.expectEqual(tools.content.Role.muted, result.summary[0].style.role);
}

test "read returns limit lines from offset and gives the next offset and the line count" {
    var dir: tools.TestDir = try .init(testing.io);
    defer dir.deinit();
    const path = try dir.write("f.txt", "a\nbb\nccc\ndddd\neeeee\n");

    const middle = dir.call("read", .{ .path = path, .offset = @as(u32, 2), .limit = @as(u32, 2) });
    try testing.expect(!middle.is_error);
    try testing.expectEqualStrings("2│ bb\n3│ ccc\n[continue with offset=4; 5 lines total]\n", middle.text);
    try testing.expectEqualStrings(
        try dir.arena().print(
            "{{\"path\":\"{s}\",\"content\":\"bb\\nccc\\n\",\"offset\":2,\"last\":3,\"truncated\":true}}",
            .{path},
        ),
        middle.details_json,
    );

    const end = dir.call("read", .{ .path = path, .offset = @as(u32, 4), .limit = @as(u32, 2) });
    try testing.expectEqualStrings("4│ dddd\n5│ eeeee\n", end.text);
    try testing.expectEqualStrings(
        try dir.arena().print(
            "{{\"path\":\"{s}\",\"content\":\"dddd\\neeeee\\n\",\"offset\":4,\"last\":5,\"truncated\":false}}",
            .{path},
        ),
        end.details_json,
    );
}

test "read returns a last line without a newline" {
    var dir: tools.TestDir = try .init(testing.io);
    defer dir.deinit();
    const path = try dir.write("f.txt", "hello\nworld");

    const result = dir.call("read", .{ .path = path });
    try testing.expect(!result.is_error);
    try testing.expectEqualStrings("1│ hello\n2│ world\n", result.text);
    try testing.expectEqualStrings(
        try dir.arena().print(
            "{{\"path\":\"{s}\",\"content\":\"hello\\nworld\",\"offset\":1,\"last\":2,\"truncated\":false}}",
            .{path},
        ),
        result.details_json,
    );
}

test "read says when a file is empty" {
    var dir: tools.TestDir = try .init(testing.io);
    defer dir.deinit();
    const path = try dir.write("f.txt", "");

    const result = dir.call("read", .{ .path = path });
    try testing.expect(!result.is_error);
    try testing.expectEqualStrings("[empty file]\n", result.text);
    try testing.expectEqualStrings(
        try dir.arena().print(
            "{{\"path\":\"{s}\",\"content\":\"\",\"offset\":1,\"last\":0,\"truncated\":false}}",
            .{path},
        ),
        result.details_json,
    );
}

test "read returns 2000 lines by default" {
    var dir: tools.TestDir = try .init(testing.io);
    defer dir.deinit();
    var content: std.ArrayList(u8) = .empty;
    for (1..2501) |i| try content.print(dir.arena(), "L{d}\n", .{i});
    const path = try dir.write("big.txt", content.items);

    const first = dir.call("read", .{ .path = path });
    try testing.expectStringStartsWith(first.text, "1│ L1\n");
    try testing.expectStringEndsWith(first.text, "\n2000│ L2000\n[continue with offset=2001; 2500 lines total]\n");

    const rest = dir.call("read", .{ .path = path, .offset = @as(u32, 2001) });
    try testing.expectStringStartsWith(rest.text, "2001│ L2001\n");
    try testing.expectStringEndsWith(rest.text, "\n2500│ L2500\n");
}

test "read output capped in bytes names the line to continue from" {
    var dir: tools.TestDir = try .init(testing.io);
    defer dir.deinit();
    const row: [99]u8 = @splat('y');
    var content: std.ArrayList(u8) = .empty;
    for (0..1000) |_| try content.appendSlice(dir.arena(), &row ++ "\n");
    const path = try dir.write("f.txt", content.items);

    const result = dir.call("read", .{ .path = path });
    try testing.expect(!result.is_error);
    try testing.expect(result.text.len <= tools.max_output_bytes);
    const shown = std.mem.count(u8, result.text, "│ ");
    const note = try dir.arena().print(
        "{d}│ {s}\n[output capped at 50 KB; continue with offset={d}; 1000 lines total]\n",
        .{ shown, &row, shown + 1 },
    );
    try testing.expectStringEndsWith(result.text, note);
}

test "read cuts a line longer than the output cap at a character boundary" {
    var dir: tools.TestDir = try .init(testing.io);
    defer dir.deinit();
    // The cap falls inside a two-byte character.
    const long = try dir.arena().alloc(u8, 2 * tools.max_output_bytes);
    for (0..tools.max_output_bytes) |i| long[2 * i ..][0..2].* = "\u{e9}".*;
    const path = try dir.write("long.txt", try std.mem.concat(dir.arena(), u8, &.{ "a\n", long, "\nshort\n" }));

    const result = dir.call("read", .{ .path = path, .offset = @as(u32, 2) });
    try testing.expect(!result.is_error);
    try testing.expect(result.text.len <= tools.max_output_bytes);
    try testing.expectStringStartsWith(result.text, "2│ \u{e9}");
    const note = "\n[line 2 was cut; continue with offset=3; 3 lines total]\n";
    try testing.expectStringEndsWith(result.text, note);
    try testing.expect(std.unicode.utf8ValidateSlice(result.text[0 .. result.text.len - note.len]));
    // The open view puts the note in a separate muted part after the code part.
    try testing.expectEqual(@as(usize, 2), result.body.len);
    try testing.expectStringEndsWith(std.mem.trimEnd(u8, result.body[0].bundle.plain().?, "\n"), "\u{e9}");
    try testing.expectEqualStrings(std.mem.trim(u8, note, "\n"), result.body[1].bundle.segments().?.text);
}

test "the data of a read file that is not UTF-8 holds its lines as text" {
    var dir: tools.TestDir = try .init(testing.io);
    defer dir.deinit();
    const path = try dir.write("latin1.txt", "caf\xe9\n");
    const result = dir.call("read", .{ .path = path });
    try testing.expect(std.mem.find(u8, result.details_json, "\"content\":\"caf\u{FFFD}\\n\"") != null);
}

test "read cuts a last line without a line to continue from" {
    var dir: tools.TestDir = try .init(testing.io);
    defer dir.deinit();
    const long = try dir.arena().alloc(u8, 2 * tools.max_output_bytes);
    @memset(long, 'x');
    const path = try dir.write("long.txt", long);

    const result = dir.call("read", .{ .path = path });
    try testing.expect(!result.is_error);
    try testing.expectStringEndsWith(result.text, "x\n[line 1 was cut]\n");
    const data = try std.json.parseFromSliceLeaky(
        struct { content: []const u8, truncated: bool },
        dir.arena(),
        result.details_json,
        .{ .ignore_unknown_fields = true },
    );
    try testing.expect(data.truncated);
    try testing.expectEqual(result.text.len - "1│ ".len - "\n[line 1 was cut]\n".len, data.content.len);
    try testing.expectEqual(data.content.len, std.mem.countScalar(u8, data.content, 'x'));
}

test "read output stays within the cap with long line numbers" {
    var dir: tools.TestDir = try .init(testing.io);
    defer dir.deinit();
    const empty: [1_000_000]u8 = @splat('\n');
    const long: [2 * tools.max_output_bytes]u8 = @splat('x');
    const path = try dir.write("f.txt", &empty ++ &long ++ "\nx\n");

    const result = dir.call("read", .{ .path = path, .offset = @as(u32, 1_000_001) });
    try testing.expect(!result.is_error);
    try testing.expectStringEndsWith(
        result.text,
        "x\n[line 1000001 was cut; continue with offset=1000002; 1000002 lines total]\n",
    );
    try testing.expect(result.text.len <= tools.max_output_bytes);
}

test "read returns lines past the end of a file larger than the edit limit and omits its line count" {
    var dir: tools.TestDir = try .init(testing.io);
    defer dir.deinit();
    const row: [1023]u8 = @splat('r');
    const rows = tools.max_file_bytes / 1024 + 2;
    const file = try dir.tmp.dir.createFile(testing.io, "big.txt", .{});
    var buffer: [64 * 1024]u8 = undefined;
    var writer = file.writer(testing.io, &buffer);
    for (0..rows) |_| try writer.interface.writeAll(&row ++ "\n");
    try writer.interface.flush();
    file.close(testing.io);
    const path = try dir.path("big.txt");

    const result = dir.call("read", .{ .path = path, .offset = @as(u32, rows) });
    try testing.expectEqualStrings(try dir.arena().print("{d}│ {s}\n", .{ rows, &row }), result.text);

    const first = dir.call("read", .{ .path = path, .limit = @as(u32, 1) });
    try testing.expectEqualStrings(try dir.arena().print("1│ {s}\n[continue with offset=2]\n", .{&row}), first.text);
}

test "read fails for an offset past the end of the file" {
    var dir: tools.TestDir = try .init(testing.io);
    defer dir.deinit();
    const path = try dir.write("f.txt", "a\nb\nc\n");

    const result = dir.call("read", .{ .path = path, .offset = @as(u32, 4) });
    try testing.expect(result.is_error);
    try testing.expectEqualStrings(
        try dir.arena().print("{s}: offset 4 is past the last line 3", .{path}),
        result.text,
    );
}

test "read fails for a missing file" {
    var dir: tools.TestDir = try .init(testing.io);
    defer dir.deinit();
    const path = try dir.path("missing.txt");

    const result = dir.call("read", .{ .path = path });
    try testing.expect(result.is_error);
    try testing.expectEqualStrings(try dir.arena().print("{s}: FileNotFound", .{path}), result.text);
    try testing.expectEqualStrings("", result.details_json);
}

test "read fails for a binary file" {
    var dir: tools.TestDir = try .init(testing.io);
    defer dir.deinit();
    const path = try dir.write("bin.dat", "abc\x00def\n");

    const result = dir.call("read", .{ .path = path });
    try testing.expect(result.is_error);
    try testing.expectEqualStrings(try dir.arena().print("{s}: binary file", .{path}), result.text);
}

test "a journal stores the lines, notes and images of a read result once" {
    var dir: tools.TestDir = try .init(testing.io);
    defer dir.deinit();
    const text_path = try dir.write("f.txt", "a\nbb\nccc\n");
    const empty_path = try dir.write("empty.txt", "");
    const image_path = try dir.write("shot.png", "\x89PNG\r\n\x1a\n\x00\x00\x00\x0dIHDR");

    try tools.expectStoredOnce(dir.arena(), dir.call("read", .{ .path = text_path, .limit = @as(u32, 2) }));
    try tools.expectStoredOnce(dir.arena(), dir.call("read", .{ .path = text_path }));
    try tools.expectStoredOnce(dir.arena(), dir.call("read", .{ .path = empty_path }));
    try tools.expectStoredOnce(dir.arena(), dir.call("read", .{ .path = image_path }));
}

test "read detects images by content and returns type and size text" {
    var dir: tools.TestDir = try .init(testing.io);
    defer dir.deinit();
    const cases = [_]struct { []const u8, []const u8 }{
        .{ "\x89PNG\r\n\x1a\n\x00\x00\x00\x0dIHDR", "image/png" },
        .{ "\xff\xd8\xff\xe0\x00\x10JFIF", "image/jpeg" },
        .{ "GIF89a\x01\x00\x01\x00", "image/gif" },
        .{ "RIFF\x10\x00\x00\x00WEBPVP8 ", "image/webp" },
    };
    for (cases) |case| {
        const bytes, const media_type = case;
        const path = try dir.write("shot.dat", bytes);
        const result = dir.call("read", .{ .path = path });
        try testing.expect(!result.is_error);
        try testing.expectEqual(@as(usize, 1), result.images.len);
        try testing.expectEqualStrings(media_type, result.images[0].media_type);
        const decoded = try dir.arena().alloc(
            u8,
            try std.base64.standard.Decoder.calcSizeForSlice(result.images[0].data),
        );
        try std.base64.standard.Decoder.decode(decoded, result.images[0].data);
        try testing.expectEqualStrings(bytes, decoded);
        try testing.expect(std.mem.find(u8, result.text, media_type) != null);
        try testing.expectEqualStrings(
            try dir.arena().print("{{\"media_type\":\"{s}\",\"bytes\":{d}}}", .{ media_type, bytes.len }),
            result.details_json,
        );
        try testing.expectEqualStrings(
            try dir.arena().print("{s}, {d} bytes", .{ media_type, bytes.len }),
            try tools.content.plain(dir.arena(), result.summary),
        );
    }
}

test "read fails for an image larger than a model takes" {
    var dir: tools.TestDir = try .init(testing.io);
    defer dir.deinit();
    const big = try dir.arena().alloc(u8, max_image_bytes + 1);
    @memset(big, 0);
    @memcpy(big[0..8], "\x89PNG\r\n\x1a\n");
    const path = try dir.write("big.png", big);

    const result = dir.call("read", .{ .path = path });
    try testing.expect(result.is_error);
    try testing.expect(std.mem.find(u8, result.text, "MB") != null);
    try testing.expectEqual(@as(usize, 0), result.images.len);
}

test "read fails for a file that is not a regular file" {
    var dir: tools.TestDir = try .init(testing.io);
    defer dir.deinit();
    try testing.expect(
        !dir.call("bash", .{ .command = "mkfifo pipe", .timeout = @as(u32, 10), .cwd = dir.root }).is_error,
    );

    for ([_][]const u8{ try dir.path("pipe"), dir.root }) |path| {
        const result = dir.call("read", .{ .path = path });
        try testing.expect(result.is_error);
        try testing.expectEqualStrings(try dir.arena().print("{s}: not a regular file", .{path}), result.text);
    }
}

test "read shows line numbers aligned and muted once expanded" {
    var dir: tools.TestDir = try .init(testing.io);
    defer dir.deinit();
    const path = try dir.write("f.txt", "a\nb\nc\nd\ne\nf\ng\nh\ni\nj\nk\nl\n");

    const result = dir.call("read", .{ .path = path, .offset = @as(u32, 9), .limit = @as(u32, 2) });
    try testing.expectEqualStrings("9│ i\n10│ j\n[continue with offset=11; 12 lines total]\n", result.text);
    try testing.expectEqual(@as(usize, 2), result.body.len);
    try testing.expectEqualDeep(tools.content.File{ .path = path, .start = 9 }, result.body[0].file.?);
    try testing.expectEqualStrings("i\nj\n", result.body[0].bundle.plain().?);
    const note_seg = result.body[1].bundle.segments().?;
    try testing.expectEqualStrings("[continue with offset=11; 12 lines total]", note_seg.text);
    try testing.expectEqual(tools.content.Role.muted, note_seg.runs[0].style.role);
}

/// The path and the lines asked for.
pub fn renderCall(
    arena: std.mem.Allocator,
    ctx: tools.RenderContext,
    args: Args,
) std.mem.Allocator.Error!tools.RenderedCall {
    const path = ctx.path(args.path.value);
    const first = if (args.offset) |offset| offset.value else 1;
    const range = if (args.limit) |limit|
        try arena.print("  lines {d}-{d}", .{ first, first +| (limit.value - 1) })
    else if (args.offset != null)
        try arena.print("  from line {d}", .{first})
    else
        return .{ .summary = try tools.content.text(arena, path) };
    return .{ .summary = try tools.content.spans(arena, &.{
        .{ .text = path },
        .{ .text = range, .style = .{ .role = .muted } },
    }) };
}

/// Renders the line count summary and aligned line-numbered content (or image
/// type and size for images).
pub fn renderResult(
    arena: std.mem.Allocator,
    text: []const u8,
    data: Data,
) std.mem.Allocator.Error!tools.RenderedResult {
    if (data.media_type) |media_type| {
        const about = try arena.print("{s}, {s}", .{ media_type, try tools.sizeText(arena, data.bytes orelse 0) });
        return .{ .summary = try tools.content.role(arena, about, .muted) };
    }
    const lines_read = data.content orelse return .{ .body = try tools.content.plainBody(arena, text) };
    const first = data.offset orelse 1;
    const last = data.last orelse 0;
    if (last < first -| 1) return .{ .body = try tools.content.plainBody(arena, text) };
    const lines = if (last < first) 0 else (last - first) +| 1;
    var parts: std.ArrayList(tools.content.Part) = .empty;
    if (lines_read.len > 0) {
        var part = try tools.content.plainPart(arena, lines_read);
        if (data.path) |path| part.file = .{ .path = path, .start = @intCast(first) };
        try parts.append(arena, part);
    }
    // Every line of the file starts with its number, so a line that starts with `[` is the note.
    const tail = std.mem.trimEnd(u8, text, "\n");
    const note_start = if (std.mem.findScalarLast(u8, tail, '\n')) |newline| newline + 1 else 0;
    if (std.mem.startsWith(u8, text[note_start..], "[")) {
        const note = std.mem.trimEnd(u8, text[note_start..], "\n");
        const muted = try tools.content.role(arena, note, .muted);
        if (try tools.content.segmentsPart(arena, muted)) |part| try parts.append(arena, part);
    }
    return .{
        .summary = try tools.content.role(
            arena,
            try arena.print("{d} line{s}", .{ lines, if (lines == 1) "" else "s" }),
            .muted,
        ),
        .body = parts.items,
    };
}

test "read shows the lines it read as plain text of the file at its absolute path" {
    var dir: tools.TestDir = try .init(testing.io);
    defer dir.deinit();

    const lua_path = try dir.write("init.lua", "local x = 1\nreturn x\n");
    const lua_res = dir.call("read", .{ .path = lua_path });
    try testing.expectEqual(1, lua_res.body[0].bundle.entries.len);
    try testing.expectEqualStrings("local x = 1\nreturn x\n", lua_res.body[0].bundle.plain().?);
    try testing.expectEqualDeep(tools.content.File{ .path = lua_path, .start = 1 }, lua_res.body[0].file.?);
}
