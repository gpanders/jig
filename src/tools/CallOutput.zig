//! Output written by a running tool call. Keeps the tail of long output in
//! memory, streams complete lines live, and spills full output to a file.

const std = @import("std");
const Allocator = std.mem.Allocator;

const Latch = @import("../base/Latch.zig");
const OutputFile = @import("OutputFile.zig");
const tools = @import("tools.zig");

const CallOutput = @This();

const max_kept = 2 * tools.max_output_bytes;
const saved_prefix = "{\"jig:output\":";

pub const Spilled = OutputFile.Spilled;

gpa: Allocator,
call: tools.Call,
io: std.Io,
kept: std.ArrayList(u8) = .empty,
/// Every byte written, including bytes no longer kept in memory.
total: u64 = 0,
/// Start offset in `kept` of bytes not yet sent to `call.output`.
pending: usize = 0,
file: ?OutputFile = null,
/// Trailing status or summary note appended after output in `finish` when no
/// override message is supplied. Not written to the spill file.
note: std.ArrayList(u8) = .empty,

/// Serialized output state attached to a continue step's state JSON.
const Saved = struct {
    text: []const u8,
    total: u64,
    file_suffix: u16 = 0,
    file_bytes: u64 = 0,
};

const SavedState = struct {
    @"jig:output": Saved,
    state: std.json.Value,
};

/// Initializes empty output for `ctx`'s call, allocating any spill file path in `arena`.
pub fn init(gpa: Allocator, arena: Allocator, ctx: tools.Context) Allocator.Error!CallOutput {
    return .{
        .gpa = gpa,
        .call = ctx.call,
        .io = ctx.env.io,
        .file = if (ctx.env.spill) |spill| try .init(arena, spill, ctx.call.call_id) else null,
    };
}

pub fn deinit(self: *CallOutput) void {
    if (self.file) |*file| file.close(self.io);
    self.kept.deinit(self.gpa);
    self.note.deinit(self.gpa);
    self.* = undefined;
}

pub fn isEmpty(self: *const CallOutput) bool {
    return self.total == 0 and self.note.items.len == 0;
}

/// Returns up to the last `tools.max_output_bytes` kept in memory.
pub fn tail(self: *const CallOutput) []const u8 {
    const items = self.kept.items;
    return items[items.len -| tools.max_output_bytes..];
}

/// Forces spilling of buffered bytes when `self.file` has not been created yet.
pub fn spillNow(self: *CallOutput) void {
    if (self.file) |*file| {
        if (self.total == self.kept.items.len) {
            file.save(self.io, self.kept.items, "", self.total, true);
        }
    }
}

/// Transfers ownership of `self.file` to the caller (for example when detaching
/// a running process to a background job).
pub fn takeFile(self: *CallOutput) ?OutputFile {
    const taken = self.file;
    self.file = null;
    return taken;
}

/// Sets a trailing note appended after output by `finish` when no explicit
/// message is provided.
pub fn setNote(self: *CallOutput, text: []const u8) Allocator.Error!void {
    self.note.clearRetainingCapacity();
    try self.note.appendSlice(self.gpa, text);
}

/// Streams all bytes from `pipe` into `self` until EOF.
pub fn readPipe(self: *CallOutput, io: std.Io, pipe: std.Io.File) (std.Io.File.Reader.Error || Allocator.Error)!void {
    var buf: [16 * 1024]u8 = undefined;
    while (true) {
        const size = pipe.readStreaming(io, &.{&buf}) catch |err| switch (err) {
            error.EndOfStream => return,
            else => |e| return e,
        };
        if (size == 0) continue;
        try self.write(buf[0..size]);
    }
}

