//! Reads the protocol's requests, results, errors and messages from the
//! source of the protocol module, with their doc comments.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Ast = std.zig.Ast;

/// A variant of a union or an enum.
pub const Variant = struct {
    name: []const u8,
    /// The doc comment, without `///` and with lines joined by spaces.
    doc: []const u8,
    /// The payload type as written. Empty for a variant without one.
    type: []const u8,
};

pub const Protocol = struct {
    requests: []const Variant,
    results: []const Variant,
    errors: []const Variant,
    messages: []const Variant,
};

pub const Error = Allocator.Error || error{MissingDecl};

/// Reads `Request.Method`, `Response.Result`, `Response.Error.Code` and
/// `Message` from the protocol module's source.
pub fn read(arena: Allocator, ast: *const Ast) Error!Protocol {
    return .{
        .requests = try variants(arena, ast, &.{ "Request", "Method" }),
        .results = try variants(arena, ast, &.{ "Response", "Result" }),
        .errors = try variants(arena, ast, &.{ "Response", "Error", "Code" }),
        .messages = try variants(arena, ast, &.{"Message"}),
    };
}

fn variants(arena: Allocator, ast: *const Ast, path: []const []const u8) Error![]const Variant {
    var members = ast.rootDecls();
    var buffer: [2]Ast.Node.Index = undefined;
    for (path) |name| {
        const decl = find(ast, members, name) orelse return error.MissingDecl;
        const init = ast.fullVarDecl(decl).?.ast.init_node.unwrap() orelse return error.MissingDecl;
        const container = ast.fullContainerDecl(&buffer, init) orelse return error.MissingDecl;
        members = container.ast.members;
    }

    var out: std.ArrayList(Variant) = .empty;
    for (members) |member| {
        const field = ast.fullContainerField(member) orelse continue;
        const typed = ast.tokenTag(field.ast.main_token + 1) == .colon;
        const type_text = if (field.ast.type_expr.unwrap()) |node| if (typed) source(ast, node) else "" else "";
        try out.append(arena, .{
            .name = ast.tokenSlice(field.ast.main_token),
            .doc = try doc(arena, ast, ast.firstToken(member)),
            .type = type_text,
        });
    }

    return out.items;
}

fn find(ast: *const Ast, members: []const Ast.Node.Index, name: []const u8) ?Ast.Node.Index {
    for (members) |member| {
        const decl = ast.fullVarDecl(member) orelse continue;
        if (std.mem.eql(u8, ast.tokenSlice(decl.ast.mut_token + 1), name)) return member;
    }

    return null;
}

fn source(ast: *const Ast, node: Ast.Node.Index) []const u8 {
    const start = ast.tokenStart(ast.firstToken(node));
    const last = ast.lastToken(node);
    return ast.source[start .. ast.tokenStart(last) + ast.tokenSlice(last).len];
}

fn doc(arena: Allocator, ast: *const Ast, first: Ast.TokenIndex) Allocator.Error![]const u8 {
    var start = first;
    while (start > 0 and ast.tokenTag(start - 1) == .doc_comment) start -= 1;

    var text: std.ArrayList(u8) = .empty;
    for (start..first) |token| {
        const line = std.mem.trim(u8, ast.tokenSlice(@intCast(token))["///".len..], " ");
        if (text.items.len > 0) try text.append(arena, ' ');
        try text.appendSlice(arena, line);
    }

    return text.items;
}

const testing = std.testing;

test "the protocol's variants are read with their doc comments and payload types" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const text =
        \\pub const Request = struct {
        \\    id: u32,
        \\    pub const Method = union(enum) {
        \\        /// Registers a UI.
        \\        /// It can reply.
        \\        attach: struct { version: u32 = 1 },
        \\        detach,
        \\    };
        \\};
        \\pub const Response = struct {
        \\    pub const Result = union(enum) { attach: Attached, detach };
        \\    pub const Error = struct {
        \\        pub const Code = enum {
        \\            /// To `attach`: already attached.
        \\            already_attached,
        \\        };
        \\    };
        \\};
        \\pub const Message = union(enum) {
        \\    response: Response,
        \\    /// Text that streams.
        \\    text_delta: []const u8,
        \\    pub fn deinit() void {}
        \\};
    ;
    var ast: Ast = try .parse(arena, text, .{});
    const protocol = try read(arena, &ast);

    try testing.expectEqual(2, protocol.requests.len);
    try testing.expectEqualStrings("attach", protocol.requests[0].name);
    try testing.expectEqualStrings("Registers a UI. It can reply.", protocol.requests[0].doc);
    try testing.expectEqualStrings("struct { version: u32 = 1 }", protocol.requests[0].type);
    try testing.expectEqualStrings("detach", protocol.requests[1].name);
    try testing.expectEqualStrings("", protocol.requests[1].type);
    try testing.expectEqualStrings("Attached", protocol.results[0].type);
    try testing.expectEqualStrings("To `attach`: already attached.", protocol.errors[0].doc);
    try testing.expectEqual(2, protocol.messages.len);
    try testing.expectEqualStrings("text_delta", protocol.messages[1].name);
    try testing.expectEqualStrings("[]const u8", protocol.messages[1].type);
}

test "a missing declaration is an error" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var ast: Ast = try .parse(arena, "pub const Message = union(enum) {};", .{});
    try testing.expectError(error.MissingDecl, read(arena, &ast));
}
