//! Incrementally decodes top-level scalar fields of a streaming JSON object,
//! producing valid JSON snapshots at any chunk boundary including partially
//! streamed string values.

const std = @import("std");
const Allocator = std.mem.Allocator;

const content = @import("../protocol/content.zig");
const helpers = @import("../testing.zig");

const max_fields: usize = 32;
const max_key_bytes: usize = 256;
const max_value_bytes: usize = 4096;
const max_number_bytes: usize = 64;

pub const PartialObject = struct {
    gpa: Allocator,
    scanner: std.json.Scanner,
    depth: usize = 0,
    state: State = .key,
    key_truncated: bool = false,
    val_truncated: bool = false,
    key_buf: std.ArrayList(u8) = .empty,
    val_buf: std.ArrayList(u8) = .empty,
    fields: std.ArrayList(Field) = .empty,
    broken: bool = false,

    const State = enum {
        key,
        value,
        string_value,
        skip_value,
    };

    const Field = struct {
        key: []u8,
        value: Value,

        fn deinit(self: Field, gpa: Allocator) void {
            gpa.free(self.key);
            self.value.deinit(gpa);
        }
    };

    const Value = union(enum) {
        string: []u8,
        number: []u8,
        boolean: bool,
        null,

        fn deinit(self: Value, gpa: Allocator) void {
            switch (self) {
                .string, .number => |buf| gpa.free(buf),
                .boolean, .null => {},
            }
        }
    };

    pub fn init(gpa: Allocator) PartialObject {
        return .{
            .gpa = gpa,
            .scanner = .initStreaming(gpa),
        };
    }

    pub fn deinit(self: *PartialObject) void {
        self.scanner.deinit();
        self.key_buf.deinit(self.gpa);
        self.val_buf.deinit(self.gpa);
        for (self.fields.items) |field| field.deinit(self.gpa);
        self.fields.deinit(self.gpa);
        self.* = undefined;
    }

    /// Feeds the next streamed JSON fragment into the decoder. Malformed
    /// input marks the decoder broken while retaining fields parsed so far.
    pub fn feed(self: *PartialObject, delta: []const u8) void {
        if (self.broken or delta.len == 0) return;
        self.scanner.feedInput(delta);
        while (true) {
            const token = self.scanner.next() catch |err| switch (err) {
                error.BufferUnderrun => return,
                else => {
                    self.broken = true;
                    return;
                },
            };
            self.applyToken(token);
            if (self.broken or token == .end_of_document) return;
        }
    }

    /// Writes a valid JSON object containing all completed top-level scalar
    /// fields plus any currently streaming top-level string field.
    pub fn snapshot(self: *const PartialObject, arena: Allocator) Allocator.Error![]const u8 {
        const active_key: ?[]const u8 = if (self.depth == 1 and
            self.state == .string_value and
            self.key_buf.items.len > 0) self.key_buf.items else null;

        var out: std.Io.Writer.Allocating = .init(arena);
        var jw: std.json.Stringify = .{ .writer = &out.writer };
        jw.beginObject() catch return error.OutOfMemory;
        for (self.fields.items) |field| {
            if (active_key) |k| if (std.mem.eql(u8, field.key, k)) continue;
            jw.objectField(field.key) catch return error.OutOfMemory;
            switch (field.value) {
                .string => |s| jw.write(s) catch return error.OutOfMemory,
                .number => |n| jw.print("{s}", .{n}) catch return error.OutOfMemory,
                .boolean => |b| jw.write(b) catch return error.OutOfMemory,
                .null => jw.write(null) catch return error.OutOfMemory,
            }
        }
        if (active_key) |k| {
            const valid_len = self.val_buf.items.len - content.partialEnd(self.val_buf.items);
            jw.objectField(k) catch return error.OutOfMemory;
            jw.write(self.val_buf.items[0..valid_len]) catch return error.OutOfMemory;
        }
        jw.endObject() catch return error.OutOfMemory;
        return out.written();
    }

    fn applyToken(self: *PartialObject, token: std.json.Token) void {
        switch (token) {
            .object_begin => {
                if (self.depth == 0) {
                    self.depth = 1;
                    self.state = .key;
                } else {
                    if (self.depth == 1) self.resetPending();
                    self.depth += 1;
                }
            },
            .object_end => {
                if (self.depth == 0) {
                    self.broken = true;
                    return;
                }
                self.depth -= 1;
                if (self.depth == 1) self.state = .key;
            },
            .array_begin => {
                if (self.depth == 0) {
                    self.broken = true;
                    return;
                }
                if (self.depth == 1) self.resetPending();
                self.depth += 1;
            },
            .array_end => {
                if (self.depth <= 1) {
                    self.broken = true;
                    return;
                }
                self.depth -= 1;
                if (self.depth == 1) self.state = .key;
            },
            .partial_string => |slice| self.appendPartialString(slice),
            .partial_string_escaped_1 => |buf| self.appendPartialString(&buf),
            .partial_string_escaped_2 => |buf| self.appendPartialString(&buf),
            .partial_string_escaped_3 => |buf| self.appendPartialString(&buf),
            .partial_string_escaped_4 => |buf| self.appendPartialString(&buf),
            .string => |slice| self.finishString(slice),
            .partial_number => |slice| self.appendPartialNumber(slice),
            .number => |slice| self.finishNumber(slice),
            .true => self.finishScalar(.{ .boolean = true }),
            .false => self.finishScalar(.{ .boolean = false }),
            .null => self.finishScalar(.null),
            .end_of_document => {},
            .allocated_string, .allocated_number => unreachable,
        }
    }

    fn resetPending(self: *PartialObject) void {
        self.key_buf.clearRetainingCapacity();
        self.val_buf.clearRetainingCapacity();
        self.key_truncated = false;
        self.val_truncated = false;
    }

    fn appendPartialString(self: *PartialObject, slice: []const u8) void {
        if (self.depth != 1) return;
        switch (self.state) {
            .key => appendBounded(self.gpa, &self.key_buf, slice, max_key_bytes, &self.key_truncated),
            .value, .string_value => {
                self.state = .string_value;
                appendBounded(self.gpa, &self.val_buf, slice, max_value_bytes, &self.val_truncated);
            },
            .skip_value => {},
        }
    }

    fn finishString(self: *PartialObject, slice: []const u8) void {
        if (self.depth != 1) return;
        if (self.state == .key) {
            appendBounded(self.gpa, &self.key_buf, slice, max_key_bytes, &self.key_truncated);
            self.state = if (!self.key_truncated and self.key_buf.items.len > 0) .value else .skip_value;
            return;
        }
        if (self.state == .value or self.state == .string_value) {
            appendBounded(self.gpa, &self.val_buf, slice, max_value_bytes, &self.val_truncated);
            const valid_len = self.val_buf.items.len - content.partialEnd(self.val_buf.items);
            if (self.gpa.dupe(u8, self.val_buf.items[0..valid_len])) |owned| {
                self.putField(.{ .string = owned });
            } else |_| {
                self.broken = true;
            }
        }
        self.resetPending();
        self.state = .key;
    }

    fn appendPartialNumber(self: *PartialObject, slice: []const u8) void {
        if (self.depth != 1 or self.state != .value) return;
        appendBounded(self.gpa, &self.val_buf, slice, max_number_bytes, &self.val_truncated);
    }

    fn finishNumber(self: *PartialObject, slice: []const u8) void {
        if (self.depth != 1) return;
        if (self.state == .value) {
            appendBounded(self.gpa, &self.val_buf, slice, max_number_bytes, &self.val_truncated);
            if (!self.val_truncated and self.val_buf.items.len > 0) {
                if (self.gpa.dupe(u8, self.val_buf.items)) |owned| {
                    self.putField(.{ .number = owned });
                } else |_| {
                    self.broken = true;
                }
            }
        }
        self.resetPending();
        self.state = .key;
    }

    fn finishScalar(self: *PartialObject, value: Value) void {
        if (self.depth != 1) return;
        if (self.state == .value) self.putField(value);
        self.resetPending();
        self.state = .key;
    }

    fn putField(self: *PartialObject, value: Value) void {
        const key = self.key_buf.items;
        for (self.fields.items) |*existing| {
            if (std.mem.eql(u8, existing.key, key)) {
                existing.value.deinit(self.gpa);
                existing.value = value;
                return;
            }
        }
        if (self.fields.items.len >= max_fields) {
            value.deinit(self.gpa);
            return;
        }
        const owned_key = self.gpa.dupe(u8, key) catch {
            value.deinit(self.gpa);
            self.broken = true;
            return;
        };
        self.fields.append(self.gpa, .{ .key = owned_key, .value = value }) catch {
            self.gpa.free(owned_key);
            value.deinit(self.gpa);
            self.broken = true;
        };
    }
};