/// Appends `text` and emits each completed line to `call.output`.
pub fn write(self: *CallOutput, text: []const u8) Allocator.Error!void {
    if (text.len == 0) return;
    self.note.clearRetainingCapacity();
    if (self.kept.items.len + text.len <= max_kept) {
        try self.appendSmall(text);
        const unshown = self.kept.items[self.pending..];
        const end = (std.mem.findScalarLast(u8, unshown, '\n') orelse return) + 1;
        try self.showSlice(unshown[0..end]);
        self.pending += end;
        return;
    }

    if (self.call.output != null) {
        if (std.mem.findScalarLast(u8, text, '\n')) |nl| {
            const unshown_old = self.kept.items[self.pending..];
            if (unshown_old.len > 0) try self.showSlice(unshown_old);
            try self.showSlice(text[0 .. nl + 1]);
            const tail_unshown = text.len - (nl + 1);
            try self.appendLarge(text);
            self.pending = self.kept.items.len -| tail_unshown;
            return;
        }
    }
    try self.appendLarge(text);
}

/// Appends `text`, emitting only `rest` to `call.output` because earlier bytes
/// were already delivered.
pub fn add(self: *CallOutput, text: []const u8, rest: []const u8) Allocator.Error!void {
    try self.flush();
    self.note.clearRetainingCapacity();
    if (text.len > 0) {
        if (self.kept.items.len + text.len <= max_kept) {
            try self.appendSmall(text);
        } else {
            try self.appendLarge(text);
        }
    }
    self.pending = self.kept.items.len;
    if (rest.len > 0) self.call.show(rest);
}

/// Emits any trailing partial line not yet sent to `call.output`.
pub fn flush(self: *CallOutput) Allocator.Error!void {
    if (self.pending >= self.kept.items.len) return;
    try self.showSlice(self.kept.items[self.pending..]);
    self.pending = self.kept.items.len;
}

fn showSlice(self: *CallOutput, slice: []const u8) Allocator.Error!void {
    if (slice.len == 0 or self.call.output == null) return;
    var scratch: std.heap.ArenaAllocator = .init(self.gpa);
    defer scratch.deinit();
    const cleaned = try clean(scratch.allocator(), slice);
    if (cleaned.len > 0) self.call.show(cleaned);
}

fn appendSmall(self: *CallOutput, text: []const u8) Allocator.Error!void {
    try self.kept.appendSlice(self.gpa, text);
    self.total += text.len;
    if (self.file) |*file| {
        const items = self.kept.items;
        file.save(self.io, items, items[items.len - text.len ..], self.total, false);
    }
}

fn appendLarge(self: *CallOutput, text: []const u8) Allocator.Error!void {
    self.total += text.len;
    if (self.file) |*file| {
        if (file.file == null and file.bytes == 0) {
            if (self.kept.items.len > 0) {
                file.save(self.io, self.kept.items, self.kept.items, self.total, true);
                file.save(self.io, "", text, self.total, false);
            } else {
                file.save(self.io, text, text, self.total, true);
            }
        } else {
            file.save(self.io, "", text, self.total, false);
        }
    }
    const max_bytes = tools.max_output_bytes;
    if (text.len >= max_bytes) {
        self.kept.clearRetainingCapacity();
        if (self.kept.capacity > max_kept) {
            self.kept.shrinkAndFree(self.gpa, max_bytes);
        }
        try self.kept.appendSlice(self.gpa, text[text.len - max_bytes ..]);
        self.pending = 0;
        return;
    }
    const keep_old = max_bytes - text.len;
    const drop = self.kept.items.len -| keep_old;
    if (drop > 0) {
        self.kept.replaceRangeAssumeCapacity(0, drop, "");
        self.pending -|= drop;
    }
    try self.kept.appendSlice(self.gpa, text);
}

/// Output formatted for the model together with the unshown tail for live UIs.
pub const Text = struct {
    all: []const u8,
    rest: []const u8,
    /// Spill file created when output exceeded inline limits.
    spilled: ?Spilled = null,
};

