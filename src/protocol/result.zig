//! Result values that tools, attachments, and posts share.

const std = @import("std");
const Allocator = std.mem.Allocator;

const owned = @import("../base/owned.zig");
const attachments = @import("attachments.zig");
const content = @import("content.zig");
const protocol = @import("protocol.zig");
const fixtures = @import("testing.zig");

/// The primary value of a result, for the model and for other readers.
pub const ResultContent = union(enum) {
    /// Literal text.
    text: []const u8,
    /// Any JSON value except a string, which is `text`.
    json: protocol.Json,
    /// One image.
    image: content.Image,
    /// Text and images in order.
    sequence: []const Item,

    /// One item of a sequence.
    pub const Item = union(enum) {
        /// Literal text. It is not empty, and the next item is not text.
        text: []const u8,
        /// One image.
        image: content.Image,
    };

    /// Joins texts and images in order. Returns null for no items, text for
    /// only text, an image for one image, and otherwise a sequence.
    pub fn join(arena: Allocator, items: []const Item) Allocator.Error!?ResultContent {
        var joined: std.ArrayList(Item) = .empty;
        var text: std.ArrayList(u8) = .empty;
        for (items) |item| switch (item) {
            .text => |part| try text.appendSlice(arena, part),
            .image => {
                if (text.items.len > 0) try joined.append(arena, .{ .text = try text.toOwnedSlice(arena) });
                try joined.append(arena, item);
            },
        };
        if (joined.items.len == 0) return if (items.len == 0) null else .{ .text = text.items };
        if (text.items.len > 0) try joined.append(arena, .{ .text = text.items });
        if (joined.items.len == 1) return .{ .image = joined.items[0].image };
        return .{ .sequence = joined.items };
    }

    /// Returns the reason that the content is invalid, or null if it is valid.
    pub fn validate(self: ResultContent) ?[]const u8 {
        switch (self) {
            .text => {},
            .json => |json| if (std.mem.startsWith(u8, json.text, "\"")) return "a string must be text content",
            .image => |image| return attachments.validateImage(image),
            .sequence => |items| {
                if (items.len == 0) return "a content sequence must not be empty";
                var after_text = false;
                for (items) |item| switch (item) {
                    .text => |text| {
                        if (text.len == 0) return "text in a content sequence must not be empty";
                        if (after_text) return "adjacent text in a content sequence must be one item";
                        after_text = true;
                    },
                    .image => |image| {
                        if (attachments.validateImage(image)) |reason| return reason;
                        after_text = false;
                    },
                };
            },
        }
        return null;
    }
};

/// How UIs display a value. UIs derive each omitted field.
pub const Presentation = struct {
    /// Icon name or raw SVG.
    icon: ?[]const u8 = null,
    /// Collapsed one-line label.
    summary: ?content.Block = null,
    /// Parts shown when expanded.
    body: ?content.Body = null,

    /// An explicit presentation, or `false` in JSON to hide the value.
    pub const Setting = union(enum) {
        hidden,
        shown: Presentation,

        pub fn jsonStringify(self: Setting, json: *std.json.Stringify) std.Io.Writer.Error!void {
            switch (self) {
                .hidden => try json.write(false),
                .shown => |presentation| try json.write(presentation),
            }
        }

        pub fn jsonParse(
            arena: Allocator,
            source: anytype,
            options: std.json.ParseOptions,
        ) std.json.ParseError(@TypeOf(source.*))!Setting {
            if (try source.peekNextTokenType() != .false) {
                return .{ .shown = try std.json.innerParse(Presentation, arena, source, options) };
            }
            _ = try source.next();
            return .hidden;
        }

        pub fn jsonParseFromValue(
            arena: Allocator,
            value: std.json.Value,
            options: std.json.ParseOptions,
        ) std.json.ParseFromValueError!Setting {
            if (value == .bool and !value.bool) return .hidden;
            return .{ .shown = try std.json.innerParseFromValue(Presentation, arena, value, options) };
        }
    };

    pub fn jsonStringify(self: Presentation, json: *std.json.Stringify) std.Io.Writer.Error!void {
        try writePresent(self, json);
    }
};

