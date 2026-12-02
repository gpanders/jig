//! Wraps lines longer than 120 bytes in Zig files.
//!
//! On each long line, the tool adds a trailing comma to the outermost list
//! that opens and closes on that line. A list is a call's arguments, a
//! function's parameters, an initializer's items, a container's or an error
//! set's fields, or a switch prong's values. When the line has no list, the
//! tool breaks it after the widest `and` or `or`. When it has neither, the
//! tool splits a long string literal in two with `++`.
//!
//! Then the tool formats the file as `zig fmt` does and repeats until no long
//! line can be wrapped. It prints each long line that is left.
//!
//! Usage: zig build wrap -- <file or directory>...

const std = @import("std");

const Allocator = std.mem.Allocator;
const Ast = std.zig.Ast;
const Io = std.Io;

const line_length_max = 120;
const passes_max = 32;

/// Text to insert into the source.
const Insert = struct {
    offset: u32,
    text: []const u8,

    fn after(context: void, a: Insert, b: Insert) bool {
        _ = context;
        return a.offset > b.offset;
    }
};

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const io = init.io;
    const args = try init.minimal.args.toSlice(arena);
    var stdout_buffer: [4096]u8 = undefined;
    var stdout = Io.File.stdout().writer(io, &stdout_buffer);
    defer stdout.interface.flush() catch {}; // ziglint-ignore: Z026

    for (args[1..]) |arg| {
        const stat = try Io.Dir.cwd().statFile(io, arg, .{});
        if (stat.kind != .directory) {
            try wrapFile(arena, io, &stdout.interface, arg);
            continue;
        }
        var dir = try Io.Dir.cwd().openDir(io, arg, .{ .iterate = true });
        defer dir.close(io);
        var walker = try dir.walk(arena);
        defer walker.deinit();
        while (try walker.next(io)) |entry| {
            if (entry.kind != .file or !std.mem.endsWith(u8, entry.basename, ".zig")) continue;
            const path = try Io.Dir.path.join(arena, &.{ arg, entry.path });
            try wrapFile(arena, io, &stdout.interface, path);
        }
    }
}

fn wrapFile(arena: Allocator, io: Io, out: *Io.Writer, path: []const u8) !void {
    const original = try Io.Dir.cwd().readFileAllocOptions(io, path, arena, .unlimited, .of(u8), 0);
    var source: [:0]const u8 = original;
    var pass: u32 = 0;
    while (pass < passes_max) : (pass += 1) {
        var tree = try Ast.parse(arena, source, .{ .mode = .zig });
        if (tree.errors.len > 0) {
            try out.print("{s}: skipped, does not parse\n", .{path});
            return;
        }
        const inserts = try plan(arena, &tree);
        if (inserts.len == 0) break;
        var edited: std.ArrayList(u8) = .empty;
        try edited.appendSlice(arena, source);
        for (inserts) |insert| try edited.insertSlice(arena, insert.offset, insert.text);
        try edited.append(arena, 0);
        var wrapped = try Ast.parse(arena, edited.items[0 .. edited.items.len - 1 :0], .{ .mode = .zig });
        if (wrapped.errors.len > 0) {
            try out.print("{s}: skipped, a wrap does not parse\n", .{path});
            return;
        }
        source = try arena.dupeSentinel(u8, try wrapped.renderAlloc(arena), 0);
    }
    if (!std.mem.eql(u8, source, original)) {
        try Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = source });
    }
    try printLongLines(out, path, source);
}

/// One insert for each long line that can be wrapped, last first.
fn plan(arena: Allocator, tree: *const Ast) ![]const Insert {
    const starts = try lineStarts(arena, tree.source);
    var by_line: std.array_hash_map.Auto(u32, Insert) = .empty;
    try planCommas(arena, tree, starts, &by_line);
    try planBreaks(arena, tree, starts, &by_line);
    try planSplits(arena, tree, starts, &by_line);
    const inserts = try arena.dupe(Insert, by_line.values());
    std.mem.sort(Insert, inserts, {}, Insert.after);
    return inserts;
}

