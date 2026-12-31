//! Parses the statements of a Mermaid flowchart.

const std = @import("std");
const Allocator = std.mem.Allocator;

const Role = @import("../protocol/content.zig").Role;
const Head = @import("drawing.zig").Head;
const graph = @import("graph.zig");
const Builder = graph.Builder;
const lex = @import("lex.zig");

const ArrowMatch = struct {
    start: usize,
    end: usize,
    label: []const u8,
    stroke: graph.Stroke,
    start_head: Head,
    end_head: Head,
    /// False for a link that connects nodes without a line.
    visible: bool = true,
};

/// Parses the statements that follow a `flowchart` or `graph` header.
/// `header` is the text after that keyword. Returns null when the diagram is
/// empty, exceeds a limit, has an unknown direction, or has a statement that is
/// not understood. When `partial` is true, the last line may be incomplete.
pub fn parse(arena: Allocator, header: []const u8, lines: *lex.Lines, partial: bool) Allocator.Error!?graph.Graph {
    var builder: Builder = .{ .arena = arena };
    const direction_end = std.mem.findScalar(u8, header, ';') orelse header.len;
    const direction = lex.trimSpace(header[0..direction_end]);
    if (direction.len > 0) builder.direction = graph.Direction.parse(direction) orelse return null;
    try parseLineStatements(&builder, header[direction_end..]);
    while (lines.nextOpen()) |line| {
        if (builder.unknown) return null;
        try parseLineStatements(&builder, line);
        if (builder.overflowed) return null;
    }
    if (builder.unknown and !partial) return null;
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
        const parsed = (try parseSubgraphHeader(builder.arena, lex.trimSpace(rest))) orelse {
            builder.unknown = true;
            return;
        };
        return builder.openGroup(parsed.id, parsed.title);
    }
    if (try builder.commonStatement(stmt)) return;
    if (lex.isAccessibility(stmt)) return;
    if (findArrow(stmt, 0) != null) return parseEdgeChain(builder, stmt);
    if (try parseNodeToken(builder.arena, stmt)) |token| {
        if (!token.attributes.edge) _ = try addNode(builder, token);
    } else {
        builder.unknown = true;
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
    const segment = withoutEdgeId(stmt[0..maybe_arrow.start]);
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
        const target_seg = withoutEdgeId(stmt[arrow.end..target_end]);
        var dst_buf: [16]u16 = undefined;
        const dst_len = try parseNodeGroup(builder, target_seg, &dst_buf);
        if (builder.overflowed) return;

        const clean_label = if (arrow.label.len > 0)
            try lex.unescapeSingleLine(builder.arena, arrow.label)
        else
            "";
        if (!arrow.visible) builder.skipLinks(@intCast(src_len * dst_len));
        if (arrow.visible) for (src_buf[0..src_len]) |src| {
            for (dst_buf[0..dst_len]) |dst| {
                try builder.addEdge(.{
                    .source = .{ .node = src },
                    .target = .{ .node = dst },
                    .label = clean_label,
                    .stroke = arrow.stroke,
                    .start = arrow.start_head,
                    .end = arrow.end_head,
                });
                if (builder.overflowed) return;
            }
        };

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
    const token = (try parseNodeToken(builder.arena, part)) orelse {
        builder.unknown = true;
        return false;
    };
    const id = (try addNode(builder, token)) orelse return true;
    out[count.*] = id;
    count.* += 1;
    return false;
}

/// Returns the text before an arrow without the ID of the edge, such as `e1@`.
fn withoutEdgeId(text: []const u8) []const u8 {
    const segment = lex.trimSpace(text);
    if (!std.mem.endsWith(u8, segment, "@")) return segment;
    var end = segment.len - 1;
    while (end > 0 and isIdChar(segment[end - 1])) end -= 1;
    return lex.trimSpace(segment[0..end]);
}

const Token = struct {
    node: Builder.NodeSpec,
    attributes: Attributes = .{},
};

fn addNode(builder: *Builder, token: Token) Allocator.Error!?u16 {
    const index = (try builder.ensureNode(token.node)) orelse return null;
    const node = &builder.nodes.items[index];
    if (token.attributes.lines) |lines| node.lines = lines;
    if (token.attributes.shape) |shape| node.shape = shape;
    return index;
}

