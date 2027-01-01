const std = @import("std");
const Allocator = std.mem.Allocator;
const Ast = std.zig.Ast;

const mapValue = @import("../../base/owned.zig").mapValue;
const actions = @import("../actions.zig");
const attachments = @import("../attachments.zig");
const content = @import("../content.zig");
const protocol = @import("../protocol.zig");
const results = @import("../result.zig");
const ir = @import("ir.zig");
const Node = ir.Node;

const Text = []const u8;
pub const NamedType = struct { type, Text };

const omit_defaults = [_]type{
    content.Style,
    content.Block.Run,
    content.File,
    content.File.Highlight,
    content.Part,
    content.Part.Action,
    content.PartInput,
    results.Presentation,
    results.Result,
    attachments.ResolvedReference,
};

const incoming = reachable(&.{ protocol.Message, protocol.Response.Result, actions.CoreResult });

const declared = namedTypes(
    fields(&.{ content.PartInput, results.Result }, reachable(&.{
        protocol.Message,
        protocol.Request.Method,
        protocol.Response.Result,
        actions.CoreArgs,
        actions.CoreResult,
    })),
);

fn isNamed(comptime T: type) bool {
    return switch (@typeInfo(T)) {
        .@"struct", .@"union", .@"enum" => std.mem.find(u8, @typeName(T), "__") == null and
            std.mem.findScalar(u8, @typeName(T), '(') == null and
            !(T == protocol.Json) and !(T == results.Presentation.Setting),
        else => false,
    };
}

fn typeName(comptime T: type) []const u8 {
    var name: []const u8 = "";
    var parts = std.mem.splitScalar(u8, @typeName(T), '.');
    while (parts.next()) |part| {
        if (std.ascii.isUpper(part[0])) name = name ++ part;
    }
    return name;
}

/// The container types in the payloads of `unions`. The wire carries a
/// response's result as its own envelope, so `response` is left out.
fn reachable(comptime unions: []const type) []const type {
    @setEvalBranchQuota(2_000_000);
    var found: []const type = &.{};
    for (unions) |Root| {
        const info = @typeInfo(Root).@"union";
        for (info.field_names, info.field_types) |field, Field| {
            if (!std.mem.eql(u8, field, "response")) found = visit(Field, found);
        }
    }
    return found;
}

fn namedTypes(comptime types: []const type) []const type {
    @setEvalBranchQuota(2_000_000);
    var named: []const type = &.{};
    for (types) |T| {
        if (!isNamed(T)) continue;
        for (named) |earlier| {
            if (std.mem.eql(u8, typeName(T), typeName(earlier))) {
                @compileError("two protocol types are named " ++ typeName(T));
            }
        }
        named = named ++ .{T};
    }
    return named;
}

fn visit(comptime T: type, comptime found: []const type) []const type {
    if (std.mem.findScalar(type, found, T) != null or T == protocol.Json) return found;
    if (T == results.Presentation.Setting) return visit(results.Presentation, found);
    if (custom(T)) return found ++ .{T};
    return switch (@typeInfo(T)) {
        .optional => |info| visit(info.child, found),
        .pointer => |info| blk: {
            if (info.size != .slice) @compileError(@typeName(T));
            break :blk if (info.child == u8) found else visit(info.child, found);
        },
        .@"struct" => |info| if (mapValue(T)) |Value|
            visit(Value, found)
        else
            fields(info.field_types, found ++ .{T}),
        .@"union" => |info| fields(info.field_types, found ++ .{T}),
        .@"enum" => found ++ .{T},
        else => found,
    };
}

fn fields(comptime types: []const type, comptime found: []const type) []const type {
    var next = found;
    for (types) |Field| next = visit(Field, next);
    return next;
}

