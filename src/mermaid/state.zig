//! Parses the statements of a Mermaid state diagram.

const std = @import("std");
const Allocator = std.mem.Allocator;

const Role = @import("../protocol/content.zig").Role;
const graph = @import("graph.zig");
const Builder = graph.Builder;
const lex = @import("lex.zig");

/// Parses the statements that follow a `stateDiagram` header. Returns null
/// when the diagram is empty or exceeds a limit.
pub fn parse(arena: Allocator, lines: *lex.Lines) Allocator.Error!?graph.Graph {
    var builder: Builder = .{ .arena = arena };
    while (lines.next()) |line| {
        try parseStatement(&builder, std.mem.trimEnd(u8, line, "; \t"), lines);
        if (builder.overflowed) return null;
    }
    return builder.finish();
}

fn parseStatement(builder: *Builder, statement: []const u8, lines: *lex.Lines) Allocator.Error!void {
    if (statement.len == 0) return;
    if (std.mem.eql(u8, statement, "}")) return builder.closeGroup();
    if (std.mem.cutPrefix(u8, statement, "--")) |rest| {
        if (std.mem.trimStart(u8, rest, "-").len == 0) return builder.splitRegion();
    }
    if (lex.consumeKeyword(statement, "state")) |rest| return parseState(builder, lex.trimSpace(rest));
    if (lex.consumeKeyword(statement, "note")) |rest| return parseNote(builder, lex.trimSpace(rest), lines);
    if (try builder.commonStatement(statement)) return;
    for ([_][]const u8{ "hide", "scale", "accTitle", "accTitle:", "accDescr", "accDescr:" }) |keyword| {
        if (lex.consumeKeyword(statement, keyword) != null) return;
    }

    const source = takeName(statement) orelse return;
    if (std.mem.cutPrefix(u8, source.rest, "-->")) |rest| {
        const target = takeName(lex.trimSpace(rest)) orelse return;
        const from = (try ensureState(builder, source, .start)) orelse return;
        const to = (try ensureState(builder, target, .stop)) orelse return;
        return builder.addEdge(.{
            .source = .{ .node = from },
            .target = .{ .node = to },
            .label = try lex.unescapeSingleLine(builder.arena, afterColon(target.rest) orelse ""),
        });
    }
    const node = (try ensureState(builder, source, .start)) orelse return;
    if (afterColon(source.rest)) |text| try describe(builder, node, text);
}

const Name = struct {
    id: []const u8,
    class: ?[]const u8,
    /// The trimmed text after the name.
    rest: []const u8,
};

/// Splits a state name and its optional `:::class` from the start of `text`.
fn takeName(text: []const u8) ?Name {
    const end = nameEnd(text);
    if (end == 0) return null;
    const id = text[0..end];
    if (std.mem.cutPrefix(u8, text[end..], ":::")) |after| {
        const class = after[0..nameEnd(after)];
        return .{ .id = id, .class = class, .rest = lex.trimSpace(after[class.len..]) };
    }
    return .{ .id = id, .class = null, .rest = lex.trimSpace(text[end..]) };
}

fn nameEnd(text: []const u8) usize {
    const end = std.mem.findAny(u8, text, " \t:{<") orelse text.len;
    return std.mem.find(u8, text[0..end], "-->") orelse end;
}

fn afterColon(text: []const u8) ?[]const u8 {
    return lex.trimSpace(std.mem.cutPrefix(u8, text, ":") orelse return null);
}

/// Returns the state that `name` refers to. `[*]` refers to the start or the
/// final state of the open group, as `pseudo` selects.
fn ensureState(builder: *Builder, name: Name, pseudo: graph.Shape) Allocator.Error!?u16 {
    if (!std.mem.eql(u8, name.id, "[*]")) {
        return builder.ensureNode(.{ .id = name.id, .shape = .rounded, .class = name.class });
    }
    const scope: i32 = if (builder.currentGroup()) |group| group else -1;
    const id = try builder.arena.print("[*] {t} {d}", .{ pseudo, scope });
    return builder.ensureNode(.{ .id = id, .shape = pseudo, .class = name.class });
}

