//! Reads the events of a server-sent event stream, as the HTML standard
//! frames them. Only the data of an event matters to jig.

const std = @import("std");
const Allocator = std.mem.Allocator;

const helpers = @import("../testing.zig");

/// The most bytes one event may hold.
pub const max_event_bytes = 16 * 1024 * 1024;

pub const Error = error{ ReadFailed, OutOfMemory, EventTooLong };

pub const Events = struct {
    line: std.ArrayList(u8) = .empty,
    data: std.ArrayList(u8) = .empty,
    /// Whether a data field came since the last event.
    has_data: bool = false,
    /// The last line ended in CR, so a LF that follows belongs to it.
    after_cr: bool = false,
    /// A line has ended, so a byte order mark can no longer come.
    started: bool = false,

    pub fn deinit(self: *Events, gpa: Allocator) void {
        self.line.deinit(gpa);
        self.data.deinit(gpa);
        self.* = undefined;
    }

    /// The next line, without its end. Null at the end of the stream; a line
    /// that the end cuts off is dropped. Valid until the next call.
    pub fn readLine(self: *Events, gpa: Allocator, reader: *std.Io.Reader) Error!?[]const u8 {
        self.line.clearRetainingCapacity();
        if (!self.has_data) self.data.clearRetainingCapacity();
        while (true) {
            const buffered = reader.peekGreedy(1) catch |err| switch (err) {
                error.EndOfStream => return null,
                error.ReadFailed => return error.ReadFailed,
            };
            if (self.after_cr) {
                self.after_cr = false;
                if (buffered[0] == '\n') {
                    reader.toss(1);
                    continue;
                }
            }
            const end = std.mem.findAny(u8, buffered, "\r\n");
            const part = buffered[0 .. end orelse buffered.len];
            if (self.line.items.len + self.data.items.len + part.len > max_event_bytes) return error.EventTooLong;
            try self.line.appendSlice(gpa, part);
            if (end) |at| {
                self.after_cr = buffered[at] == '\r';
                reader.toss(at + 1);
                const bom = !self.started and std.mem.startsWith(u8, self.line.items, "\xEF\xBB\xBF");
                self.started = true;
                return self.line.items[if (bom) 3 else 0..];
            }
            reader.toss(buffered.len);
        }
    }

    /// Applies one line. Returns the data of the event that a blank line
    /// ends, its data lines joined by LF, which may be empty. An event
    /// without a data field is skipped. The data is valid until the next call.
    pub fn apply(self: *Events, gpa: Allocator, line: []const u8) Error!?[]const u8 {
        if (line.len == 0) {
            const had = self.has_data;
            self.has_data = false;
            return if (had) self.data.items else null;
        }
        if (!self.has_data) self.data.clearRetainingCapacity();
        if (line[0] == ':') return null;
        const colon = std.mem.findScalar(u8, line, ':') orelse line.len;
        if (!std.mem.eql(u8, line[0..colon], "data")) return null;
        var value = line[@min(colon + 1, line.len)..];
        if (value.len > 0 and value[0] == ' ') value = value[1..];
        if (self.data.items.len + value.len + @intFromBool(self.has_data) > max_event_bytes) {
            return error.EventTooLong;
        }
        if (self.has_data) try self.data.append(gpa, '\n');
        try self.data.appendSlice(gpa, value);
        self.has_data = true;
        return null;
    }

    /// The data of the next event. Null at the end of the stream; an event
    /// that the end cuts off is dropped.
    pub fn next(self: *Events, gpa: Allocator, reader: *std.Io.Reader) Error!?[]const u8 {
        while (try self.readLine(gpa, reader)) |line| {
            if (try self.apply(gpa, line)) |data| return data;
        }
        return null;
    }
};

const testing = std.testing;

/// The data of each event in `calls`, read with a buffer of `size` bytes, joined by "|".
fn collect(calls: []const testing.Reader.Call, size: usize) ![]u8 {
    var buffer: [64]u8 = undefined;
    var reader: testing.Reader = .init(buffer[0..size], calls);
    var events: Events = .{};
    defer events.deinit(testing.allocator);
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(testing.allocator);
    while (try events.next(testing.allocator, &reader.interface)) |data| {
        if (out.items.len > 0) try out.append(testing.allocator, '|');
        try out.appendSlice(testing.allocator, data);
    }
    return out.toOwnedSlice(testing.allocator);
}

fn expectEvents(expected: []const u8, text: []const u8) !void {
    const got = try collect(&.{.{ .buffer = text }}, 64);
    defer testing.allocator.free(got);
    try testing.expectEqualStrings(expected, got);
}

