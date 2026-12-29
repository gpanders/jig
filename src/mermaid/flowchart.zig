//! Parses the statements of a Mermaid flowchart.

const std = @import("std");
const Allocator = std.mem.Allocator;

const Role = @import("../protocol/content.zig").Role;
const graph = @import("graph.zig");
const Builder = graph.Builder;
const lex = @import("lex.zig");

const ArrowMatch = struct {
    start: usize,
    end: usize,
    label: []const u8,
    stroke: graph.Stroke,
    heads: graph.Heads,
};

/// Parses the statements that follow a `flowchart` or `graph` header.
/// `header` is the text after that keyword. Returns null when the diagram is
/// empty, exceeds a limit, or has an unknown direction.
pub fn parse(arena: Allocator, header: []const u8, lines: *lex.Lines) Allocator.Error!?graph.Graph {
    var builder: Builder = .{ .arena = arena };
    const direction_end = std.mem.findScalar(u8, header, ';') orelse header.len;
    const direction = lex.trimSpace(header[0..direction_end]);
    if (direction.len > 0) builder.direction = graph.Direction.parse(direction) orelse return null;
    try parseLineStatements(&builder, header[direction_end..]);
    while (lines.next()) |line| {
        try parseLineStatements(&builder, line);
        if (builder.overflowed) return null;
    }
    return builder.finish();
}

fn parseLineStatements(builder: *Builder, line: []const u8) Allocator.Error!void {
    var start: usize = 0;
    var depth: usize = 0;
    var in_quote = false;

    for (line, 0..) |byte, i| {
        if (in_quote) {
            in_quote = byte != '"';
            continue;
        }
        if (byte == '"') {
            in_quote = true;
        } else if (byte == '[' or byte == '(' or byte == '{') {
            depth += 1;
        } else if ((byte == ']' or byte == ')' or byte == '}') and depth > 0) {
            depth -= 1;
        } else if (byte == ';' and depth == 0) {
            const stmt = lex.trimSpace(line[start..i]);
            if (stmt.len > 0) try parseStatement(builder, stmt);
            if (builder.overflowed) return;
            start = i + 1;
        }
    }
    const tail = lex.trimSpace(line[start..]);
    if (tail.len > 0) try parseStatement(builder, tail);
}

fn parseStatement(builder: *Builder, stmt: []const u8) Allocator.Error!void {
    if (std.mem.eql(u8, stmt, "end")) return builder.closeGroup();
    if (lex.consumeKeyword(stmt, "subgraph")) |rest| {
        const parsed = (try parseSubgraphHeader(builder.arena, lex.trimSpace(rest))) orelse return;
        return builder.openGroup(parsed.id, parsed.title);
    }
    if (try builder.commonStatement(stmt)) return;
    if (findArrow(stmt, 0) != null) return parseEdgeChain(builder, stmt);
    if (try parseNodeToken(builder.arena, stmt)) |token| {
        _ = try builder.ensureNode(token);
    }
}

const SubgraphHeader = struct {
    id: []const u8,
    title: []const u8,
};

fn parseSubgraphHeader(arena: Allocator, rest: []const u8) Allocator.Error!?SubgraphHeader {
    if (rest.len == 0) return null;
    if (rest[0] == '"' or rest[0] == '\'') {
        const unquoted = try lex.unescapeSingleLine(arena, rest);
        if (unquoted.len == 0) return null;
        return .{ .id = unquoted, .title = unquoted };
    }
    if (std.mem.findScalar(u8, rest, '[')) |open| {
        if (std.mem.findScalarLast(u8, rest, ']')) |close| {
            if (close > open) {
                const id = lex.trimSpace(rest[0..open]);
                const raw_title = lex.trimSpace(rest[open + 1 .. close]);
                const title = try lex.unescapeSingleLine(arena, raw_title);
                if (id.len > 0) return .{ .id = id, .title = if (title.len > 0) title else id };
            }
        }
    }
    return .{ .id = rest, .title = try lex.unescapeSingleLine(arena, rest) };
}

fn parseEdgeChain(builder: *Builder, stmt: []const u8) Allocator.Error!void {
    const maybe_arrow = findArrow(stmt, 0) orelse return;
    const segment = lex.trimSpace(stmt[0..maybe_arrow.start]);
    var cur_ids: [16]u16 = undefined;
    const cur_len = try parseNodeGroup(builder, segment, &cur_ids);
    if (builder.overflowed or cur_len == 0) return;
    try parseEdgeRest(builder, stmt, maybe_arrow, cur_ids[0..cur_len]);
}