fn appendBounded(
    gpa: Allocator,
    buf: *std.ArrayList(u8),
    slice: []const u8,
    cap: usize,
    truncated: *bool,
) void {
    if (truncated.* or slice.len == 0) return;
    if (buf.items.len + slice.len <= cap) {
        buf.appendSlice(gpa, slice) catch {
            trimPartialEnd(buf);
            truncated.* = true;
        };
        return;
    }
    const avail = cap - buf.items.len;
    const prefix = slice[0..content.cut(slice, avail)];
    if (prefix.len > 0) {
        buf.appendSlice(gpa, prefix) catch {
            trimPartialEnd(buf);
            truncated.* = true;
            return;
        };
    }
    trimPartialEnd(buf);
    truncated.* = true;
}

fn trimPartialEnd(buf: *std.ArrayList(u8)) void {
    const trailing = content.partialEnd(buf.items);
    if (trailing > 0) buf.shrinkRetainingCapacity(buf.items.len - trailing);
}

const testing = std.testing;

test "PartialObject decodes chunked keys, escapes, and live partial string values" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var partial: PartialObject = .init(testing.allocator);
    defer partial.deinit();

    try testing.expectEqualStrings("{}", try partial.snapshot(arena));
    partial.feed("{\"pa");
    try testing.expectEqualStrings("{}", try partial.snapshot(arena));
    partial.feed("th\":\"src/fo");
    try testing.expectEqualStrings("{\"path\":\"src/fo\"}", try partial.snapshot(arena));

    partial.feed("o.zig\",\"content\":\"line 1\\");
    try testing.expectEqualStrings(
        "{\"path\":\"src/foo.zig\",\"content\":\"line 1\"}",
        try partial.snapshot(arena),
    );
    partial.feed("nline 2\\u0021");
    try testing.expectEqualStrings(
        "{\"path\":\"src/foo.zig\",\"content\":\"line 1\\nline 2!\"}",
        try partial.snapshot(arena),
    );
}