test "an event is the data of its lines up to a blank line, joined by LF, with one leading space dropped" {
    try expectEvents("a|b\nc|  d|e:f", "data: a\n\ndata:b\ndata: c\n\ndata:   d\n\ndata:e:f\n\n");
    try expectEvents("\nx", "data\ndata: x\n\n");
}

test "SSE skips comments and data-less events while empty data yields an event" {
    try expectEvents(
        "a||b",
        ": ping\n\nevent: message\nid: 7\nretry: 10\nfield: z\ndata: a\n\n\n\nevent: only\n\ndata:\n\ndata: b\n\n",
    );
}

test "lines end in LF, CRLF or CR, also when a CRLF spans two reads" {
    try expectEvents("a|b|c\nd", "data: a\r\n\r\ndata: b\r\rdata: c\ndata: d\r\n\n");
    const got = try collect(
        &.{ .{ .buffer = "data: a\r" }, .{ .buffer = "\n" }, .{ .buffer = "\r" }, .{ .buffer = "\ndata: b\r\n\r\n" } },
        8,
    );
    defer testing.allocator.free(got);
    try testing.expectEqualStrings("a|b", got);
    const tiny = try collect(&.{.{ .buffer = "data: a\r\n\r\ndata: b\r\rdata: c\n\n" }}, 1);
    defer testing.allocator.free(tiny);
    try testing.expectEqualStrings("a|b|c", tiny);
}

test "one byte order mark at the start of the stream is dropped, also when it spans reads" {
    try expectEvents("a", "\xEF\xBB\xBFdata: a\n\n");
    try expectEvents("", "\xEF\xBB\xBF\xEF\xBB\xBFdata: a\n\n");
    const got = try collect(
        &.{ .{ .buffer = "\xEF" }, .{ .buffer = "\xBB\xBF" }, .{ .buffer = "data: \xEF\xBB\xBFb\n\n" } },
        1,
    );
    defer testing.allocator.free(got);
    try testing.expectEqualStrings("\xEF\xBB\xBFb", got);
    const short = try collect(&.{ .{ .buffer = "\n" }, .{ .buffer = "data: c\r\n\r\n" } }, 1);
    defer testing.allocator.free(short);
    try testing.expectEqualStrings("c", short);
}

test "an event that the end of the stream cuts off is dropped" {
    try expectEvents("a", "data: a\n\ndata: b\n");
    try expectEvents("a", "data: a\n\ndata: b");
}

test "an event longer than the limit fails, also when its lines are short" {
    var buffer: [64]u8 = undefined;
    const long = try testing.allocator.alloc(u8, max_event_bytes + 1);
    defer testing.allocator.free(long);
    @memset(long, 'x');
    var reader: testing.Reader = .init(&buffer, &.{ .{ .buffer = "data: " }, .{ .buffer = long } });
    var events: Events = .{};
    defer events.deinit(testing.allocator);
    try testing.expectError(error.EventTooLong, events.next(testing.allocator, &reader.interface));

    var lines: Events = .{};
    defer lines.deinit(testing.allocator);
    const line = try std.mem.concat(testing.allocator, u8, &.{ "data:", long[0 .. max_event_bytes / 2] });
    defer testing.allocator.free(line);
    try testing.expectEqual(null, try lines.apply(testing.allocator, line));
    try testing.expectError(error.EventTooLong, lines.apply(testing.allocator, line));
}

test "events do not depend on where reads split the stream" {
    try helpers.fuzzBytes(4096, splitAnyStream, &.{
        "\x07\x09data: a\r\n\r\ndata: b\r\rdata: c\n\n",
        "\x00\x02\xEF\xBB\xBFdata: a\n\n: ping\n\ndata\n\n",
    });
}

/// Reads the stream after two leading bytes whole, then split at a point
/// chosen by the second byte through a buffer sized by the first.
fn splitAnyStream(input: []const u8) anyerror!void {
    if (input.len < 2) return;
    const size = @as(usize, input[0]) % 64 + 1;
    const text = input[2..];
    const at = @as(usize, input[1]) % (text.len + 1);
    const whole = try collect(&.{.{ .buffer = text }}, 64);
    defer testing.allocator.free(whole);
    const split = if (at == 0 or at == text.len)
        try collect(&.{.{ .buffer = text }}, size)
    else
        try collect(&.{ .{ .buffer = text[0..at] }, .{ .buffer = text[at..] } }, size);
    defer testing.allocator.free(split);
    try testing.expectEqualStrings(whole, split);
}