/// Formats the output for the model, appending `message` (or the recorded note
/// when `message` is empty) on a new line. Prepends an omission note when
/// earlier bytes or lines were cut.
pub fn finish(self: *CallOutput, arena: Allocator, message: []const u8) Allocator.Error!Text {
    const items = self.kept.items;
    const window = self.tail();
    var data = window;
    const newline = data.len > 0 and data[data.len - 1] == '\n';
    if (newline) data = data[0 .. data.len - 1];
    const kept = lastLines(data, tools.max_output_lines);
    const kept_with_nl = if (newline) window[window.len - kept.len - 1 ..] else kept;
    const omitted = self.total - kept_with_nl.len;
    var all: std.ArrayList(u8) = .empty;
    var spilled: ?Spilled = null;
    if (omitted > 0) {
        if (self.file) |*file| {
            if (self.total == items.len) file.save(self.io, items, "", self.total, true);
            spilled = try file.spilled(arena, self.total);
        }
        try writeOmitted(arena, &all, omitted, kept.len < data.len, spilled);
    }
    try all.appendSlice(arena, try clean(arena, kept_with_nl));
    var rest: std.ArrayList(u8) = .empty;
    try rest.appendSlice(arena, try clean(arena, items[self.pending..]));
    const suffix = if (message.len > 0) message else self.note.items;
    if (suffix.len > 0) {
        const joined = items.len > 0 and items[items.len - 1] != '\n';
        for ([_]*std.ArrayList(u8){ &all, &rest }) |out_text| {
            if (joined) try out_text.append(arena, '\n');
            try out_text.appendSlice(arena, suffix);
        }
    }
    return .{ .all = all.items, .rest = rest.items, .spilled = spilled };
}

/// Returns the cleaned partial line not yet emitted to `call.output`, followed
/// by `notes`.
pub fn unshownWithNotes(self: *const CallOutput, arena: Allocator, notes: []const u8) Allocator.Error![]const u8 {
    const partial = try clean(arena, self.kept.items[self.pending..]);
    const gap = if (partial.len > 0 and notes.len > 0) "\n" else "";
    return std.mem.concat(arena, u8, &.{ partial, gap, notes });
}

/// Wraps `state_json` with output accumulated so far for the next continue step.
pub fn save(self: *CallOutput, arena: Allocator, state_json: []const u8) Allocator.Error![]const u8 {
    if (self.isEmpty()) return state_json;
    try self.flush();
    const raw_tail = self.tail();
    const aligned = utf8AlignedTail(raw_tail);
    const valid_text = try sanitizeUtf8(arena, aligned);
    const saved: Saved = .{
        .text = valid_text,
        .total = self.total,
        .file_suffix = if (self.file) |file| file.suffix else 0,
        .file_bytes = if (self.file) |file| file.bytes else 0,
    };
    const json = try std.json.Stringify.valueAlloc(arena, saved, .{});
    return std.mem.concat(arena, u8, &.{ saved_prefix, json, ",\"state\":", state_json, "}" });
}

/// Maximum byte length allowed for `state_json`. Output embedded by `save` does
/// not count toward the tool's own continue-state budget.
pub fn maxStateBytes(state_json: []const u8) usize {
    if (!std.mem.startsWith(u8, state_json, saved_prefix)) return tools.max_continue_state_bytes;
    return tools.max_continue_state_bytes + 6 * tools.max_output_bytes + 1024;
}

/// Restores output embedded in `state_json` by `save` and returns the unwrapped
/// tool state JSON.
pub fn restore(self: *CallOutput, arena: Allocator, state_json: []const u8) Allocator.Error![]const u8 {
    const saved = try parse(arena, state_json) orelse return state_json;
    const output = saved.@"jig:output";
    try self.kept.appendSlice(self.gpa, output.text);
    self.total = output.total;
    self.pending = self.kept.items.len;
    if (self.file) |*file| {
        file.suffix = output.file_suffix;
        file.bytes = output.file_bytes;
    }
    return std.json.Stringify.valueAlloc(arena, saved.state, .{});
}

/// Returns the unwrapped tool state JSON when `state_json` carries embedded
/// output from `save`, or `state_json` unchanged otherwise.
pub fn unwrapState(arena: Allocator, state_json: []const u8) Allocator.Error![]const u8 {
    const saved = try parse(arena, state_json) orelse return state_json;
    return std.json.Stringify.valueAlloc(arena, saved.state, .{});
}

/// Returns cleaned output embedded in `state_json` by `save`, or null if none.
pub fn savedText(arena: Allocator, state_json: []const u8) Allocator.Error!?[]const u8 {
    const saved = try parse(arena, state_json) orelse return null;
    return try clean(arena, saved.@"jig:output".text);
}