/// Adds a description to a state. The first one replaces its name.
fn describe(builder: *Builder, index: u16, text: []const u8) Allocator.Error!void {
    if (text.len == 0) return;
    const node = &builder.nodes.items[index];
    const added = try lex.splitLabelLines(builder.arena, text);
    const named = node.lines.len == 1 and std.mem.eql(u8, node.lines[0], node.id);
    node.lines = if (named) added else try std.mem.concat(builder.arena, []const u8, &.{ node.lines, added });
    node.lines = node.lines[0..@min(node.lines.len, lex.label_lines_max)];
}

/// Parses `state NAME`, `state "Text" as NAME`, `state NAME <<kind>>`, and the
/// composite form of each, which ends with `{`.
fn parseState(builder: *Builder, text: []const u8) Allocator.Error!void {
    var rest = text;
    var title: ?[]const u8 = null;
    if (std.mem.cutPrefix(u8, rest, "\"")) |quoted| {
        const close = std.mem.findScalar(u8, quoted, '"') orelse return;
        title = quoted[0..close];
        rest = lex.trimSpace(quoted[close + 1 ..]);
        rest = lex.trimSpace(lex.consumeKeyword(rest, "as") orelse return);
    }
    const name = takeName(rest) orelse return;
    if (std.mem.startsWith(u8, name.rest, "{")) {
        const label = if (title) |raw| try lex.unescapeSingleLine(builder.arena, raw) else name.id;
        try builder.openGroup(name.id, label);
        return;
    }
    const node = (try ensureState(builder, name, .start)) orelse return;
    if (title orelse afterColon(name.rest)) |raw| try describe(builder, node, raw);
    const kinds = [_]struct { []const u8, graph.Shape }{
        .{ "<<choice>>", .choice },
        .{ "<<fork>>", .bar },
        .{ "<<join>>", .bar },
    };
    for (kinds) |kind| {
        const tag, const shape = kind;
        if (std.mem.startsWith(u8, name.rest, tag)) builder.nodes.items[node].shape = shape;
    }
}

/// Parses `note right of NAME : text` and the form that ends with `end note`.
fn parseNote(builder: *Builder, text: []const u8, lines: *lex.Lines) Allocator.Error!void {
    const side = lex.consumeKeyword(text, "right of") orelse lex.consumeKeyword(text, "left of") orelse return;
    const name = takeName(lex.trimSpace(side)) orelse return;
    var body: []const []const u8 = &.{};
    if (afterColon(name.rest)) |inline_text| {
        body = try lex.splitLabelLines(builder.arena, inline_text);
    } else {
        var list: std.ArrayList([]const u8) = .empty;
        while (lines.next()) |line| {
            if (std.mem.eql(u8, line, "end note")) break;
            if (list.items.len < lex.label_lines_max) {
                try list.append(builder.arena, try lex.unescapeSingleLine(builder.arena, line));
            }
        }
        body = list.items;
    }
    if (body.len == 0) return;
    const state = (try ensureState(builder, name, .start)) orelse return;
    const id = try builder.arena.print("[note] {d}", .{builder.nodes.items.len});
    const note = (try builder.ensureNode(.{
        .id = id,
        .lines = body,
        .shape = .note,
        .class = "warning",
    })) orelse return;
    try builder.addEdge(.{
        .source = .{ .node = state },
        .target = .{ .node = note },
        .stroke = .dashed,
        .heads = .none,
    });
}

const testing = std.testing;

fn parseTest(arena: Allocator, source: []const u8) !graph.Graph {
    var lines: lex.Lines = .init(source);
    return (try parse(arena, &lines)) orelse error.TestUnexpectedResult;
}