/// The fields that every result shares.
pub const Result = struct {
    /// Primary value. Omitted when the result has none.
    content: ?ResultContent = null,
    /// Ancillary JSON value that UIs do not display and the model does not
    /// receive. An explicit null differs from an omitted value.
    details: ?protocol.Json = null,
    /// How UIs display the result. `false` hides it. UIs derive an omitted
    /// presentation from `content`.
    presentation: ?Presentation.Setting = null,

    pub fn jsonStringify(self: Result, json: *std.json.Stringify) std.Io.Writer.Error!void {
        try writePresent(self, json);
    }

    pub fn jsonParse(
        arena: Allocator,
        source: anytype,
        options: std.json.ParseOptions,
    ) std.json.ParseError(@TypeOf(source.*))!Result {
        return (try std.json.innerParse(Fields, arena, source, options)).result();
    }

    pub fn jsonParseFromValue(
        arena: Allocator,
        value: std.json.Value,
        options: std.json.ParseOptions,
    ) std.json.ParseFromValueError!Result {
        return (try std.json.innerParseFromValue(Fields, arena, value, options)).result();
    }

    /// The fields as `std.json` parses them.
    const Fields = struct {
        content: ?ResultContent = null,
        details: Details = .{},
        presentation: ?Presentation.Setting = null,

        fn result(self: Fields) Result {
            return .{ .content = self.content, .details = self.details.json, .presentation = self.presentation };
        }
    };

    /// `std.json` parses null as an omitted optional before the payload's own
    /// parser runs, so the field itself must not be optional.
    pub const Details = struct {
        json: ?protocol.Json = null,

        pub fn jsonParse(
            arena: Allocator,
            source: anytype,
            options: std.json.ParseOptions,
        ) std.json.ParseError(@TypeOf(source.*))!Details {
            return .{ .json = try std.json.innerParse(protocol.Json, arena, source, options) };
        }

        pub fn jsonParseFromValue(
            arena: Allocator,
            value: std.json.Value,
            options: std.json.ParseOptions,
        ) std.json.ParseFromValueError!Details {
            return .{ .json = try std.json.innerParseFromValue(protocol.Json, arena, value, options) };
        }
    };

    pub fn dupe(self: Result, gpa: Allocator) Allocator.Error!Result {
        return owned.dupe(gpa, self);
    }

    pub fn deinit(self: Result, gpa: Allocator) void {
        owned.deinit(gpa, self);
    }
};

/// Writes `value` as an object without its null fields.
fn writePresent(value: anytype, json: *std.json.Stringify) std.Io.Writer.Error!void {
    try json.beginObject();
    inline for (@typeInfo(@TypeOf(value)).@"struct".field_names) |name| {
        if (@field(value, name)) |present| {
            try json.objectField(name);
            try json.write(present);
        }
    }
    try json.endObject();
}

const testing = std.testing;

const png = fixtures.result_png;

test "a result keeps omitted, null, and false fields distinct in JSON" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    for (fixtures.results) |line| {
        const streamed = try std.json.parseFromSliceLeaky(Result, arena, line, .{});
        try testing.expectEqualStrings(line, try std.json.Stringify.valueAlloc(arena, streamed, .{}));
        const value = try std.json.parseFromSliceLeaky(std.json.Value, arena, line, .{});
        const converted = try std.json.parseFromValueLeaky(Result, arena, value, .{});
        try testing.expectEqualStrings(line, try std.json.Stringify.valueAlloc(arena, converted, .{}));
    }
}

