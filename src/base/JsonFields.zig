//! Iterates over the top-level fields of a JSON object, in any order, without
//! decoding or validating their values.

const std = @import("std");

const JsonFields = @This();

object: []const u8,
index: usize = 0,
at_start: bool = true,

pub const Field = struct {
    /// The name as written, with its escapes.
    name: []const u8,
    /// The JSON text of the value.
    value: []const u8,
    /// The name and the value as they are in the object.
    source: []const u8,
};

pub fn init(object: []const u8) error{Invalid}!JsonFields {
    var self: JsonFields = .{ .object = object };
    try self.expect('{');
    return self;
}

/// Returns null at the end of the object. The object after the returned field
/// is not checked, so it can be cut.
pub fn next(self: *JsonFields) error{Invalid}!?Field {
    if (self.peek() == '}') return null;
    if (!self.at_start) try self.expect(',');
    self.at_start = false;
    if (self.peek() != '"') return error.Invalid;
    const start = self.index;
    self.index = try stringEnd(self.object, start);
    const name = self.object[start + 1 .. self.index - 1];
    try self.expect(':');
    _ = self.peek();
    const value_start = self.index;
    self.index = try valueEnd(self.object, value_start);
    return .{
        .name = name,
        .value = self.object[value_start..self.index],
        .source = self.object[start..self.index],
    };
}

fn peek(self: *JsonFields) ?u8 {
    while (self.index < self.object.len) : (self.index += 1) {
        const byte = self.object[self.index];
        if (!std.ascii.isWhitespace(byte)) return byte;
    }
    return null;
}

fn expect(self: *JsonFields, byte: u8) error{Invalid}!void {
    if (self.peek() != byte) return error.Invalid;
    self.index += 1;
}

fn valueEnd(object: []const u8, start: usize) error{Invalid}!usize {
    var depth: usize = 0;
    var index = start;
    while (index < object.len) {
        switch (object[index]) {
            '"' => {
                index = try stringEnd(object, index);
                if (depth == 0) return index;
                continue;
            },
            '{', '[' => depth += 1,
            '}', ']' => {
                if (depth == 0) return if (index > start) index else error.Invalid;
                depth -= 1;
                if (depth == 0) return index + 1;
            },
            ',', ' ', '\t', '\r', '\n' => if (depth == 0) return if (index > start) index else error.Invalid,
            else => {},
        }
        index += 1;
    }
    return error.Invalid;
}

/// Returns the index after the string that starts at `start`.
fn stringEnd(object: []const u8, start: usize) error{Invalid}!usize {
    var from = start + 1;
    while (std.mem.findScalarPos(u8, object, from, '"')) |quote| {
        var escapes = quote;
        while (escapes > from and object[escapes - 1] == '\\') escapes -= 1;
        if ((quote - escapes) % 2 == 0) return quote + 1;
        from = quote + 1;
    }
    return error.Invalid;
}

const testing = std.testing;

test "the fields of an object are read in order with their JSON values" {
    var fields: JsonFields = try .init(
        \\ { "a" : "x\"}\\" , "b":[1,{"c":"]"}],"d":null, "e":{"a":2} ,"f":-1.5}
    );
    const expected = [_][2][]const u8{
        .{ "a", "\"x\\\"}\\\\\"" },
        .{ "b", "[1,{\"c\":\"]\"}]" },
        .{ "d", "null" },
        .{ "e", "{\"a\":2}" },
        .{ "f", "-1.5" },
    };
    for (expected) |pair| {
        const field = (try fields.next()).?;
        try testing.expectEqualStrings(pair[0], field.name);
        try testing.expectEqualStrings(pair[1], field.value);
    }
    try testing.expectEqual(null, try fields.next());

    var empty: JsonFields = try .init("{}");
    try testing.expectEqual(null, try empty.next());
}

test "a cut object gives its whole fields and then an error" {
    var fields: JsonFields = try .init("{\"a\":1,\"b\":\"cu");
    try testing.expectEqualStrings("a", (try fields.next()).?.name);
    try testing.expectError(error.Invalid, fields.next());
    for ([_][]const u8{ "", "not json", "[1]" }) |text| try testing.expectError(error.Invalid, JsonFields.init(text));
    for ([_][]const u8{ "{", "{\"a\"}", "{\"a\":}", "{\"a\":1", "{1:2}", "{,}" }) |text| {
        var broken: JsonFields = try .init(text);
        try testing.expectError(error.Invalid, broken.next());
    }
}