fn parseEdgeRest(
    builder: *Builder,
    stmt: []const u8,
    first_arrow: ArrowMatch,
    first_sources: []const u16,
) Allocator.Error!void {
    var arrow = first_arrow;
    var src_buf: [16]u16 = undefined;
    var src_len: usize = first_sources.len;
    @memcpy(src_buf[0..src_len], first_sources);

    while (true) {
        const next_arrow = findArrow(stmt, arrow.end);
        const target_end = if (next_arrow) |na| na.start else stmt.len;
        const target_seg = lex.trimSpace(stmt[arrow.end..target_end]);
        var dst_buf: [16]u16 = undefined;
        const dst_len = try parseNodeGroup(builder, target_seg, &dst_buf);
        if (builder.overflowed) return;

        const clean_label = if (arrow.label.len > 0)
            try lex.unescapeSingleLine(builder.arena, arrow.label)
        else
            "";
        for (src_buf[0..src_len]) |src| {
            for (dst_buf[0..dst_len]) |dst| {
                try builder.addEdge(.{
                    .source = .{ .node = src },
                    .target = .{ .node = dst },
                    .label = clean_label,
                    .stroke = arrow.stroke,
                    .heads = arrow.heads,
                });
                if (builder.overflowed) return;
            }
        }

        const follow = next_arrow orelse break;
        src_len = dst_len;
        @memcpy(src_buf[0..src_len], dst_buf[0..dst_len]);
        arrow = follow;
    }
}

fn parseNodeGroup(
    builder: *Builder,
    segment: []const u8,
    out: *[16]u16,
) Allocator.Error!usize {
    var count: usize = 0;
    var start: usize = 0;
    var depth: usize = 0;
    var in_quote = false;

    for (segment, 0..) |byte, i| {
        if (in_quote) {
            in_quote = byte != '"';
            continue;
        }
        if (byte == '"') {
            in_quote = true;
        } else if (byte == '[' or byte == '(' or byte == '{') {
            depth += 1;
        } else if ((byte == ']' or byte == ')' or byte == '}') and depth > 0) {
            depth -= 1;
        } else if (byte == '&' and depth == 0) {
            if (try appendGroupPart(builder, segment[start..i], out, &count)) return count;
            start = i + 1;
        }
    }
    _ = try appendGroupPart(builder, segment[start..], out, &count);
    return count;
}

fn appendGroupPart(
    builder: *Builder,
    raw: []const u8,
    out: *[16]u16,
    count: *usize,
) Allocator.Error!bool {
    if (count.* >= out.len) {
        builder.overflowed = true;
        return true;
    }
    const part = lex.trimSpace(raw);
    if (part.len == 0) return false;
    const token = (try parseNodeToken(builder.arena, part)) orelse return false;
    const id = (try builder.ensureNode(token)) orelse return true;
    out[count.*] = id;
    count.* += 1;
    return false;
}

fn parseNodeToken(arena: Allocator, raw: []const u8) Allocator.Error!?Builder.NodeSpec {
    var token = lex.trimSpace(raw);
    if (token.len == 0) return null;

    var class: ?[]const u8 = null;
    if (findClassSuffix(token)) |idx| {
        class = lex.trimSpace(token[idx + 3 ..]);
        token = lex.trimSpace(token[0..idx]);
    }
    if (token.len == 0) return null;

    const id_end = scanIdEnd(token);
    if (id_end == 0) return null;
    const id = token[0..id_end];
    const rest = lex.trimSpace(token[id_end..]);
    if (rest.len == 0) {
        return .{ .id = id, .class = class };
    }

    const delimited = matchNodeShape(rest) orelse return null;
    const lines = try lex.splitLabelLines(arena, delimited.inner);
    return .{
        .id = id,
        .lines = lines,
        .shape = delimited.shape,
        .class = class,
    };
}

const ShapeMatch = struct {
    shape: graph.Shape,
    inner: []const u8,
};

fn matchNodeShape(rest: []const u8) ?ShapeMatch {
    const pairs = [_]struct { open: []const u8, close: []const u8, shape: graph.Shape }{
        .{ .open = "([", .close = "])", .shape = .stadium },
        .{ .open = "((", .close = "))", .shape = .circle },
        .{ .open = "[(", .close = ")]", .shape = .cylinder },
        .{ .open = "[[", .close = "]]", .shape = .subroutine },
        .{ .open = "[", .close = "]", .shape = .rect },
        .{ .open = "(", .close = ")", .shape = .rounded },
        .{ .open = "{", .close = "}", .shape = .diamond },
    };
    for (pairs) |pair| {
        if (rest.len >= pair.open.len + pair.close.len and
            std.mem.startsWith(u8, rest, pair.open) and
            std.mem.endsWith(u8, rest, pair.close))
        {
            return .{
                .shape = pair.shape,
                .inner = rest[pair.open.len .. rest.len - pair.close.len],
            };
        }
    }
    return null;
}