/// The attributes between `@{` and `}` after an ID.
const Attributes = struct {
    shape: ?graph.Shape = null,
    lines: ?[]const []const u8 = null,
    /// True when the ID is the ID of an edge.
    edge: bool = false,

    const Key = enum { shape, label, icon, img, form, pos, w, h, constraint, view, animate, animation, step, curve };

    /// Returns null when `text` has a key or a shape that is not known.
    fn parse(arena: Allocator, text: []const u8) Allocator.Error!?Attributes {
        var attributes: Attributes = .{};
        var start: usize = 0;
        while (start < text.len) {
            var in_quote = false;
            const end = for (text[start..], start..) |byte, i| {
                if (byte == '"') in_quote = !in_quote;
                if (!in_quote and (byte == ',' or byte == '\n')) break i;
            } else text.len;
            const entry = lex.trimSpace(lex.stripComment(text[start..end]));
            start = end + 1;
            if (entry.len == 0) continue;
            const colon = std.mem.findScalar(u8, entry, ':') orelse return null;
            const value = lex.trimSpace(entry[colon + 1 ..]);
            switch (std.meta.stringToEnum(Key, lex.trimSpace(entry[0..colon])) orelse return null) {
                .shape => attributes.shape = shapes.get(std.mem.trim(u8, value, "\"'")) orelse return null,
                .label => attributes.lines = try lex.splitLabelLines(arena, value),
                .animate, .animation, .step, .curve => attributes.edge = true,
                .icon, .img, .form, .pos, .w, .h, .constraint, .view => {},
            }
        }
        return attributes;
    }
};

/// The names of shapes in attributes. A shape that Jig does not draw maps to
/// the closest one.
const shapes: std.StaticStringMap(graph.Shape) = names: {
    @setEvalBranchQuota(20_000);
    const groups = [_]struct { graph.Shape, []const u8 }{
        .{ .rounded, "rounded event" },
        .{ .stadium, "stadium pill terminal" },
        .{ .diamond, "diam decision diamond question" },
        .{ .circle, "circle circ dbl-circ double-circle cross-circ crossed-circle summary" },
        .{ .start, "sm-circ small-circle start f-circ filled-circle junction" },
        .{ .stop, "fr-circ framed-circle stop" },
        .{ .bar, "fork join" },
        .{ .subroutine, "fr-rect framed-rectangle subproc subprocess subroutine" },
        .{ .cylinder, "cyl cylinder database db h-cyl das horizontal-cylinder lin-cyl disk lined-cylinder " ++
            "datastore data-store bucket" },
        .{ .rect, "rect proc process rectangle text notch-rect card notched-rectangle hourglass collate " ++
            "bolt com-link lightning-bolt brace brace-l comment brace-r braces lean-r in-out lean-right " ++
            "lean-l lean-left out-in delay half-rounded-rectangle curv-trap curved-trapezoid display " ++
            "div-rect div-proc divided-process divided-rectangle doc document docs documents st-doc " ++
            "stacked-document tri extract triangle win-pane internal-storage window-pane lin-doc " ++
            "lined-document lin-rect lin-proc lined-process lined-rectangle shaded-process notch-pent " ++
            "loop-limit notched-pentagon flip-tri flipped-triangle manual-file sl-rect manual-input " ++
            "sloped-rectangle trap-t inv-trapezoid manual trapezoid-top st-rect processes procs " ++
            "stacked-rectangle odd flag paper-tape hex hexagon prepare trap-b priority trapezoid " ++
            "trapezoid-bottom bow-rect bow-tie-rectangle stored-data tag-doc tagged-document tag-rect " ++
            "tag-proc tagged-process tagged-rectangle bang browser cloud console folder directory person" },
    };
    var entries: []const struct { []const u8, graph.Shape } = &.{};
    for (groups) |group| {
        var names = std.mem.tokenizeScalar(u8, group[1], ' ');
        while (names.next()) |name| entries = entries ++ .{.{ name, group[0] }};
    }
    break :names .initComptime(entries);
};

fn parseNodeToken(arena: Allocator, raw: []const u8) Allocator.Error!?Token {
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
        return .{ .node = .{ .id = id, .class = class } };
    }
    if (std.mem.startsWith(u8, rest, "@{") and rest[rest.len - 1] == '}') {
        const attributes = (try Attributes.parse(arena, rest[2 .. rest.len - 1])) orelse return null;
        return .{ .node = .{ .id = id, .class = class }, .attributes = attributes };
    }

    const delimited = matchNodeShape(rest) orelse return null;
    const lines = try lex.splitLabelLines(arena, delimited.inner);
    return .{ .node = .{ .id = id, .lines = lines, .shape = delimited.shape, .class = class } };
}

const ShapeMatch = struct {
    shape: graph.Shape,
    inner: []const u8,
};