test "a state diagram has transitions with labels and descriptions" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const parsed = try parseTest(arena.allocator(),
        \\[*] --> Idle
        \\Idle --> Running: start (user)
        \\Running --> Idle : stop
        \\Running --> [*]
        \\Idle : Waiting for work
        \\Idle : no jobs
        \\state "Runs a job" as Running
        \\classDef bad fill:red
        \\class Running bad
    );
    try testing.expectEqual(4, parsed.nodes.len);
    try testing.expectEqual(4, parsed.edges.len);
    try testing.expectEqual(graph.Shape.start, parsed.nodes[0].shape);
    try testing.expectEqual(graph.Shape.stop, parsed.nodes[3].shape);
    try testing.expectEqualDeep(&[_][]const u8{ "Waiting for work", "no jobs" }, parsed.nodes[1].lines);
    try testing.expectEqualDeep(&[_][]const u8{"Runs a job"}, parsed.nodes[2].lines);
    try testing.expectEqual(Role.removed, parsed.nodes[2].role);
    try testing.expectEqualStrings("start (user)", parsed.edges[1].label);
}

test "a composite state has its own start state and can be a transition target" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const parsed = try parseTest(arena.allocator(),
        \\[*] --> Active
        \\state "Doing things" as Active {
        \\  direction LR
        \\  [*] --> A
        \\  state Inner {
        \\    [*] --> B
        \\  }
        \\}
        \\Active --> Done
    );
    try testing.expectEqual(2, parsed.groups.len);
    try testing.expectEqualStrings("Doing things", parsed.groups[0].title);
    try testing.expectEqual(graph.Direction.left_right, parsed.groups[0].direction.?);
    try testing.expectEqual(0, parsed.groups[1].parent.?);
    try testing.expectEqual(graph.End{ .group = 0 }, parsed.edges[0].target);
    try testing.expectEqual(graph.End{ .group = 0 }, parsed.edges[3].source);
    var starts: usize = 0;
    for (parsed.nodes) |node| {
        if (node.shape == .start) starts += 1;
    }
    try testing.expectEqual(3, starts);
}

test "two dashes split a composite state into concurrent regions" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const parsed = try parseTest(arena.allocator(),
        \\state Active {
        \\  [*] --> NumLock
        \\  --
        \\  [*] --> CapsLock
        \\  --
        \\  [*] --> ScrollLock
        \\}
        \\Active --> Off
    );
    try testing.expectEqual(4, parsed.groups.len);
    for (parsed.groups[1..]) |region| {
        try testing.expectEqual(graph.Group.Kind.region, region.kind);
        try testing.expectEqual(0, region.parent.?);
    }
    try testing.expectEqual(1, parsed.nodes[1].group.?);
    try testing.expectEqual(2, parsed.nodes[3].group.?);
    try testing.expectEqual(3, parsed.nodes[5].group.?);
    try testing.expectEqual(null, parsed.nodes[6].group);
}

test "a state diagram has choices, forks, and notes" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const parsed = try parseTest(arena.allocator(),
        \\state check <<choice>>
        \\state split <<fork>>
        \\check --> split : ok
        \\note right of check : Compares the hash
        \\note left of split
        \\  First line
        \\  Second line
        \\end note
        \\split --> End
    );
    try testing.expectEqual(graph.Shape.choice, parsed.nodes[0].shape);
    try testing.expectEqual(graph.Shape.bar, parsed.nodes[1].shape);
    try testing.expectEqual(graph.Shape.note, parsed.nodes[2].shape);
    try testing.expectEqualStrings("Compares the hash", parsed.nodes[2].lines[0]);
    try testing.expectEqual(2, parsed.nodes[3].lines.len);
    try testing.expectEqual(graph.Heads.none, parsed.edges[1].heads);
    try testing.expectEqual(5, parsed.nodes.len);
}

test "a transition needs no spaces around its arrow" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const parsed = try parseTest(arena.allocator(),
        \\[*]-->my-state
        \\my-state:::bad-->B:go
    );
    try testing.expectEqual(3, parsed.nodes.len);
    try testing.expectEqual(2, parsed.edges.len);
    try testing.expectEqualStrings("my-state", parsed.nodes[1].id);
    try testing.expectEqualStrings("B", parsed.nodes[2].id);
    try testing.expectEqualStrings("go", parsed.edges[1].label);
}