fn findArrow(stmt: []const u8, from: usize) ?ArrowMatch {
    var i = from;
    var depth: usize = 0;
    var in_quote = false;

    while (i < stmt.len) : (i += 1) {
        const byte = stmt[i];
        if (in_quote) {
            in_quote = byte != '"';
            continue;
        }
        if (byte == '"') {
            in_quote = true;
            continue;
        }
        if (byte == '[' or byte == '(' or byte == '{') {
            depth += 1;
            continue;
        }
        if ((byte == ']' or byte == ')' or byte == '}') and depth > 0) {
            depth -= 1;
            continue;
        }
        if (depth > 0) continue;

        if (matchArrowAt(stmt, i)) |matched| return matched;
    }
    return null;
}

fn matchArrowAt(stmt: []const u8, pos: usize) ?ArrowMatch {
    const both = stmt[pos] == '<';
    const line = matchLine(stmt, if (both) pos + 1 else pos) orelse return null;
    const close = if (line.complete) line else findLineClose(stmt, line) orelse return null;
    if (both and !close.head) return null;
    const pipe: PipeLabel = if (line.complete)
        matchPipeLabel(stmt, line.end)
    else
        .{ .label = lex.trimSpace(stmt[line.end..close.start]), .end = close.end };
    return .{
        .start = pos,
        .end = pipe.end,
        .label = pipe.label,
        .stroke = line.stroke,
        .heads = if (both) .both else if (close.head) .target else .none,
    };
}

const inline_label_bytes_max: usize = 512;

const Line = struct {
    start: usize,
    end: usize,
    stroke: graph.Stroke,
    head: bool,
    /// False for the first part of a line that has its label inside.
    complete: bool,
};

fn matchLine(stmt: []const u8, start: usize) ?Line {
    if (start >= stmt.len) return null;
    const byte = stmt[start];
    if (byte != '-' and byte != '=') return null;
    const length = runLength(stmt, start, byte);
    if (byte == '-' and length == 1) {
        const dots = runLength(stmt, start + 1, '.');
        if (dots == 0) return null;
        return matchDashedClose(stmt, start + 1) orelse
            .{ .start = start, .end = start + 1 + dots, .stroke = .dashed, .head = false, .complete = false };
    }
    if (length < 2) return null;
    const end = start + length;
    const head = end < stmt.len and stmt[end] == '>';
    return .{
        .start = start,
        .end = if (head) end + 1 else end,
        .stroke = if (byte == '=') .thick else .solid,
        .head = head,
        .complete = head or length > 2,
    };
}

/// Matches the part of a dashed line that starts at its dots.
fn matchDashedClose(stmt: []const u8, start: usize) ?Line {
    const dots = runLength(stmt, start, '.');
    if (dots == 0) return null;
    const dashes = runLength(stmt, start + dots, '-');
    if (dashes == 0) return null;
    const end = start + dots + dashes;
    const head = end < stmt.len and stmt[end] == '>';
    return .{
        .start = start,
        .end = if (head) end + 1 else end,
        .stroke = .dashed,
        .head = head,
        .complete = true,
    };
}

fn findLineClose(stmt: []const u8, open: Line) ?Line {
    for (open.end..@min(stmt.len, open.end + inline_label_bytes_max)) |at| {
        const line = switch (open.stroke) {
            .dashed => matchDashedClose(stmt, at),
            .solid, .thick => matchLine(stmt, at),
        } orelse continue;
        if (line.complete and line.stroke == open.stroke) return line;
    }
    return null;
}

fn runLength(text: []const u8, start: usize, byte: u8) usize {
    const end = std.mem.findNonePos(u8, text, @min(start, text.len), &.{byte}) orelse text.len;
    return end - @min(start, text.len);
}

const PipeLabel = struct {
    label: []const u8,
    end: usize,
};

fn matchPipeLabel(stmt: []const u8, start: usize) PipeLabel {
    var i = start;
    while (i < stmt.len and (stmt[i] == ' ' or stmt[i] == '\t')) : (i += 1) {}
    if (i >= stmt.len or stmt[i] != '|') return .{ .label = "", .end = start };
    const rest = stmt[i + 1 ..];
    const close = std.mem.findScalar(u8, rest, '|') orelse return .{ .label = "", .end = start };
    return .{
        .label = lex.trimSpace(rest[0..close]),
        .end = i + 1 + close + 1,
    };
}