fn matchNodeShape(rest: []const u8) ?ShapeMatch {
    const pairs = [_]struct { open: []const u8, close: []const u8, shape: graph.Shape }{
        .{ .open = "(((", .close = ")))", .shape = .circle },
        .{ .open = "([", .close = "])", .shape = .stadium },
        .{ .open = "((", .close = "))", .shape = .circle },
        .{ .open = "[(", .close = ")]", .shape = .cylinder },
        .{ .open = "[[", .close = "]]", .shape = .subroutine },
        .{ .open = "[/", .close = "/]", .shape = .rect },
        .{ .open = "[/", .close = "\\]", .shape = .rect },
        .{ .open = "[\\", .close = "\\]", .shape = .rect },
        .{ .open = "[\\", .close = "/]", .shape = .rect },
        .{ .open = "{{", .close = "}}", .shape = .rect },
        .{ .open = ">", .close = "]", .shape = .rect },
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

        if (matchArrowAt(stmt, from, i)) |matched| return matched;
    }
    return null;
}

fn matchArrowAt(stmt: []const u8, from: usize, pos: usize) ?ArrowMatch {
    const tildes = runLength(stmt, pos, '~');
    if (tildes >= 3) return .{
        .start = pos,
        .end = pos + tildes,
        .label = "",
        .stroke = .solid,
        .start_head = .none,
        .end_head = .none,
        .visible = false,
    };
    const start_head = startHead(stmt[from..pos], stmt[pos]);
    const line = matchLine(stmt, if (start_head == .none) pos else pos + 1) orelse return null;
    const close = if (line.complete) line else findLineClose(stmt, line) orelse return null;
    if (start_head != .none and close.head != start_head) return null;
    const pipe: PipeLabel = if (line.complete)
        matchPipeLabel(stmt, line.end)
    else
        .{ .label = lex.trimSpace(stmt[line.end..close.start]), .end = close.end };
    return .{
        .start = pos,
        .end = pipe.end,
        .label = pipe.label,
        .stroke = line.stroke,
        .start_head = start_head,
        .end_head = close.head,
    };
}

/// Returns the head that `byte` draws at the start of a line. An `o` or an `x`
/// is a head only after a node that ends before it, because it can also be an ID.
fn startHead(before: []const u8, byte: u8) Head {
    if (byte == '<') return .arrow;
    const node = lex.trimSpace(before);
    if (node.len == 0 or node[node.len - 1] == '&') return .none;
    if (std.mem.findScalar(u8, " \t@])}", before[before.len - 1]) == null) return .none;
    return switch (byte) {
        'o' => .circle,
        'x' => .cross,
        else => .none,
    };
}

/// Returns the head at `at`, at the end of a line. An `o` or an `x` is a head
/// only when no ID or label continues after it.
fn endHead(stmt: []const u8, at: usize) Head {
    if (at >= stmt.len) return .none;
    if (stmt[at] == '>') return .arrow;
    if (at + 1 < stmt.len and std.mem.findScalar(u8, " \t|", stmt[at + 1]) == null) return .none;
    return switch (stmt[at]) {
        'o' => .circle,
        'x' => .cross,
        else => .none,
    };
}

const inline_label_bytes_max: usize = 512;

const Line = struct {
    start: usize,
    end: usize,
    stroke: graph.Stroke,
    head: Head,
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
            .{ .start = start, .end = start + 1 + dots, .stroke = .dashed, .head = .none, .complete = false };
    }
    if (length < 2) return null;
    const end = start + length;
    const head = endHead(stmt, end);
    return .{
        .start = start,
        .end = if (head == .none) end else end + 1,
        .stroke = if (byte == '=') .thick else .solid,
        .head = head,
        .complete = head != .none or length > 2,
    };
}