pub fn read(arena: Allocator) !ir.Schema {
    var docs: Reader(&.{}, incoming) = .{ .arena = arena };
    inline for (.{ "protocol", "content", "result", "attachments", "meter", "dialog", "actions" }) |file| {
        const tree: Ast = try .parse(arena, @embedFile("../" ++ file ++ ".zig"), .{});
        try docs.collect(&tree, tree.rootDecls(), "");
    }
    return .{
        .requests = try docs.members(protocol.Request.Method, "Request.Method"),
        .results = try docs.members(protocol.Response.Result, "Response.Result"),
        .messages = try docs.members(protocol.Message, "Message"),
        .errors = try docs.members(protocol.Response.Error.Code, "Response.Error.Code"),
        .types = try docs.types(declared),
        .action_args = try docs.members(actions.CoreArgs, "CoreArgs"),
        .action_results = try docs.members(actions.CoreResult, "CoreResult"),
    };
}

pub fn fromTypes(comptime named: []const NamedType, arena: Allocator) ![]const Node {
    const list = comptime blk: {
        var roots: []const type = &.{};
        for (named) |entry| roots = roots ++ .{entry[0]};
        break :blk fields(roots, &.{});
    };
    const reader: Reader(named, list) = .{ .arena = arena };
    return reader.types(comptime namedTypes(list));
}

fn custom(comptime T: type) bool {
    if (T == content.Bundle or T == content.Bundle.Value or T == content.Audience) return true;
    if (std.mem.findScalar(type, &omit_defaults, T) != null) return false;
    if (mapValue(T) != null) return false;
    if (std.meta.hasFn(T, "jsonStringify")) @compileError("missing encoding for " ++ @typeName(T));
    return false;
}