fn parse(arena: Allocator, state_json: []const u8) Allocator.Error!?SavedState {
    if (!std.mem.startsWith(u8, state_json, saved_prefix)) return null;
    return std.json.parseFromSliceLeaky(SavedState, arena, state_json, .{}) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => null,
    };
}

fn utf8AlignedTail(slice: []const u8) []const u8 {
    var start: usize = 0;
    while (start < slice.len and start < 3 and (slice[start] & 0xc0) == 0x80) : (start += 1) {}
    return slice[start..];
}

fn sanitizeUtf8(arena: Allocator, text: []const u8) Allocator.Error![]const u8 {
    if (std.unicode.utf8ValidateSlice(text)) return text;
    var out: std.ArrayList(u8) = try .initCapacity(arena, text.len);
    var i: usize = 0;
    while (i < text.len) {
        const seq_len = std.unicode.utf8ByteSequenceLength(text[i]) catch {
            try out.appendSlice(arena, "\u{FFFD}");
            i += 1;
            continue;
        };
        if (i + seq_len <= text.len and std.unicode.utf8ValidateSlice(text[i .. i + seq_len])) {
            try out.appendSlice(arena, text[i .. i + seq_len]);
            i += seq_len;
        } else {
            try out.appendSlice(arena, "\u{FFFD}");
            i += 1;
        }
    }
    return out.items;
}

/// Returns `text` as a terminal renders it, without escape sequences or
/// carriage-return overwrites.
pub fn clean(arena: Allocator, text: []const u8) Allocator.Error![]const u8 {
    return dropOverwritten(arena, try stripEscapes(arena, text));
}

fn stripEscapes(arena: Allocator, text: []const u8) Allocator.Error![]const u8 {
    if (std.mem.findScalar(u8, text, 0x1b) == null) return text;
    var out: std.ArrayList(u8) = try .initCapacity(arena, text.len);
    var i: usize = 0;
    while (i < text.len) {
        if (text[i] != 0x1b) {
            out.appendAssumeCapacity(text[i]);
            i += 1;
            continue;
        }
        i += 1;
        if (i == text.len) break;
        switch (text[i]) {
            '[' => {
                i += 1;
                while (i < text.len and (text[i] < 0x40 or text[i] > 0x7e)) i += 1;
                i += 1;
            },
            ']' => {
                i += 1;
                while (i < text.len and
                    text[i] != 0x07 and
                    !std.mem.startsWith(u8, text[i..], "\x1b\\"))
                {
                    i += 1;
                }
                i += if (i < text.len and text[i] == 0x1b) 2 else 1;
            },
            else => {
                while (i < text.len and text[i] >= 0x20 and text[i] <= 0x2f) i += 1;
                i += 1;
            },
        }
    }
    return out.items;
}

fn dropOverwritten(arena: Allocator, text: []const u8) Allocator.Error![]const u8 {
    if (std.mem.findScalar(u8, text, '\r') == null) return text;
    var out: std.ArrayList(u8) = try .initCapacity(arena, text.len);
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        const shown = std.mem.trimEnd(u8, line, "\r");
        out.appendSliceAssumeCapacity(
            shown[if (std.mem.findScalarLast(u8, shown, '\r')) |i| i + 1 else 0..],
        );
        if (lines.index != null) out.appendAssumeCapacity('\n');
    }
    return out.items;
}

/// Returns the last `max` lines of `text`.
pub fn lastLines(text: []const u8, max: usize) []const u8 {
    var end = text.len;
    for (0..max) |_| end = std.mem.findScalarLast(u8, text[0..end], '\n') orelse return text;
    return text[end + 1 ..];
}

/// Formatted model text, cleaned output slice, trailing notes, and omitted byte count.
pub const Shaped = struct {
    text: []const u8,
    /// Slice of `text` holding command output without headers or notes.
    output: []const u8,
    /// Slice of `text` after output holding denial and status lines.
    notes: []const u8,
    /// Bytes omitted before `output`.
    omitted: u64,
};