/// Adds a trailing comma to the widest list that opens and closes on each
/// long line.
fn planCommas(
    arena: Allocator,
    tree: *const Ast,
    starts: []const u32,
    by_line: *std.array_hash_map.Auto(u32, Insert),
) !void {
    var widest: std.array_hash_map.Auto(u32, [2]Ast.TokenIndex) = .empty;
    for (0..tree.nodes.len) |index| {
        const node: Ast.Node.Index = @fromBackingInt(@intCast(index));
        const close = closingToken(tree, node) orelse continue;
        switch (tree.tokenTag(close - 1)) {
            .comma, .semicolon, .l_paren, .l_brace, .l_bracket => continue,
            else => {},
        }
        const open = switch (tree.nodeTag(node)) {
            .switch_case, .switch_case_inline => tree.firstToken(node),
            else => matchingToken(tree, close, .backward),
        };
        const line = longLineOf(tree, starts, open, close) orelse continue;
        const entry = try widest.getOrPut(arena, line);
        if (!entry.found_existing or open < entry.value_ptr[0]) entry.value_ptr.* = .{ open, close };
    }
    for (widest.keys(), widest.values()) |line, pair| {
        try by_line.put(arena, line, .{ .offset = tokenEnd(tree, pair[1] - 1), .text = "," });
    }
}

/// Breaks the line after the operator of the widest `and` or `or` on each
/// long line without a list to wrap.
fn planBreaks(
    arena: Allocator,
    tree: *const Ast,
    starts: []const u32,
    by_line: *std.array_hash_map.Auto(u32, Insert),
) !void {
    var widest: std.array_hash_map.Auto(u32, [2]Ast.TokenIndex) = .empty;
    for (0..tree.nodes.len) |index| {
        const node: Ast.Node.Index = @fromBackingInt(@intCast(index));
        switch (tree.nodeTag(node)) {
            .bool_and, .bool_or => {},
            else => continue,
        }
        const first = tree.firstToken(node);
        const line = longLineOf(tree, starts, first, tree.lastToken(node)) orelse continue;
        if (by_line.contains(line)) continue;
        const entry = try widest.getOrPut(arena, line);
        if (!entry.found_existing or first < entry.value_ptr[0]) {
            entry.value_ptr.* = .{ first, tree.nodeMainToken(node) };
        }
    }
    for (widest.keys(), widest.values()) |line, pair| {
        try by_line.put(arena, line, .{ .offset = tokenEnd(tree, pair[1]), .text = "\n" });
    }
}

/// Splits the first string literal that crosses the limit on each long line
/// without a list or an operator to wrap.
fn planSplits(
    arena: Allocator,
    tree: *const Ast,
    starts: []const u32,
    by_line: *std.array_hash_map.Auto(u32, Insert),
) !void {
    for (0..tree.tokens.len) |index| {
        const token: Ast.TokenIndex = @intCast(index);
        if (tree.tokenTag(token) != .string_literal) continue;
        // `++` binds looser than these, so a split would change what they apply to.
        switch (tree.tokenTag(token + 1)) {
            .period, .period_asterisk, .l_bracket => continue,
            else => {},
        }
        if (token > 0 and tree.tokenTag(token - 1) == .ampersand) continue;
        const start = tree.tokenStart(token);
        const line = lineOf(starts, start);
        if (by_line.contains(line)) continue;
        if (lineLength(tree.source, starts, line) <= line_length_max) continue;
        // Room for `" ++` after the first part.
        const limit = starts[line] + line_length_max - 4;
        const end = tokenEnd(tree, token);
        if (end <= limit or start + 1 >= limit) continue;
        const split = splitOffset(tree.source[start..end], limit - start) orelse continue;
        try by_line.put(arena, line, .{ .offset = start + split, .text = "\" ++\n\"" });
    }
}

/// The offset in `literal` to split it at, at most `limit`, or null. Prefers
/// the end of a space or a comma, and never splits an escape sequence.
fn splitOffset(literal: []const u8, limit: u32) ?u32 {
    var best_any: ?u32 = null;
    var best_word: ?u32 = null;
    var index: u32 = 1;
    while (index < literal.len - 1) {
        const width = escapeWidth(literal[index..]);
        if (index + width > limit) break;
        index += width;
        if (index >= literal.len - 1) break;
        best_any = index;
        const previous = literal[index - 1];
        if (width == 1 and (previous == ' ' or previous == ',')) best_word = index;
    }
    const found = best_word orelse best_any orelse return null;
    return if (found > 1) found else null;
}