/// Matches the part of a dashed line that starts at its dots.
fn matchDashedClose(stmt: []const u8, start: usize) ?Line {
    const dots = runLength(stmt, start, '.');
    if (dots == 0) return null;
    const dashes = runLength(stmt, start + dots, '-');
    if (dashes == 0) return null;
    const end = start + dots + dashes;
    const head = endHead(stmt, end);
    return .{
        .start = start,
        .end = if (head == .none) end else end + 1,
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
    return std.ascii.isAlphanumeric(byte) or byte == '_' or byte == '-' or byte == '.' or byte >= 0x80;
}

const testing = std.testing;

fn parseTest(arena: Allocator, source: []const u8) !graph.Graph {
    var lines: lex.Lines = .init(source);
    const header = lines.next() orelse return error.TestUnexpectedResult;
    return (try parse(arena, header[lex.firstWord(header).len..], &lines, false)) orelse error.TestUnexpectedResult;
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
    try testing.expectEqual(Head.none, parsed.edges[2].end);
    try testing.expectEqual(.{ 0x98, 0xc3, 0x79 }, parsed.nodes[2].style.fill);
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
    for (parsed.nodes[0..3]) |node| try testing.expectEqual(.{ 255, 0, 0 }, node.style.fill);
    try testing.expectEqual(null, parsed.nodes[3].style.fill);
    try testing.expectEqual(.{ 255, 0, 0 }, parsed.groups[0].style.fill);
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
    const cases = [_]struct { []const u8, graph.Stroke, Head, Head, []const u8 }{
        .{ "my-node-->B", .solid, .none, .arrow, "" },
        .{ "my-node---B", .solid, .none, .none, "" },
        .{ "my-node<-->B", .solid, .arrow, .arrow, "" },
        .{ "my-node ----> B", .solid, .none, .arrow, "" },
        .{ "my-node-->|yes|B", .solid, .none, .arrow, "yes" },
        .{ "my-node--no-->B", .solid, .none, .arrow, "no" },
        .{ "my-node -- no --- B", .solid, .none, .none, "no" },
        .{ "my-node-.->B", .dashed, .none, .arrow, "" },
        .{ "my-node-..-B", .dashed, .none, .none, "" },
        .{ "my-node -. v1.2 .-> B", .dashed, .none, .arrow, "v1.2" },
        .{ "my-node==>B", .thick, .none, .arrow, "" },
        .{ "my-node == go ==> B", .thick, .none, .arrow, "go" },
        .{ "my-node --o B", .solid, .none, .circle, "" },
        .{ "my-node --x B", .solid, .none, .cross, "" },
        .{ "my-node -- no --x B", .solid, .none, .cross, "no" },
        .{ "my-node --x|no| B", .solid, .none, .cross, "no" },
        .{ "my-node -.-o B", .dashed, .none, .circle, "" },
        .{ "my-node ==x B", .thick, .none, .cross, "" },
        .{ "my-node o--o B", .solid, .circle, .circle, "" },
        .{ "my-node x-- no --x B", .solid, .cross, .cross, "no" },
    };
    for (cases) |case| {
        const statement, const stroke, const start, const end, const label = case;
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
        try testing.expectEqual(start, parsed.edges[0].start);
        try testing.expectEqual(end, parsed.edges[0].end);
        try testing.expectEqualStrings(label, parsed.edges[0].label);
    }
}

test "a flowchart has slanted, hexagonal, and flag shapes and IDs in any script" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const parsed = try parseTest(arena.allocator(),
        \\flowchart LR
        \\  A[/In/] --> B[\Out\] --> C[/Up\] --> D[\Down/]
        \\  D --> E{{Hex}} --> F(((End))) --> G>Flag]
        \\  节点 --> é[/usr/bin]
    );
    const labels = [_][]const u8{ "In", "Out", "Up", "Down", "Hex", "End", "Flag", "节点", "/usr/bin" };
    try testing.expectEqual(labels.len, parsed.nodes.len);
    for (labels, parsed.nodes) |label, node| try testing.expectEqualStrings(label, node.lines[0]);
    try testing.expectEqual(graph.Shape.circle, parsed.nodes[5].shape);
    try testing.expectEqual(7, parsed.edges.len);
}

test "a flowchart with a statement that is not understood has no result" {
    const statements = [_][]const u8{
        "A@{ shape: unknown }", "A@{ size: 3 }", "A@{ shape: cyl", "A some text", "A --> B[open", "A[\"open",
        "A -->|yes B",          "A & --> B",     "subgraph",       "A <--o B",    "A --> ",       "--> B",
    };
    for (statements) |statement| {
        errdefer std.debug.print("statement: {s}\n", .{statement});
        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        const source = try arena.allocator().print("graph TD\nX --> Y\n{s}\nY --> Z", .{statement});
        try testing.expectError(error.TestUnexpectedResult, parseTest(arena.allocator(), source));
    }
}

