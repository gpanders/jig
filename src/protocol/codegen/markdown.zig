const std = @import("std");
const Writer = std.Io.Writer;

const ir = @import("ir.zig");
const Node = ir.Node;

pub const backend: ir.Backend = .{
    .filename = "protocol-reference.md",
    .write = write,
};

test "a request lists its parameters and result, and a type lists its nested fields" {
    var out: Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    const text: Node = .{ .kind = .string };
    const mode: Node = .{
        .name = "mode",
        .doc = "How it runs.",
        .kind = .enumeration,
        .fields = &.{ .{ .name = "fast", .doc = "At once.", .kind = .literal }, .{ .name = "slow", .kind = .literal } },
    };
    const inner: Node = .{ .name = "calls", .doc = "The calls.", .kind = .array, .fields = &.{
        .{ .kind = .object, .fields = &.{.{ .name = "id", .doc = "The call ID.", .kind = .string }} },
    } };
    try write(&out.writer, &.{
        .requests = &.{.{ .name = "open", .doc = "Opens it.", .kind = .object, .fields = &.{
            .{ .name = "path", .doc = "The file.", .kind = .string, .optional = true },
        } }},
        .results = &.{.{ .name = "open", .doc = "The opened file.", .kind = .reference, .target = "File" }},
        .messages = &.{},
        .errors = &.{.{ .name = "not_found", .doc = "No such file.", .kind = .literal }},
        .types = &.{.{ .name = "File", .doc = "A file.", .kind = .object, .fields = &.{
            .{ .name = "owner", .doc = "Who owns it.", .kind = .nullable, .fields = &.{text} },
            .{ .name = "icon", .doc = "Its icon.", .kind = .or_false, .fields = &.{text} },
            mode,
            inner,
        } }},
    });
    const start = std.mem.find(u8, out.written(), "## Requests").?;
    try std.testing.expectEqualStrings(
        \\## Requests
        \\
        \\### `open`
        \\
        \\Opens it.
        \\
        \\Parameters: object
        \\
        \\- `path` (optional): string. The file.
        \\
        \\Result: `File`. The opened file.
        \\
        \\## Messages
        \\
        \\## Types
        \\
        \\### `File`
        \\
        \\A file.
        \\
        \\Value: object
        \\
        \\- `owner`: string or `null`. Who owns it.
        \\- `icon`: string or `false`. Its icon.
        \\- `mode`: one of these strings. How it runs.
        \\  - `"fast"`: At once.
        \\  - `"slow"`
        \\- `calls`: array of object. The calls.
        \\  - `id`: string. The call ID.
        \\
        \\## Errors
        \\
        \\- `not_found`: No such file.
        \\
    , out.written()[start..]);
}

fn write(w: *Writer, schema: *const ir.Schema) Writer.Error!void {
    try w.writeAll(
        \\# Protocol reference
        \\
        \\This page lists every request, message, type, and error of the protocol.
        \\Read [Protocol](protocol.md) first. It explains the order of requests and messages.
        \\
        \\## Requests
        \\
        \\
    );
    for (schema.requests) |*request| {
        try heading(w, request);
        try value(w, "Parameters", request, "");
        for (schema.results) |*result| {
            if (!std.mem.eql(u8, result.name, request.name)) continue;
            try value(w, "Result", result, result.doc);
        }
    }
    try w.writeAll("## Messages\n\n");
    for (schema.messages) |*message| {
        try heading(w, message);
        try value(w, "Parameters", message, "");
    }
    try w.writeAll("## Types\n\n");
    for (schema.types) |*item| {
        try heading(w, item);
        try value(w, "Value", item, "");
    }
    try w.writeAll("## Errors\n\n");
    for (schema.errors) |*item| {
        try w.print("- `{s}`: ", .{item.name});
        try prose(w, item.doc);
        try w.writeByte('\n');
    }
}

fn heading(w: *Writer, item: *const Node) Writer.Error!void {
    try w.print("### `{s}`\n\n", .{item.name});
    if (item.doc.len == 0) return;
    try prose(w, item.doc);
    try w.writeAll("\n\n");
}

fn value(w: *Writer, label: []const u8, item: *const Node, doc: []const u8) Writer.Error!void {
    try w.print("{s}: ", .{label});
    try shape(w, item);
    if (doc.len > 0) {
        try w.writeAll(". ");
        try prose(w, doc);
    }
    try w.writeAll("\n\n");
    if (children(item).len == 0) return;
    try list(w, item, 0);
    try w.writeByte('\n');
}

fn list(w: *Writer, item: *const Node, indent: u32) Writer.Error!void {
    const parent = container(item);
    for (parent.fields) |*field| {
        try w.splatByteAll(' ', indent);
        if (parent.kind == .enumeration) {
            try w.print("- `\"{s}\"`", .{field.name});
            if (field.doc.len > 0) try w.writeAll(": ");
        } else {
            try w.print("- `{s}`{s}: ", .{ field.name, if (field.optional) " (optional)" else "" });
            try shape(w, field);
            if (field.doc.len > 0) try w.writeAll(". ");
        }
        try prose(w, field.doc);
        try w.writeByte('\n');
        if (parent.kind != .enumeration) try list(w, field, indent + 2);
    }
}

fn shape(w: *Writer, item: *const Node) Writer.Error!void {
    switch (item.kind) {
        .reference => try w.print("`{s}`", .{item.target}),
        .none => try w.writeAll("`{}`"),
        .json => try w.writeAll("any JSON value"),
        .string, .boolean, .object => try w.writeAll(@tagName(item.kind)),
        .number => {
            const number = item.number orelse return w.writeAll("number");
            if (!number.integer) return w.print("{d}-bit floating-point number", .{number.bits});
            try w.print("{s} {d}-bit integer", .{ if (number.signed) "signed" else "unsigned", number.bits });
        },
        .literal => try w.print("`\"{s}\"`", .{item.name}),
        .enumeration => try w.writeAll("one of these strings"),
        .variant => try w.writeAll("object with exactly one of these keys"),
        .nullable => {
            try shape(w, &item.fields[0]);
            try w.writeAll(" or `null`");
        },
        .or_false => {
            try shape(w, &item.fields[0]);
            try w.writeAll(" or `false`");
        },
        .array => {
            try w.writeAll("array of ");
            try shape(w, &item.fields[0]);
        },
        .map => {
            try w.writeAll("object with string keys and values of ");
            try shape(w, &item.fields[0]);
        },
    }
}

fn container(item: *const Node) *const Node {
    return switch (item.kind) {
        .nullable, .or_false, .array, .map => container(&item.fields[0]),
        else => item,
    };
}

fn children(item: *const Node) []const Node {
    return container(item).fields;
}

fn prose(w: *Writer, text: []const u8) Writer.Error!void {
    var lines = std.mem.splitScalar(u8, text, '\n');
    var first = true;
    while (lines.next()) |line| {
        if (!first) try w.writeByte(' ');
        try w.writeAll(std.mem.trim(u8, line, " "));
        first = false;
    }
}