pub fn render(arena: Allocator, data: anytype) Allocator.Error!tools.content.Body {
    var spans: std.ArrayList(tools.content.Span) = .empty;
    if (data.omitted) |bytes| {
        const text = try arena.print("{d} earlier bytes omitted\n", .{bytes});
        try spans.append(arena, .{ .text = text, .style = .{ .role = .muted } });
    }
    if (data.file) |path| {
        const text = if (data.file_total != null)
            try arena.print("first {s}: {s}\n", .{
                try tools.sizeText(arena, data.file_bytes orelse 0),
                path,
            })
        else
            try arena.print("all output: {s}\n", .{path});
        try spans.append(arena, .{ .text = text, .style = .{ .role = .muted } });
    }
    const output = data.output orelse "";
    if (output.len > 0) try spans.append(arena, .{ .text = output });
    for (data.denied orelse &.{}, 0..) |line, index| {
        const gap = index == 0 and output.len > 0 and output[output.len - 1] != '\n';
        const text = try std.mem.concat(arena, u8, &.{ if (gap) "\n" else "", line, "\n" });
        try spans.append(arena, .{ .text = text, .style = .{ .role = .warning } });
    }
    return tools.content.segmentsBody(arena, spans.items);
}

/// Formats `available` (the tail of `total` bytes) with terminal cleaning, an
/// omission header referencing `spilled` when cut, `denied` lines, and `status`.
pub fn shape(
    arena: Allocator,
    available: []const u8,
    total: u64,
    denied: []const []const u8,
    status: []const u8,
    spilled: ?Spilled,
) Allocator.Error!Shaped {
    var data = available;
    const newline = data.len > 0 and data[data.len - 1] == '\n';
    if (newline) data = data[0 .. data.len - 1];
    const kept = lastLines(data, tools.max_output_lines);
    const omitted = total - kept.len - @intFromBool(newline);
    const output = try clean(arena, kept);
    var text: std.ArrayList(u8) = .empty;
    if (omitted > 0) try writeOmitted(arena, &text, omitted, kept.len < data.len, spilled);
    const start = text.items.len;
    if (output.len > 0) {
        try text.print(arena, "{s}\n", .{output});
    }
    const end = if (output.len > 0) start + output.len + @intFromBool(newline) else start;
    const notes = text.items.len;
    for (denied) |line| try text.print(arena, "[{s}]\n", .{line});
    try text.appendSlice(arena, status);
    return .{
        .text = text.items,
        .output = text.items[start..end],
        .notes = text.items[notes..],
        .omitted = omitted,
    };
}

/// Appends the omission header for truncated output to `text`, referencing
/// `spilled` when a spill file exists.
pub fn writeOmitted(
    arena: Allocator,
    text: *std.ArrayList(u8),
    omitted: u64,
    lines_cut: bool,
    spilled: ?Spilled,
) Allocator.Error!void {
    try text.print(arena, "[{d} earlier bytes omitted", .{omitted});
    if (lines_cut) try text.print(arena, ", last {d} lines kept", .{tools.max_output_lines});
    if (spilled) |file| {
        if (file.failure) |failure| {
            try text.print(arena, "; the output file failed: {s}", .{failure});
        } else if (file.bytes < file.total) {
            try text.print(arena, "; the first {s} of {s} is in {s}", .{
                try tools.sizeText(arena, file.bytes),
                try tools.sizeText(arena, file.total),
                file.path,
            });
        } else {
            try text.print(arena, "; all output is in {s}", .{file.path});
        }
    }
    try text.appendSlice(arena, "]\n");
}

const testing = std.testing;