fn findClassSuffix(token: []const u8) ?usize {
    var depth: usize = 0;
    var in_quote = false;
    var i: usize = 0;
    while (i < token.len) : (i += 1) {
        const byte = token[i];
        if (in_quote) {
            in_quote = byte != '"';
            continue;
        }
        if (byte == '"') {
            in_quote = true;
        } else if (byte == '[' or byte == '(' or byte == '{') {
            depth += 1;
        } else if ((byte == ']' or byte == ')' or byte == '}') and depth > 0) {
            depth -= 1;
        } else if (depth == 0 and std.mem.startsWith(u8, token[i..], ":::")) {
            return i;
        }
    }
    return null;
}

fn scanIdEnd(token: []const u8) usize {
    var i: usize = 0;
    while (i < token.len and isIdChar(token[i])) : (i += 1) {}
    return i;
}

fn isIdChar(byte: u8) bool {
    return std.ascii.isAlphanumeric(byte) or byte == '_' or byte == '-' or byte == '.';
}

const testing = std.testing;

fn parseTest(arena: Allocator, source: []const u8) !graph.Graph {
    var lines: lex.Lines = .init(source);
    const header = lines.next() orelse return error.TestUnexpectedResult;
    return (try parse(arena, header[lex.firstWord(header).len..], &lines)) orelse error.TestUnexpectedResult;
}

test "a flowchart has subgraphs, shapes, edges, roles, and links" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const parsed = try parseTest(arena.allocator(),
        \\flowchart TB
        \\  %% pipeline comment
        \\  subgraph workers["1. worker pool"]
        \\    primary["Job #1 (primary)"]:::accent
        \\    replicas("Job #2..N"):::accent
        \\    sched["JobScheduler<br/>Failed(Option&lt;E&gt;)"]:::warning
        \\    primary & replicas --> sched
        \\  end
        \\  subgraph storage["2. storage"]
        \\    direction LR
        \\    cache(["artifact cache"])
        \\  end
        \\  sched -->|TimedOut| cache
        \\  sched -.->|retry| cache
        \\  click sched "worker.zig:42"
        \\  class workers accent
    );
    try testing.expectEqual(graph.Direction.top_down, parsed.direction);
    try testing.expectEqual(2, parsed.groups.len);
    try testing.expectEqualStrings("1. worker pool", parsed.groups[0].title);
    try testing.expectEqual(Role.accent, parsed.groups[0].role);
    try testing.expectEqual(Role.muted, parsed.groups[1].role);
    try testing.expectEqual(graph.Direction.left_right, parsed.groups[1].direction.?);
    try testing.expectEqual(4, parsed.nodes.len);
    try testing.expectEqual(4, parsed.edges.len);

    try testing.expectEqual(Role.accent, parsed.nodes[0].role);
    try testing.expectEqual(graph.Shape.rounded, parsed.nodes[1].shape);
    try testing.expectEqual(Role.warning, parsed.nodes[2].role);
    try testing.expectEqual(2, parsed.nodes[2].lines.len);
    try testing.expectEqualStrings("Failed(Option<E>)", parsed.nodes[2].lines[1]);
    try testing.expectEqualStrings("worker.zig:42", parsed.nodes[2].link.?);
    try testing.expectEqual(0, parsed.nodes[2].group.?);
    try testing.expectEqual(1, parsed.nodes[3].group.?);
    try testing.expectEqual(graph.Shape.stadium, parsed.nodes[3].shape);

    try testing.expectEqualStrings("TimedOut", parsed.edges[2].label);
    try testing.expectEqual(graph.Stroke.solid, parsed.edges[2].stroke);
    try testing.expectEqualStrings("retry", parsed.edges[3].label);
    try testing.expectEqual(graph.Stroke.dashed, parsed.edges[3].stroke);
}

test "a subgraph title without quotes keeps all of its words" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const parsed = try parseTest(arena.allocator(),
        \\flowchart TB
        \\  subgraph Data Layer
        \\    cache
        \\  end
    );
    try testing.expectEqualStrings("Data Layer", parsed.groups[0].title);
}