test "a quoted label can contain line ends" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const parsed = try parseTest(arena.allocator(),
        \\flowchart LR
        \\  A["one
        \\  two; 50%% off"] --> B["`three
        \\  four`"] %% a "comment
        \\  B --> C[`code`]
    );
    try testing.expectEqual(3, parsed.nodes.len);
    try testing.expectEqual(2, parsed.edges.len);
    try testing.expectEqualDeep(&[_][]const u8{ "one", "two; 50%% off" }, parsed.nodes[0].lines);
    try testing.expectEqualDeep(&[_][]const u8{ "three", "four" }, parsed.nodes[1].lines);
    try testing.expectEqualStrings("`code`", parsed.nodes[2].lines[0]);
}

test "a node has the shape and the label of its attributes" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const parsed = try parseTest(arena.allocator(),
        \\flowchart LR
        \\  A@{ shape: cyl, label: "a, b: {c}" } --> B@{ shape: decision }
        \\  C([Three]) --> D@{
        \\    shape: doc
        \\    label: Four
        \\  }
        \\  C@{ label: "New" }
        \\  B@{ shape: "stadium" }
        \\  E@{ icon: "fa:user", form: "square", pos: "t", h: 60 }
    );
    const nodes = [_]struct { []const u8, graph.Shape }{
        .{ "a, b: {c}", .cylinder }, .{ "B", .stadium }, .{ "New", .stadium }, .{ "Four", .rect }, .{ "E", .rect },
    };
    try testing.expectEqual(nodes.len, parsed.nodes.len);
    for (nodes, parsed.nodes) |expected, node| {
        try testing.expectEqualStrings(expected[0], node.lines[0]);
        try testing.expectEqual(expected[1], node.shape);
    }
    try testing.expectEqual(2, parsed.edges.len);
}

test "an edge can have an ID with attributes" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const parsed = try parseTest(arena.allocator(),
        \\flowchart LR
        \\  A e1@--> B e2@o--o C
        \\  e1@{ animate: true }
        \\  e2@{ animation: fast, step: 2 }
    );
    try testing.expectEqual(3, parsed.nodes.len);
    try testing.expectEqual(2, parsed.edges.len);
    try testing.expectEqualStrings("B", parsed.nodes[1].id);
    try testing.expectEqual(Head.circle, parsed.edges[1].start);
}

test "an edge can start directly after a shape" {
    const statements = [_][]const u8{
        "A@{ shape: cyl }e1@o--o B", "A[\"x y\"]e1@o--o B", "A@{ shape: cyl }o--o B", "A[x]o--o B", "A(x)o--o B",
    };
    for (statements) |statement| {
        errdefer std.debug.print("statement: {s}\n", .{statement});
        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        const parsed = try parseTest(arena.allocator(), try arena.allocator().print("flowchart LR\n{s}", .{statement}));
        try testing.expectEqual(2, parsed.nodes.len);
        try testing.expectEqualStrings("A", parsed.nodes[0].id);
        try testing.expectEqual(1, parsed.edges.len);
        try testing.expectEqual(Head.circle, parsed.edges[0].start);
    }
}

test "an invisible link adds its nodes without an edge" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const parsed = try parseTest(arena.allocator(), "flowchart LR\nA --> B ~~~ C[Three]\nC --> D");
    try testing.expectEqual(4, parsed.nodes.len);
    try testing.expectEqualStrings("Three", parsed.nodes[2].lines[0]);
    try testing.expectEqual(2, parsed.edges.len);
}

test "a flowchart ignores styling and accessibility statements" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const parsed = try parseTest(arena.allocator(),
        \\flowchart LR
        \\  accTitle: A 5" title
        \\  accDescr: A description of @{
        \\  A --> B
        \\  style A fill:red
        \\  linkStyle 0 stroke:red
    );
    try testing.expectEqual(2, parsed.nodes.len);
    try testing.expectEqual(1, parsed.edges.len);
}

test "only the last line of a partial flowchart may be incomplete" {
    const cases = [_]struct { []const u8, bool }{
        .{ "flowchart LR\nA --> B\nB --> C[op", true },
        .{ "flowchart LR\nA --> B\nB -->", true },
        .{ "flowchart LR\nA --> B\nB --> C[\"one\ntwo", true },
        .{ "flowchart LR\nA --> B\nC@{ shape: cyl,\nlabel:", true },
        .{ "flowchart LR\nA --> B\nB --> C[op\nC --> D", false },
    };
    for (cases) |case| {
        const source, const drawn = case;
        errdefer std.debug.print("source: {s}\n", .{source});
        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        for ([_]bool{ true, false }) |partial| {
            var lines: lex.Lines = .init(source);
            const header = lines.next().?;
            const parsed = try parse(arena.allocator(), header["flowchart".len..], &lines, partial);
            try testing.expectEqual(partial and drawn, parsed != null);
        }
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