test "PartialObject handles cross-chunk UTF-8 splits, truncation boundaries, and duplicate keys" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var partial: PartialObject = .init(testing.allocator);
    defer partial.deinit();

    const euro = "\xe2\x82\xac";
    partial.feed("{\"text\":\"hi " ++ euro[0..2]);
    const mid = try partial.snapshot(arena);
    try testing.expect(std.unicode.utf8ValidateSlice(mid));
    try testing.expectEqualStrings("{\"text\":\"hi \"}", mid);

    partial.feed(euro[2..] ++ "\",\"text\":\"next");
    const dup = try partial.snapshot(arena);
    const parsed_dup = try std.json.parseFromSliceLeaky(std.json.Value, arena, dup, .{});
    try testing.expectEqualStrings("next", parsed_dup.object.get("text").?.string);

    var capped: PartialObject = .init(testing.allocator);
    defer capped.deinit();
    capped.feed("{\"body\":\"");
    var pad: [max_value_bytes - 1]u8 = undefined;
    @memset(&pad, 'a');
    capped.feed(&pad);
    capped.feed(euro[0..1]);
    capped.feed(euro[1..] ++ "\"}");
    const snap = try capped.snapshot(arena);
    try testing.expect(std.unicode.utf8ValidateSlice(snap));
    const parsed_cap = try std.json.parseFromSliceLeaky(std.json.Value, arena, snap, .{});
    try testing.expectEqual(max_value_bytes - 1, parsed_cap.object.get("body").?.string.len);
}