/// The bytes of the character or escape sequence at the start of `text`.
fn escapeWidth(text: []const u8) u32 {
    if (text[0] != '\\' or text.len < 2) {
        const len = std.unicode.utf8ByteSequenceLength(text[0]) catch 1;
        return @intCast(@min(len, text.len));
    }
    return switch (text[1]) {
        'x' => 4,
        'u' => @intCast((std.mem.findScalar(u8, text, '}') orelse 1) + 1),
        else => 2,
    };
}

/// The 0-based line of tokens `first` through `last` when they are on one
/// line and that line is too long, or null.
fn longLineOf(tree: *const Ast, starts: []const u32, first: Ast.TokenIndex, last: Ast.TokenIndex) ?u32 {
    const line = lineOf(starts, tree.tokenStart(first));
    if (line != lineOf(starts, tree.tokenStart(last))) return null;
    if (lineLength(tree.source, starts, line) <= line_length_max) return null;
    return line;
}

/// The token after the list of a call, function signature, initializer,
/// container, error set or switch prong, or null for other nodes.
fn closingToken(tree: *const Ast, node: Ast.Node.Index) ?Ast.TokenIndex {
    return switch (tree.nodeTag(node)) {
        .call_one,
        .call,
        .builtin_call_two,
        .builtin_call,
        .struct_init_one,
        .struct_init_dot_two,
        .struct_init_dot,
        .struct_init,
        .array_init_one,
        .array_init_dot_two,
        .array_init_dot,
        .array_init,
        .container_decl,
        .container_decl_two,
        .container_decl_arg,
        .tagged_union,
        .tagged_union_two,
        .tagged_union_enum_tag,
        .error_set_decl,
        => tree.lastToken(node),
        .switch_case, .switch_case_inline => tree.nodeMainToken(node),
        .fn_proto_simple, .fn_proto_multi, .fn_proto_one, .fn_proto => blk: {
            var buffer: [1]Ast.Node.Index = undefined;
            const proto = tree.fullFnProto(&buffer, node).?;
            break :blk matchingToken(tree, proto.lparen, .forward);
        },
        else => null,
    };
}

fn matchingToken(tree: *const Ast, start: Ast.TokenIndex, direction: enum { forward, backward }) Ast.TokenIndex {
    var depth: u32 = 0;
    var token = start;
    while (true) {
        switch (tree.tokenTag(token)) {
            .l_paren, .l_brace, .l_bracket => if (direction == .forward) {
                depth += 1;
            } else {
                depth -= 1;
            },
            .r_paren, .r_brace, .r_bracket => if (direction == .forward) {
                depth -= 1;
            } else {
                depth += 1;
            },
            else => {},
        }
        if (depth == 0) return token;
        token = if (direction == .forward) token + 1 else token - 1;
    }
}

fn tokenEnd(tree: *const Ast, token: Ast.TokenIndex) u32 {
    var tokenizer: std.zig.Tokenizer = .{ .buffer = tree.source, .index = tree.tokenStart(token) };
    return @intCast(tokenizer.next().loc.end);
}

fn lineStarts(arena: Allocator, source: []const u8) ![]const u32 {
    var starts: std.ArrayList(u32) = .empty;
    try starts.append(arena, 0);
    for (source, 0..) |byte, offset| {
        if (byte == '\n') try starts.append(arena, @intCast(offset + 1));
    }
    return starts.items;
}

/// The 0-based line that holds `offset`.
fn lineOf(starts: []const u32, offset: u32) u32 {
    var low: u32 = 0;
    var high: u32 = @intCast(starts.len);
    while (high - low > 1) {
        const middle = low + (high - low) / 2;
        if (starts[middle] <= offset) low = middle else high = middle;
    }
    return low;
}

fn lineLength(source: []const u8, starts: []const u32, line: u32) u32 {
    const end: u32 = if (line + 1 < starts.len) starts[line + 1] - 1 else @intCast(source.len);
    return end - starts[line];
}

fn printLongLines(out: *Io.Writer, path: []const u8, source: []const u8) !void {
    var lines = std.mem.splitScalar(u8, source, '\n');
    var number: u32 = 1;
    while (lines.next()) |line| : (number += 1) {
        if (line.len > line_length_max) try out.print("{s}:{d}: {d} bytes\n", .{ path, number, line.len });
    }
}
