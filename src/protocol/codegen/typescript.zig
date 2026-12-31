const std = @import("std");
const Writer = std.Io.Writer;

const ir = @import("ir.zig");
const Node = ir.Node;

pub const backend: ir.Backend = .{
    .filename = "protocol.ts",
    .write = write,
};

fn write(w: *Writer, schema: *const ir.Schema) Writer.Error!void {
    try writeDeclarations(w, schema.types);
    if (schema.types.len != 0) try w.writeByte('\n');
    try declare(w, &.{ .name = "ErrorCode", .kind = .enumeration, .fields = schema.errors });
    try w.writeByte('\n');
    try writeDeclarations(w, &.{
        .{ .name = "Notifications", .kind = .object, .fields = schema.messages },
        .{ .name = "Requests", .kind = .object, .fields = schema.requests },
        .{ .name = "Results", .kind = .object, .fields = schema.results },
        .{ .name = "CoreActionArgs", .kind = .object, .fields = schema.action_args },
        .{ .name = "CoreActionResult", .kind = .object, .fields = schema.action_results },
    });
}

pub fn writeDeclarations(w: *Writer, declarations: []const Node) Writer.Error!void {
    for (declarations, 0..) |*item, index| {
        if (index > 0) try w.writeByte('\n');
        try declare(w, item);
    }
}

fn doc(w: *Writer, text: []const u8, indent: u32) !void {
    if (text.len == 0) return;
    try w.splatByteAll(' ', indent);
    try w.writeAll("/** ");
    var rest = text;
    while (std.mem.find(u8, rest, "*/")) |at| {
        try w.print("{s}*\\/", .{rest[0..at]});
        rest = rest[at + 2 ..];
    }
    try w.print("{s} */\n", .{rest});
}

fn declare(w: *Writer, item: *const Node) !void {
    try doc(w, item.doc, 0);
    if (item.kind == .object) {
        try w.print("export interface {s} ", .{item.name});
        try expression(w, item, 0);
        try w.writeAll("\n");
    } else {
        try w.print("export type {s} = ", .{item.name});
        try expression(w, item, 0);
        try w.writeAll(";\n");
    }
}

fn expression(w: *Writer, item: *const Node, indent: u32) Writer.Error!void {
    switch (item.kind) {
        .reference => try w.writeAll(item.target),
        .none => try w.writeAll("null"),
        .json => try w.writeAll("unknown"),
        .number, .string, .boolean => try w.writeAll(@tagName(item.kind)),
        .literal => try w.print("\"{s}\"", .{item.name}),
        .nullable => {
            try expression(w, &item.fields[0], indent);
            try w.writeAll(" | null");
        },
        .or_false => {
            try expression(w, &item.fields[0], indent);
            try w.writeAll(" | false");
        },
        .array, .map => {
            try w.writeAll(if (item.kind == .array) "Array<" else "Record<string, ");
            try expression(w, &item.fields[0], indent);
            try w.writeAll(">");
        },
        .enumeration, .variant => for (item.fields, 0..) |*field, i| {
            if (i > 0) try w.writeAll(" | ");
            if (item.kind == .variant) try w.print("{{ {s}: ", .{field.name});
            if (field.kind == .none) try w.writeAll("Record<string, never>") else try expression(w, field, indent);
            if (item.kind == .variant) try w.writeAll(" }");
        },
        .object => {
            try w.writeAll("{\n");
            const next = indent + 2;
            for (item.fields) |*field| {
                try doc(w, field.doc, next);
                try w.splatByteAll(' ', next);
                if (isIdentifier(field.name)) {
                    try w.print("{s}{s}: ", .{ field.name, if (field.optional) "?" else "" });
                } else {
                    try w.print("\"{s}\"{s}: ", .{ field.name, if (field.optional) "?" else "" });
                }
                try expression(w, field, next);
                try w.writeAll(";\n");
            }
            try w.splatByteAll(' ', indent);
            try w.writeByte('}');
        },
    }
}

fn isIdentifier(name: []const u8) bool {
    if (name.len == 0) return false;
    for (name, 0..) |ch, i| {
        const ok = (ch >= 'a' and ch <= 'z') or (ch >= 'A' and ch <= 'Z') or ch == '_' or ch == '$' or
            (i > 0 and ch >= '0' and ch <= '9');
        if (!ok) return false;
    }
    return true;
}

test "a doc comment that holds the comment terminator stays one comment" {
    var out: Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    try doc(&out.writer, "a */ b", 0);
    try std.testing.expectEqualStrings("/** a *\\/ b */\n", out.written());
}