test "a result with an unknown content type or a wrong presentation is refused" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    for ([_][]const u8{
        "{\"content\":\"bare\"}",
        "{\"content\":{}}",
        "{\"content\":{\"video\":\"a\"}}",
        "{\"content\":{\"text\":\"a\",\"json\":1}}",
        "{\"content\":{\"sequence\":[{\"json\":1}]}}",
        "{\"content\":{\"sequence\":[{\"sequence\":[]}]}}",
        "{\"presentation\":true}",
        "{\"presentation\":\"label\"}",
        "{\"presentation\":{\"body\":false}}",
    }) |line| {
        if (std.json.parseFromSliceLeaky(Result, arena, line, .{ .ignore_unknown_fields = true })) |_| {
            std.debug.print("accepted {s}\n", .{line});
            return error.TestUnexpectedResult;
        } else |_| {}
        const value = try std.json.parseFromSliceLeaky(std.json.Value, arena, line, .{});
        if (std.json.parseFromValueLeaky(Result, arena, value, .{ .ignore_unknown_fields = true })) |_| {
            std.debug.print("accepted value {s}\n", .{line});
            return error.TestUnexpectedResult;
        } else |_| {}
    }
}

test "a copied result does not depend on the original" {
    const run = struct {
        fn run(gpa: Allocator) !void {
            for (fixtures.results) |line| {
                const copy = copy: {
                    const parsed = try std.json.parseFromSlice(Result, gpa, line, .{ .allocate = .alloc_always });
                    defer parsed.deinit();
                    break :copy try parsed.value.dupe(gpa);
                };
                defer copy.deinit(gpa);
                const written = try std.json.Stringify.valueAlloc(gpa, copy, .{});
                defer gpa.free(written);
                try testing.expectEqualStrings(line, written);
            }
        }
    }.run;
    try run(testing.allocator);
    try testing.checkAllAllocationFailures(testing.allocator, run, .{});
}

test "content is invalid with an unsupported image, a JSON string, or empty or adjacent sequence text" {
    const image: content.Image = .{ .media_type = "image/png", .data = png };
    const valid = [_]ResultContent{
        .{ .text = "" },
        .{ .json = .{} },
        .{ .json = .{ .text = "[\"a\"]" } },
        .{ .image = image },
        .{ .sequence = &.{ .{ .text = "a" }, .{ .image = image }, .{ .image = image }, .{ .text = "b" } } },
    };
    for (valid) |value| try testing.expectEqual(null, value.validate());
    const invalid = [_]ResultContent{
        .{ .json = .{ .text = "\"a\"" } },
        .{ .image = .{ .media_type = "image/svg+xml", .data = png } },
        .{ .image = .{ .media_type = "image/png", .data = "a" } },
        .{ .sequence = &.{} },
        .{ .sequence = &.{.{ .text = "" }} },
        .{ .sequence = &.{ .{ .text = "a" }, .{ .text = "b" } } },
        .{ .sequence = &.{.{ .image = .{ .media_type = "audio/wav", .data = png } }} },
    };
    for (invalid) |value| try testing.expect(value.validate() != null);
}

test "joined text and images become the simplest content" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const image: ResultContent.Item = .{ .image = .{ .media_type = "image/png", .data = png } };
    const image_json = "{\"image\":{\"media_type\":\"image/png\",\"data\":\"" ++ png ++ "\"}}";
    const cases = [_]struct { []const ResultContent.Item, []const u8 }{
        .{ &.{}, "null" },
        .{ &.{.{ .text = "" }}, "{\"text\":\"\"}" },
        .{ &.{ .{ .text = "a" }, .{ .text = "b" } }, "{\"text\":\"ab\"}" },
        .{ &.{ .{ .text = "" }, image }, image_json },
        .{
            &.{ .{ .text = "a" }, .{ .text = "b" }, image, .{ .text = "" }, image, .{ .text = "c" } },
            "{\"sequence\":[{\"text\":\"ab\"}," ++ image_json ++ "," ++ image_json ++ ",{\"text\":\"c\"}]}",
        },
    };
    for (cases) |case| {
        const joined = try ResultContent.join(arena, case[0]);
        if (joined) |content_value| try testing.expectEqual(null, content_value.validate());
        try testing.expectEqualStrings(case[1], try std.json.Stringify.valueAlloc(arena, joined, .{}));
    }
}