test "output saved with a continue state is restored in the next step" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var abort: Latch = .{};
    const ctx: tools.Context = .{
        .env = .{
            .io = testing.io,
            .environ = .empty,
            .spill = .{ .dir = tmp.dir, .sub_path = "out", .path = "/abs/out" },
        },
        .call = .{ .abort = &abort, .call_id = "c1" },
    };

    const line: [99]u8 = @splat('x');
    const long = line ++ "\n";
    var state: []const u8 = "{\"n\":1}";
    {
        var first: CallOutput = try .init(testing.allocator, arena, ctx);
        defer first.deinit();
        try testing.expectEqualStrings(state, try first.save(arena, state));
        for (0..tools.max_output_bytes / long.len + 1) |_| try first.write(long);
        state = try first.save(arena, state);
    }
    try testing.expectStringEndsWith((try savedText(arena, state)).?, long);

    var second: CallOutput = try .init(testing.allocator, arena, ctx);
    defer second.deinit();
    try testing.expectEqualStrings("{\"n\":1}", try second.restore(arena, state));
    try second.write("last\n");
    const text = try second.finish(arena, "failed");
    try testing.expectStringEndsWith(text.all, long ++ "last\nfailed");
    try testing.expectEqualStrings("failed", text.rest);
    try testing.expect(std.mem.find(u8, text.all, "/abs/out/c1.txt") != null);
    const file = try tmp.dir.readFileAlloc(testing.io, "out/c1.txt", arena, .limited(1 << 20));
    try testing.expectEqual(second.total, file.len);
    try testing.expectStringEndsWith(file, long ++ "last\n");
}

test "CallOutput save aligns multibyte UTF-8 and sanitizes invalid bytes across continue steps" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var abort: Latch = .{};
    const ctx: tools.Context = .{
        .env = .{ .io = testing.io, .environ = .empty },
        .call = .{ .abort = &abort, .call_id = "u1" },
    };

    var first: CallOutput = try .init(testing.allocator, arena, ctx);
    defer first.deinit();
    const prefix = try arena.alloc(u8, tools.max_output_bytes + 2);
    @memset(prefix, 'a');
    const euro = "€";
    @memcpy(prefix[1..4], euro);
    try first.write(prefix);
    try first.write("\xffok\n");
    const saved = try first.save(arena, "{\"step\":2}");

    var second: CallOutput = try .init(testing.allocator, arena, ctx);
    defer second.deinit();
    const restored_state = try second.restore(arena, saved);
    try testing.expectEqualStrings("{\"step\":2}", restored_state);
    try testing.expectEqual(first.total, second.total);
    try testing.expectStringEndsWith(second.kept.items, "\u{FFFD}ok\n");
}

test "CallOutput finish keeps exact max_output_lines newline-terminated lines without spilling" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var abort: Latch = .{};
    const ctx: tools.Context = .{
        .env = .{
            .io = testing.io,
            .environ = .empty,
            .spill = .{ .dir = tmp.dir, .sub_path = "out", .path = "/abs/out" },
        },
        .call = .{ .abort = &abort, .call_id = "lines" },
    };

    var out: CallOutput = try .init(testing.allocator, arena, ctx);
    defer out.deinit();
    for (0..tools.max_output_lines) |_| try out.write("a\n");
    const text = try out.finish(arena, "");
    try testing.expectEqual(@as(?Spilled, null), text.spilled);
    try testing.expectEqual(tools.max_output_lines * 2, text.all.len);
}

test "CallOutput streams a single write larger than max_kept before trimming capacity" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var abort: Latch = .{};
    const Streamed = struct {
        const Self = @This();
        bytes: usize = 0,
        fn send(raw: *anyopaque, _: []const u8, chunk: []const u8) void {
            const self: *Self = @ptrCast(@alignCast(raw));
            self.bytes += chunk.len;
        }
    };
    var streamed: Streamed = .{};
    const ctx: tools.Context = .{
        .env = .{
            .io = testing.io,
            .environ = .empty,
            .spill = .{ .dir = tmp.dir, .sub_path = "out", .path = "/abs/out" },
        },
        .call = .{
            .abort = &abort,
            .call_id = "big",
            .output = .{ .ctx = &streamed, .send = Streamed.send },
        },
    };

    const size = 3 * tools.max_output_bytes;
    const big = try arena.alloc(u8, size);
    for (big, 0..) |*b, idx| b.* = if (idx % 64 == 63) '\n' else 'x';

    var out: CallOutput = try .init(testing.allocator, arena, ctx);
    defer out.deinit();
    try out.write(big);
    try testing.expectEqual(size, streamed.bytes);
    try testing.expect(out.kept.capacity <= max_kept);
    const text = try out.finish(arena, "");
    try testing.expect(text.spilled != null);
    try testing.expectEqual(@as(u64, size), text.spilled.?.total);
}