test "a flowchart has chained edges, inline labels, classes, and front matter" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const parsed = try parseTest(arena.allocator(),
        \\---
        \\title: pipeline
        \\---
        \\graph LR
        \\  classDef ok fill:#98c379
        \\  A[Parse] -- tokens --> B{Valid?} ==> C([Run])
        \\  class C ok
        \\  A --- C
    );
    try testing.expectEqual(graph.Direction.left_right, parsed.direction);
    try testing.expectEqual(3, parsed.nodes.len);
    try testing.expectEqual(3, parsed.edges.len);
    try testing.expectEqualStrings("tokens", parsed.edges[0].label);
    try testing.expectEqual(graph.Shape.diamond, parsed.nodes[1].shape);
    try testing.expectEqual(graph.Stroke.thick, parsed.edges[1].stroke);
    try testing.expectEqual(graph.Heads.none, parsed.edges[2].heads);
    try testing.expectEqual(Role.added, parsed.nodes[2].role);
}

test "a class can be defined and assigned before or after its nodes" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const parsed = try parseTest(arena.allocator(),
        \\flowchart TB
        \\  class C late
        \\  A:::late --> B --> C
        \\  subgraph g[Group]
        \\    D
        \\  end
        \\  subgraph plain
        \\    E
        \\  end
        \\  D --> plain
        \\  class plain normal
        \\  class B,g late
        \\  classDef late fill:red
    );
    for (parsed.nodes[0..3]) |node| try testing.expectEqual(Role.removed, node.role);
    try testing.expectEqual(Role.normal, parsed.nodes[3].role);
    try testing.expectEqual(Role.removed, parsed.groups[0].role);
    try testing.expectEqual(Role.normal, parsed.groups[1].role);
}

test "an edge to a subgraph connects to the subgraph" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const parsed = try parseTest(arena.allocator(),
        \\flowchart TB
        \\  start --> pool
        \\  subgraph pool[Pool]
        \\    a --> b
        \\  end
    );
    try testing.expectEqual(3, parsed.nodes.len);
    try testing.expectEqual(graph.End{ .group = 0 }, parsed.edges[0].target);
    try testing.expectEqualStrings("Pool", parsed.groups[0].title);
}

test "an arrow needs no spaces around it and can be longer" {
    const cases = [_]struct { []const u8, graph.Stroke, graph.Heads, []const u8 }{
        .{ "my-node-->B", .solid, .target, "" },
        .{ "my-node---B", .solid, .none, "" },
        .{ "my-node<-->B", .solid, .both, "" },
        .{ "my-node ----> B", .solid, .target, "" },
        .{ "my-node-->|yes|B", .solid, .target, "yes" },
        .{ "my-node--no-->B", .solid, .target, "no" },
        .{ "my-node -- no --- B", .solid, .none, "no" },
        .{ "my-node-.->B", .dashed, .target, "" },
        .{ "my-node-..-B", .dashed, .none, "" },
        .{ "my-node -. v1.2 .-> B", .dashed, .target, "v1.2" },
        .{ "my-node==>B", .thick, .target, "" },
        .{ "my-node == go ==> B", .thick, .target, "go" },
    };
    for (cases) |case| {
        const statement, const stroke, const heads, const label = case;
        errdefer std.debug.print("statement: {s}\n", .{statement});
        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        const source = try arena.allocator().print("graph TD;{s};B-->C", .{statement});
        const parsed = try parseTest(arena.allocator(), source);
        try testing.expectEqual(3, parsed.nodes.len);
        try testing.expectEqualStrings("my-node", parsed.nodes[0].id);
        try testing.expectEqualStrings("B", parsed.nodes[1].id);
        try testing.expectEqual(2, parsed.edges.len);
        try testing.expectEqual(stroke, parsed.edges[0].stroke);
        try testing.expectEqual(heads, parsed.edges[0].heads);
        try testing.expectEqualStrings(label, parsed.edges[0].label);
    }
}

test "an apostrophe in a label does not hide the statements after it" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const parsed = try parseTest(arena.allocator(),
        \\flowchart LR
        \\  A[it's] -->|don't| B %% it's a comment; X
        \\  B:::accent & C[user's] --> D; D --> E
    );
    try testing.expectEqual(5, parsed.nodes.len);
    try testing.expectEqual(4, parsed.edges.len);
    try testing.expectEqualStrings("it's", parsed.nodes[0].lines[0]);
    try testing.expectEqualStrings("don't", parsed.edges[0].label);
}

test "a statement with too many joined nodes has no result" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const nodes = "A & B & C & D & E & F & G & H & I & J & K & L & M & N & O & P";
    _ = try parseTest(arena.allocator(), "flowchart LR\n" ++ nodes ++ " --> Z");
    const result = parseTest(arena.allocator(), "flowchart LR\n" ++ nodes ++ " & Q --> Z");
    try testing.expectError(error.TestUnexpectedResult, result);
}