test "PartialObject handles scalars, nested containers, and later top-level fields" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var partial: PartialObject = .init(testing.allocator);
    defer partial.deinit();

    partial.feed(
        "{\"offset\":12,\"background\":true,\"note\":null," ++
            "\"edits\":[{\"old\":\"a\",\"new\":\"b\"}],\"path\":\"a.zig\"}",
    );
    const snap = try partial.snapshot(arena);
    const parsed = try std.json.parseFromSliceLeaky(std.json.Value, arena, snap, .{});
    const obj = parsed.object;
    try testing.expectEqual(@as(i64, 12), obj.get("offset").?.integer);
    try testing.expectEqual(true, obj.get("background").?.bool);
    try testing.expect(obj.get("note").? == .null);
    try testing.expect(obj.get("edits") == null);
    try testing.expectEqualStrings("a.zig", obj.get("path").?.string);
}

test "PartialObject caps long strings on valid UTF-8 boundaries and survives malformed JSON" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var partial: PartialObject = .init(testing.allocator);
    defer partial.deinit();

    partial.feed("{\"path\":\"a.zig\",\"content\":\"");
    var chunk: [500]u8 = undefined;
    @memset(&chunk, 'x');
    for (0..12) |_| partial.feed(&chunk);
    const snap = try partial.snapshot(arena);
    const parsed = try std.json.parseFromSliceLeaky(std.json.Value, arena, snap, .{});
    try testing.expectEqualStrings("a.zig", parsed.object.get("path").?.string);
    try testing.expectEqual(max_value_bytes, parsed.object.get("content").?.string.len);

    partial.feed("\", bad}");
    try testing.expect(partial.broken);
    const after = try partial.snapshot(arena);
    const after_parsed = try std.json.parseFromSliceLeaky(std.json.Value, arena, after, .{});
    try testing.expectEqualStrings("a.zig", after_parsed.object.get("path").?.string);
}

test "fuzz partial JSON snapshots across chunk boundaries" {
    try helpers.fuzzBytes(8192, checkSnapshots, &.{
        "\x00{\"name\":\"€\\n\\u00e9\",\"x\":[{}],\"n\":-3.5e2}",
        "\x02{\"path\":\"old\",\"path\":\"new",
        "\x7f{\"text\":\"" ++ @as([4095]u8, @splat('a')) ++ "€\"}",
    });
}

fn feedWhole(arena: Allocator, text: []const u8) anyerror!void {
    var partial: PartialObject = .init(arena);
    partial.feed("{\"a\":");
    partial.feed(text);
    _ = try partial.snapshot(arena);
}

test "the cost of partial JSON grows with the length of the input" {
    const tokens = [_][]const u8{
        "[", "]", "{\"a\":", "}", "1,", ",", "\"a\",", "\"", "\\n", "\\u0061", "\"b\":1,", " ",
    };
    try helpers.growth.expectLinear(feedWhole, testing.io, &tokens);
}

fn checkSnapshots(input: []const u8) !void {
    if (input.len == 0) return;
    const size = @max(1 + @as(usize, input[0]), input.len / 64);
    const text = input[1..];
    var chunks: PartialObject = .init(testing.allocator);
    defer chunks.deinit();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var offset: usize = 0;
    while (offset < text.len) {
        const end = @min(offset + size, text.len);
        chunks.feed(text[offset..end]);
        offset = end;
        const snap = try chunks.snapshot(arena.allocator());
        try testing.expect(std.unicode.utf8ValidateSlice(snap));
        const parsed = try std.json.parseFromSliceLeaky(std.json.Value, arena.allocator(), snap, .{});
        try testing.expect(parsed == .object);
        _ = arena.reset(.retain_capacity);
    }
    var whole: PartialObject = .init(testing.allocator);
    defer whole.deinit();
    whole.feed(text);
    if (!whole.broken) {
        try testing.expectEqualStrings(try whole.snapshot(arena.allocator()), try chunks.snapshot(arena.allocator()));
    }
}