fn Reader(comptime names: []const NamedType, comptime received: []const type) type {
    return struct {
        arena: Allocator,
        comments: std.StringHashMapUnmanaged(Text) = .empty,

        const Self = @This();

        fn nameOf(comptime T: type) Text {
            inline for (names) |entry| {
                if (entry[0] == T) return entry[1];
            }
            return typeName(T);
        }

        fn collect(
            self: *Self,
            ast: *const Ast,
            nodes: []const Ast.Node.Index,
            parent: Text,
        ) (std.zig.string_literal.ParseError || error{DuplicateDocKey})!void {
            var buffer: [2]Ast.Node.Index = undefined;
            for (nodes) |node| {
                const name, const init = if (ast.fullVarDecl(node)) |decl|
                    .{ decl.ast.mut_token + 1, decl.ast.init_node.unwrap() }
                else if (ast.fullContainerField(node)) |field|
                    .{ field.ast.main_token, field.ast.type_expr.unwrap() }
                else
                    continue;
                const token = ast.tokenSlice(name);
                const identifier = if (token[0] == '@')
                    try std.zig.string_literal.parseAlloc(self.arena, token[1..])
                else
                    token;
                const key = try self.path(parent, identifier);
                const first = ast.firstToken(node);
                var start = first;
                while (start > 0 and ast.tokenTag(start - 1) == .doc_comment) start -= 1;
                if (start < first) {
                    var lines: std.ArrayList(Text) = .empty;
                    for (start..first) |i| {
                        const line = ast.tokenSlice(@intCast(i))[3..];
                        try lines.append(self.arena, std.mem.trim(u8, line, " "));
                    }
                    const entry = try self.comments.getOrPut(self.arena, key);
                    if (entry.found_existing) return error.DuplicateDocKey;
                    entry.value_ptr.* = try std.mem.join(self.arena, " ", lines.items);
                }
                const container = ast.fullContainerDecl(&buffer, init orelse continue) orelse continue;
                try self.collect(ast, container.ast.members, key);
            }
        }

        fn path(self: *const Self, parent: Text, name: Text) !Text {
            if (parent.len == 0) return name;
            return std.mem.join(self.arena, ".", &.{ parent, name });
        }

        fn types(self: *const Self, comptime list: []const type) ![]const Node {
            @setEvalBranchQuota(500_000);
            const result = try self.arena.alloc(Node, list.len);
            inline for (list, result) |T, *item| {
                const key = comptime blk: {
                    var parts = std.mem.splitScalar(u8, @typeName(T), '.');
                    while (parts.peek()) |part| {
                        if (std.ascii.isUpper(part[0])) break :blk parts.rest();
                        _ = parts.next();
                    }
                    unreachable;
                };
                item.* = try self.shape(T, key);
                item.name = comptime nameOf(T);
                item.doc = self.comments.get(key) orelse "";
            }
            return result;
        }

        fn members(self: *const Self, comptime T: type, parent: Text) Allocator.Error![]const Node {
            @setEvalBranchQuota(500_000);
            const info = @field(@typeInfo(T), @tagName(@typeInfo(T)));
            var result: std.ArrayList(Node) = .empty;
            inline for (info.field_names, 0..) |name, i| {
                if (T == protocol.Message and comptime std.mem.eql(u8, name, "response")) continue;
                const key = try self.path(parent, name);
                var item: Node = if (@typeInfo(T) == .@"enum")
                    .{ .kind = .literal }
                else
                    try self.expression(info.field_types[i], key);
                item.name = name;
                item.doc = self.comments.get(key) orelse "";
                if (@typeInfo(T) == .@"struct") {
                    item.optional = comptime info.field_attrs[i].defaultValue(info.field_types[i]) != null and
                        (std.mem.findScalar(type, &omit_defaults, T) != null or
                            std.mem.findScalar(type, received, T) == null) and
                        !(T == content.Part and std.mem.eql(u8, name, "bundle"));
                }
                try result.append(self.arena, item);
            }
            return result.items;
        }

        fn expression(self: *const Self, comptime T: type, key: Text) Allocator.Error!Node {
            if (comptime isNamed(T)) return .{ .kind = .reference, .target = comptime nameOf(T) };
            return self.shape(T, key);
        }

        fn child(self: *const Self, comptime T: type, key: Text) Allocator.Error![]const Node {
            const items = try self.arena.alloc(Node, 1);
            items[0] = try self.expression(T, key);
            return items;
        }

        fn shape(self: *const Self, comptime T: type, key: Text) Allocator.Error!Node {
            if (T == protocol.Json or T == results.Result.Details or T == content.Bundle.Value) {
                return .{ .kind = .json };
            }
            if (T == content.Bundle) return .{ .kind = .map, .fields = &.{.{ .kind = .json }} };
            if (T == content.Audience) return .{ .kind = .array, .fields = &.{.{ .kind = .enumeration, .fields = &.{
                .{ .kind = .literal, .name = "model" }, .{ .kind = .literal, .name = "ui" },
            } }} };
            if (T == results.Presentation.Setting) {
                return .{ .kind = .or_false, .fields = try self.child(results.Presentation, key) };
            }
            if (comptime mapValue(T)) |Value| return .{ .kind = .map, .fields = try self.child(Value, key) };
            return switch (@typeInfo(T)) {
                .void => .{ .kind = .none },
                .bool => .{ .kind = .boolean },
                .int => |info| .{ .kind = .number, .number = .{
                    .integer = true,
                    .signed = info.signedness == .signed,
                    .bits = info.bits,
                } },
                .float => |info| .{ .kind = .number, .number = .{
                    .integer = false,
                    .signed = true,
                    .bits = info.bits,
                } },
                .optional => |info| .{ .kind = .nullable, .fields = try self.child(info.child, key) },
                .pointer => |info| blk: {
                    if (info.size != .slice) @compileError(@typeName(T));
                    break :blk if (info.child == u8)
                        .{ .kind = .string }
                    else
                        .{ .kind = .array, .fields = try self.child(info.child, key) };
                },
                .@"enum" => .{ .kind = .enumeration, .fields = try self.members(T, key) },
                .@"union" => .{ .kind = .variant, .fields = try self.members(T, key) },
                .@"struct" => .{
                    .kind = .object,
                    .fields = try self.members(T, key),
                },
                else => @compileError(@typeName(T)),
            };
        }
    };
}
