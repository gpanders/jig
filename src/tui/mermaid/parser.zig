//! Bounded Mermaid flowchart parser producing a flat arena-owned graph.

const std = @import("std");
const Allocator = std.mem.Allocator;

const Role = @import("../../protocol/content.zig").Role;

pub const input_bytes_max: u32 = 64 * 1024;
pub const node_count_max: u16 = 128;
pub const edge_count_max: u16 = 256;
pub const group_count_max: u16 = 32;
pub const group_depth_max: u8 = 4;
pub const node_lines_max: u8 = 8;

/// Primary layout axis declared on the `flowchart` or `graph` header.
pub const Direction = enum {
    top_down,
    left_right,
};

/// Visual box geometry inferred from Mermaid node delimiters.
pub const Shape = enum {
    rect,
    rounded,
    stadium,
    diamond,
    circle,
    cylinder,
    subroutine,
};

/// Stroke style of a connecting edge.
pub const EdgeStyle = enum {
    solid,
    dashed,
    thick,
};

/// One node in a parsed Mermaid flowchart.
pub const Node = struct {
    id: []const u8,
    lines: []const []const u8,
    shape: Shape = .rect,
    role: Role = .normal,
    group: ?u16 = null,
    link: ?[]const u8 = null,
};

/// One directed connection between two nodes.
pub const Edge = struct {
    source: u16,
    target: u16,
    label: []const u8 = "",
    style: EdgeStyle = .solid,
    bidirectional: bool = false,
};

/// A `subgraph` container grouping a set of nodes.
pub const Group = struct {
    id: []const u8,
    title: []const u8,
    parent: ?u16 = null,
    role: Role = .accent,
};

/// Arena-allocated flowchart graph.
pub const Graph = struct {
    direction: Direction = .top_down,
    nodes: []const Node = &.{},
    edges: []const Edge = &.{},
    groups: []const Group = &.{},
};

const ClassRole = struct {
    name: []const u8,
    role: Role,
};

const Builder = struct {
    arena: Allocator,
    direction: Direction = .top_down,
    nodes: std.ArrayList(Node) = .empty,
    edges: std.ArrayList(Edge) = .empty,
    groups: std.ArrayList(Group) = .empty,
    classes: std.ArrayList(ClassRole) = .empty,
    group_stack: [group_depth_max]u16 = @splat(0),
    group_depth: u8 = 0,
    overflowed: bool = false,

    fn currentGroup(self: *const Builder) ?u16 {
        if (self.group_depth == 0) return null;
        return self.group_stack[self.group_depth - 1];
    }

    fn findNode(self: *const Builder, id: []const u8) ?u16 {
        for (self.nodes.items, 0..) |node, i| {
            if (std.mem.eql(u8, node.id, id)) return @intCast(i);
        }
        return null;
    }

    fn findGroup(self: *const Builder, id: []const u8) ?u16 {
        for (self.groups.items, 0..) |group, i| {
            if (std.mem.eql(u8, group.id, id)) return @intCast(i);
        }
        return null;
    }

    fn resolveRole(self: *const Builder, name: []const u8) ?Role {
        if (roleFromName(name)) |builtin_role| return builtin_role;
        for (self.classes.items) |entry| {
            if (std.mem.eql(u8, entry.name, name)) return entry.role;
        }
        return null;
    }

    fn ensureNode(
        self: *Builder,
        spec: NodeToken,
    ) Allocator.Error!?u16 {
        if (self.findNode(spec.id)) |index| {
            var node = &self.nodes.items[index];
            if (spec.lines) |lines| {
                node.lines = lines;
                node.shape = spec.shape;
            }
            if (spec.role_name) |rname| {
                if (self.resolveRole(rname)) |role| node.role = role;
            }
            if (node.group == null) node.group = self.currentGroup();
            return index;
        }
        if (self.nodes.items.len >= node_count_max) {
            self.overflowed = true;
            return null;
        }
        const default_lines = try self.arena.dupe([]const u8, &.{spec.id});
        const role: Role = if (spec.role_name) |rname| self.resolveRole(rname) orelse .normal else .normal;
        const index: u16 = @intCast(self.nodes.items.len);
        try self.nodes.append(self.arena, .{
            .id = spec.id,
            .lines = spec.lines orelse default_lines,
            .shape = spec.shape,
            .role = role,
            .group = self.currentGroup(),
        });
        return index;
    }

    fn addEdge(self: *Builder, edge: Edge) Allocator.Error!void {
        if (self.edges.items.len >= edge_count_max) {
            self.overflowed = true;
            return;
        }
        try self.edges.append(self.arena, edge);
    }
};

const NodeToken = struct {
    id: []const u8,
    lines: ?[]const []const u8 = null,
    shape: Shape = .rect,
    role_name: ?[]const u8 = null,
};

const ArrowMatch = struct {
    start: usize,
    end: usize,
    label: []const u8,
    style: EdgeStyle,
    bidirectional: bool,
};

/// Parses a Mermaid `flowchart` or `graph` diagram into an arena-owned `Graph`.
/// Returns null when the input is empty, exceeds bounds, or is not a supported
/// flowchart diagram.
pub fn parse(arena: Allocator, source: []const u8) Allocator.Error!?Graph {
    if (source.len == 0 or source.len > input_bytes_max) return null;
    var builder: Builder = .{ .arena = arena };
    var lines = std.mem.splitScalar(u8, source, '\n');
    var saw_header = false;
    var in_frontmatter = false;
    var line_index: usize = 0;

    while (lines.next()) |raw_line| : (line_index += 1) {
        const line = trimSpace(stripComment(raw_line));
        if (line_index == 0 and std.mem.eql(u8, line, "---")) {
            in_frontmatter = true;
            continue;
        }
        if (in_frontmatter) {
            if (std.mem.eql(u8, line, "---")) in_frontmatter = false;
            continue;
        }
        if (line.len == 0) continue;

        if (!saw_header) {
            const dir = parseHeader(line) orelse return null;
            builder.direction = dir;
            saw_header = true;
            continue;
        }

        try parseLineStatements(&builder, line);
        if (builder.overflowed) return null;
    }

    if (!saw_header or builder.nodes.items.len == 0) return null;
    return .{
        .direction = builder.direction,
        .nodes = builder.nodes.items,
        .edges = builder.edges.items,
        .groups = builder.groups.items,
    };
}

fn parseLineStatements(builder: *Builder, line: []const u8) Allocator.Error!void {
    var start: usize = 0;
    var depth: usize = 0;
    var in_quote: u8 = 0;

    for (line, 0..) |byte, i| {
        if (in_quote != 0) {
            if (byte == in_quote) in_quote = 0;
            continue;
        }
        if (byte == '"' or byte == '\'') {
            in_quote = byte;
        } else if (byte == '[' or byte == '(' or byte == '{') {
            depth += 1;
        } else if ((byte == ']' or byte == ')' or byte == '}') and depth > 0) {
            depth -= 1;
        } else if (byte == ';' and depth == 0) {
            const stmt = trimSpace(line[start..i]);
            if (stmt.len > 0) try parseStatement(builder, stmt);
            if (builder.overflowed) return;
            start = i + 1;
        }
    }
    const tail = trimSpace(line[start..]);
    if (tail.len > 0) try parseStatement(builder, tail);
}

fn parseHeader(line: []const u8) ?Direction {
    var rest: []const u8 = undefined;
    if (consumeKeyword(line, "flowchart")) |after| {
        rest = after;
    } else if (consumeKeyword(line, "graph")) |after| {
        rest = after;
    } else {
        return null;
    }
    const dir_token = firstWord(trimSpace(rest));
    if (dir_token.len == 0) return .top_down;
    if (std.mem.eql(u8, dir_token, "LR") or std.mem.eql(u8, dir_token, "RL")) return .left_right;
    if (std.mem.eql(u8, dir_token, "TB") or std.mem.eql(u8, dir_token, "TD") or std.mem.eql(u8, dir_token, "BT")) {
        return .top_down;
    }
    return null;
}

fn parseStatement(builder: *Builder, stmt: []const u8) Allocator.Error!void {
    if (std.mem.eql(u8, stmt, "end")) {
        if (builder.group_depth > 0) builder.group_depth -= 1;
        return;
    }
    if (consumeKeyword(stmt, "subgraph")) |rest| {
        try parseSubgraph(builder, trimSpace(rest));
        return;
    }
    if (consumeKeyword(stmt, "direction")) |_| return;
    if (consumeKeyword(stmt, "style")) |_| return;
    if (consumeKeyword(stmt, "linkStyle")) |_| return;
    if (consumeKeyword(stmt, "classDef")) |rest| {
        try parseClassDef(builder, trimSpace(rest));
        return;
    }
    if (consumeKeyword(stmt, "class")) |rest| {
        parseClassAssign(builder, trimSpace(rest));
        return;
    }
    if (consumeKeyword(stmt, "click")) |rest| {
        parseClick(builder, trimSpace(rest));
        return;
    }

    if (findArrow(stmt, 0) != null) {
        try parseEdgeChain(builder, stmt);
        return;
    }

    if (try parseNodeToken(builder.arena, stmt)) |token| {
        _ = try builder.ensureNode(token);
    }
}

fn parseSubgraph(builder: *Builder, rest: []const u8) Allocator.Error!void {
    if (builder.group_depth >= group_depth_max or builder.groups.items.len >= group_count_max) {
        builder.overflowed = true;
        return;
    }
    const parsed = (try parseSubgraphHeader(builder.arena, rest)) orelse return;
    const gid = if (builder.findGroup(parsed.id)) |existing|
        existing
    else blk: {
        try builder.groups.append(builder.arena, .{
            .id = parsed.id,
            .title = parsed.title,
            .parent = builder.currentGroup(),
            .role = .muted,
        });
        break :blk @as(u16, @intCast(builder.groups.items.len - 1));
    };
    builder.group_stack[builder.group_depth] = gid;
    builder.group_depth += 1;
}

const SubgraphHeader = struct {
    id: []const u8,
    title: []const u8,
};

fn parseSubgraphHeader(arena: Allocator, rest: []const u8) Allocator.Error!?SubgraphHeader {
    if (rest.len == 0) return null;
    if (rest[0] == '"' or rest[0] == '\'') {
        const unquoted = try unescapeSingleLine(arena, rest);
        if (unquoted.len == 0) return null;
        return .{ .id = unquoted, .title = unquoted };
    }
    if (std.mem.findScalar(u8, rest, '[')) |open| {
        if (std.mem.findScalarLast(u8, rest, ']')) |close| {
            if (close > open) {
                const id = trimSpace(rest[0..open]);
                const raw_title = trimSpace(rest[open + 1 .. close]);
                const title = try unescapeSingleLine(arena, raw_title);
                if (id.len > 0) return .{ .id = id, .title = if (title.len > 0) title else id };
            }
        }
    }
    const id = firstWord(rest);
    if (id.len == 0) return null;
    const after_id = trimSpace(rest[id.len..]);
    const title = if (after_id.len > 0) try unescapeSingleLine(arena, after_id) else id;
    return .{ .id = id, .title = title };
}

fn parseClassDef(builder: *Builder, rest: []const u8) Allocator.Error!void {
    const name = firstWord(rest);
    if (name.len == 0) return;
    const body = trimSpace(rest[name.len..]);
    const role = roleFromName(name) orelse inferRoleFromStyle(body) orelse .accent;
    try builder.classes.append(builder.arena, .{ .name = name, .role = role });
}

fn parseClassAssign(builder: *Builder, rest: []const u8) void {
    const split = std.mem.findLastAny(u8, rest, " \t") orelse return;
    const ids_part = trimSpace(rest[0..split]);
    const class_name = trimSpace(rest[split + 1 ..]);
    const role = builder.resolveRole(class_name) orelse return;
    var iter = std.mem.splitScalar(u8, ids_part, ',');
    while (iter.next()) |raw_id| {
        const id = trimSpace(raw_id);
        if (builder.findNode(id)) |idx| {
            builder.nodes.items[idx].role = role;
        } else if (builder.findGroup(id)) |gid| {
            builder.groups.items[gid].role = role;
        }
    }
}

fn parseClick(builder: *Builder, rest: []const u8) void {
    const id = firstWord(rest);
    if (id.len == 0) return;
    const after = trimSpace(rest[id.len..]);
    const quote_start = std.mem.findScalar(u8, after, '"') orelse return;
    const tail = after[quote_start + 1 ..];
    const quote_end = std.mem.findScalar(u8, tail, '"') orelse return;
    if (quote_end == 0) return;
    if (builder.findNode(id)) |idx| {
        builder.nodes.items[idx].link = tail[0..quote_end];
    }
}

fn parseEdgeChain(builder: *Builder, stmt: []const u8) Allocator.Error!void {
    const maybe_arrow = findArrow(stmt, 0) orelse return;
    const segment = trimSpace(stmt[0..maybe_arrow.start]);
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
        const target_seg = trimSpace(stmt[arrow.end..target_end]);
        var dst_buf: [16]u16 = undefined;
        const dst_len = try parseNodeGroup(builder, target_seg, &dst_buf);
        if (builder.overflowed) return;

        const clean_label = if (arrow.label.len > 0)
            try unescapeSingleLine(builder.arena, arrow.label)
        else
            "";
        for (src_buf[0..src_len]) |src| {
            for (dst_buf[0..dst_len]) |dst| {
                try builder.addEdge(.{
                    .source = src,
                    .target = dst,
                    .label = clean_label,
                    .style = arrow.style,
                    .bidirectional = arrow.bidirectional,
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
    var in_quote: u8 = 0;

    for (segment, 0..) |byte, i| {
        if (in_quote != 0) {
            if (byte == in_quote) in_quote = 0;
            continue;
        }
        if (byte == '"' or byte == '\'') {
            in_quote = byte;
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
    if (count.* >= out.len) return true;
    const part = trimSpace(raw);
    if (part.len == 0) return false;
    const token = (try parseNodeToken(builder.arena, part)) orelse return false;
    const id = (try builder.ensureNode(token)) orelse return true;
    out[count.*] = id;
    count.* += 1;
    return false;
}

fn parseNodeToken(arena: Allocator, raw: []const u8) Allocator.Error!?NodeToken {
    var token = trimSpace(raw);
    if (token.len == 0) return null;

    var role_name: ?[]const u8 = null;
    if (findClassSuffix(token)) |idx| {
        role_name = trimSpace(token[idx + 3 ..]);
        token = trimSpace(token[0..idx]);
    }
    if (token.len == 0) return null;

    const id_end = scanIdEnd(token);
    if (id_end == 0) return null;
    const id = token[0..id_end];
    const rest = trimSpace(token[id_end..]);
    if (rest.len == 0) {
        return .{ .id = id, .role_name = role_name };
    }

    const delimited = matchNodeShape(rest) orelse return null;
    const lines = try splitLabelLines(arena, delimited.inner);
    return .{
        .id = id,
        .lines = lines,
        .shape = delimited.shape,
        .role_name = role_name,
    };
}

const ShapeMatch = struct {
    shape: Shape,
    inner: []const u8,
};

fn matchNodeShape(rest: []const u8) ?ShapeMatch {
    const pairs = [_]struct { open: []const u8, close: []const u8, shape: Shape }{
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
    var in_quote: u8 = 0;

    while (i < stmt.len) : (i += 1) {
        const byte = stmt[i];
        if (in_quote != 0) {
            if (byte == in_quote) in_quote = 0;
            continue;
        }
        if (byte == '"' or byte == '\'') {
            in_quote = byte;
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
    const tail = stmt[pos..];
    if (matchInlineTextArrow(stmt, pos)) |matched| return matched;

    const specs = [_]struct { tok: []const u8, style: EdgeStyle, bidir: bool }{
        .{ .tok = "<-->", .style = .solid, .bidir = true },
        .{ .tok = "<-.->", .style = .dashed, .bidir = true },
        .{ .tok = "<==>", .style = .thick, .bidir = true },
        .{ .tok = "-.->", .style = .dashed, .bidir = false },
        .{ .tok = "-.-", .style = .dashed, .bidir = false },
        .{ .tok = "==>", .style = .thick, .bidir = false },
        .{ .tok = "===", .style = .thick, .bidir = false },
        .{ .tok = "-->", .style = .solid, .bidir = false },
        .{ .tok = "---", .style = .solid, .bidir = false },
    };

    for (specs) |spec| {
        if (!std.mem.startsWith(u8, tail, spec.tok)) continue;
        if (pos > 0 and isIdChar(stmt[pos - 1]) and spec.tok[0] == '-') continue;
        const after_tok = pos + spec.tok.len;
        const pipe = matchPipeLabel(stmt, after_tok);
        return .{
            .start = pos,
            .end = pipe.end,
            .label = pipe.label,
            .style = spec.style,
            .bidirectional = spec.bidir,
        };
    }
    return null;
}

fn matchInlineTextArrow(stmt: []const u8, pos: usize) ?ArrowMatch {
    const tail = stmt[pos..];
    const forms = [_]struct { open: []const u8, close: []const u8, style: EdgeStyle }{
        .{ .open = "-. ", .close = " .->", .style = .dashed },
        .{ .open = "== ", .close = " ==>", .style = .thick },
        .{ .open = "-- ", .close = " -->", .style = .solid },
    };
    for (forms) |form| {
        if (!std.mem.startsWith(u8, tail, form.open)) continue;
        const after_open = pos + form.open.len;
        const close_rel = std.mem.find(u8, stmt[after_open..], form.close) orelse continue;
        const label = trimSpace(stmt[after_open .. after_open + close_rel]);
        return .{
            .start = pos,
            .end = after_open + close_rel + form.close.len,
            .label = label,
            .style = form.style,
            .bidirectional = false,
        };
    }
    return null;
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
        .label = trimSpace(rest[0..close]),
        .end = i + 1 + close + 1,
    };
}

fn splitLabelLines(arena: Allocator, raw: []const u8) Allocator.Error![]const []const u8 {
    var inner = trimSpace(raw);
    if (inner.len >= 2 and ((inner[0] == '"' and inner[inner.len - 1] == '"') or
        (inner[0] == '\'' and inner[inner.len - 1] == '\'')))
    {
        inner = inner[1 .. inner.len - 1];
    }

    var lines: std.ArrayList([]const u8) = .empty;
    var current: std.ArrayList(u8) = .empty;
    var i: usize = 0;

    while (i < inner.len) {
        if (matchLineBreak(inner, i)) |step| {
            try pushTrimmedLine(arena, &lines, current.items);
            current.clearRetainingCapacity();
            i += step;
            continue;
        }
        if (matchHtmlEntity(inner, i)) |entity| {
            try current.append(arena, entity.ch);
            i += entity.len;
            continue;
        }
        try current.append(arena, inner[i]);
        i += 1;
    }
    try pushTrimmedLine(arena, &lines, current.items);
    if (lines.items.len == 0) {
        try lines.append(arena, "");
    }
    return lines.items;
}

fn unescapeSingleLine(arena: Allocator, raw: []const u8) Allocator.Error![]const u8 {
    const lines = try splitLabelLines(arena, raw);
    if (lines.len == 0) return "";
    if (lines.len == 1) return lines[0];
    return std.mem.join(arena, " ", lines);
}

fn pushTrimmedLine(
    arena: Allocator,
    lines: *std.ArrayList([]const u8),
    buf: []const u8,
) Allocator.Error!void {
    if (lines.items.len >= node_lines_max) return;
    const trimmed = trimSpace(buf);
    if (trimmed.len == 0) return;
    try lines.append(arena, try arena.dupe(u8, trimmed));
}

fn matchLineBreak(s: []const u8, pos: usize) ?usize {
    const tail = s[pos..];
    if (std.mem.startsWith(u8, tail, "\\n")) return 2;
    if (tail[0] == '<') {
        const candidates = [_][]const u8{ "<br/>", "<br />", "<br>", "<BR/>", "<BR />", "<BR>" };
        for (candidates) |cand| {
            if (std.mem.startsWith(u8, tail, cand)) return cand.len;
        }
    }
    return null;
}

const EntityMatch = struct {
    ch: u8,
    len: usize,
};

fn matchHtmlEntity(s: []const u8, pos: usize) ?EntityMatch {
    if (s[pos] != '&') return null;
    const tail = s[pos..];
    const entities = [_]struct { seq: []const u8, ch: u8 }{
        .{ .seq = "&lt;", .ch = '<' },
        .{ .seq = "&gt;", .ch = '>' },
        .{ .seq = "&amp;", .ch = '&' },
        .{ .seq = "&quot;", .ch = '"' },
    };
    for (entities) |entry| {
        if (std.mem.startsWith(u8, tail, entry.seq)) return .{ .ch = entry.ch, .len = entry.seq.len };
    }
    return null;
}

fn findClassSuffix(token: []const u8) ?usize {
    var depth: usize = 0;
    var in_quote: u8 = 0;
    var i: usize = 0;
    while (i < token.len) : (i += 1) {
        const byte = token[i];
        if (in_quote != 0) {
            if (byte == in_quote) in_quote = 0;
            continue;
        }
        if (byte == '"' or byte == '\'') {
            in_quote = byte;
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

fn stripComment(raw: []const u8) []const u8 {
    var in_quote: u8 = 0;
    var i: usize = 0;
    while (i + 1 < raw.len) : (i += 1) {
        const byte = raw[i];
        if (in_quote != 0) {
            if (byte == in_quote) in_quote = 0;
            continue;
        }
        if (byte == '"' or byte == '\'') {
            in_quote = byte;
            continue;
        }
        if (byte == '%' and raw[i + 1] == '%') return raw[0..i];
    }
    return raw;
}

fn consumeKeyword(line: []const u8, keyword: []const u8) ?[]const u8 {
    if (!std.mem.startsWith(u8, line, keyword)) return null;
    if (line.len == keyword.len) return "";
    const next = line[keyword.len];
    if (next == ' ' or next == '\t') return line[keyword.len..];
    return null;
}

fn firstWord(text: []const u8) []const u8 {
    var i: usize = 0;
    while (i < text.len and text[i] != ' ' and text[i] != '\t' and text[i] != '\r') : (i += 1) {}
    return text[0..i];
}

fn trimSpace(text: []const u8) []const u8 {
    return std.mem.trim(u8, text, " \t\r\n");
}

fn roleFromName(name: []const u8) ?Role {
    if (std.ascii.eqlIgnoreCase(name, "accent") or std.ascii.eqlIgnoreCase(name, "info") or
        std.ascii.eqlIgnoreCase(name, "primary")) return .accent;
    if (std.ascii.eqlIgnoreCase(name, "added") or std.ascii.eqlIgnoreCase(name, "success") or
        std.ascii.eqlIgnoreCase(name, "ok") or std.ascii.eqlIgnoreCase(name, "green")) return .added;
    if (std.ascii.eqlIgnoreCase(name, "warning") or std.ascii.eqlIgnoreCase(name, "warn") or
        std.ascii.eqlIgnoreCase(name, "amber") or std.ascii.eqlIgnoreCase(name, "yellow")) return .warning;
    if (std.ascii.eqlIgnoreCase(name, "removed") or std.ascii.eqlIgnoreCase(name, "error") or
        std.ascii.eqlIgnoreCase(name, "danger") or std.ascii.eqlIgnoreCase(name, "red")) return .removed;
    if (std.ascii.eqlIgnoreCase(name, "muted") or std.ascii.eqlIgnoreCase(name, "dim") or
        std.ascii.eqlIgnoreCase(name, "subtle")) return .muted;
    if (std.ascii.eqlIgnoreCase(name, "normal")) return .normal;
    return null;
}

fn inferRoleFromStyle(style: []const u8) ?Role {
    if (containsIgnoreCase(style, "green") or containsIgnoreCase(style, "#a3be8c") or
        containsIgnoreCase(style, "#98c379")) return .added;
    if (containsIgnoreCase(style, "red") or containsIgnoreCase(style, "#bf616a") or
        containsIgnoreCase(style, "#e06c75")) return .removed;
    if (containsIgnoreCase(style, "yellow") or containsIgnoreCase(style, "orange") or
        containsIgnoreCase(style, "#ebcb8b") or containsIgnoreCase(style, "#e5c07b")) return .warning;
    if (containsIgnoreCase(style, "blue") or containsIgnoreCase(style, "cyan") or
        containsIgnoreCase(style, "#88c0d0") or containsIgnoreCase(style, "#61afef")) return .accent;
    return null;
}

fn containsIgnoreCase(haystack: []const u8, needle: []const u8) bool {
    if (needle.len == 0 or needle.len > haystack.len) return false;
    var i: usize = 0;
    while (i + needle.len <= haystack.len) : (i += 1) {
        if (std.ascii.eqlIgnoreCase(haystack[i .. i + needle.len], needle)) return true;
    }
    return false;
}

const testing = std.testing;

test "parse handles flowchart subgraphs, shapes, edges, roles, and click links" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();

    const src =
        \\flowchart TB
        \\  %% pipeline comment
        \\  subgraph workers["1. worker pool"]
        \\    primary["Job #1 (primary)"]:::accent
        \\    replicas("Job #2..N"):::accent
        \\    sched["JobScheduler<br/>Failed(Option&lt;E&gt;)"]:::warning
        \\    primary & replicas --> sched
        \\  end
        \\  subgraph storage["2. storage"]
        \\    cache(["artifact cache"])
        \\  end
        \\  sched -->|TimedOut| cache
        \\  sched -.->|retry| cache
        \\  click sched "worker.zig:42"
        \\  class workers accent
    ;

    const graph = (try parse(arena.allocator(), src)).?;
    try testing.expectEqual(Direction.top_down, graph.direction);
    try testing.expectEqual(@as(usize, 2), graph.groups.len);
    try testing.expectEqualStrings("1. worker pool", graph.groups[0].title);
    try testing.expectEqual(Role.accent, graph.groups[0].role);
    try testing.expectEqual(Role.muted, graph.groups[1].role);
    try testing.expectEqual(@as(usize, 4), graph.nodes.len);
    try testing.expectEqual(@as(usize, 4), graph.edges.len);

    try testing.expectEqual(Role.accent, graph.nodes[0].role);
    try testing.expectEqual(Shape.rounded, graph.nodes[1].shape);
    try testing.expectEqual(Role.warning, graph.nodes[2].role);
    try testing.expectEqual(@as(usize, 2), graph.nodes[2].lines.len);
    try testing.expectEqualStrings("Failed(Option<E>)", graph.nodes[2].lines[1]);
    try testing.expectEqualStrings("worker.zig:42", graph.nodes[2].link.?);
    try testing.expectEqual(@as(?u16, 0), graph.nodes[2].group);
    try testing.expectEqual(@as(?u16, 1), graph.nodes[3].group);
    try testing.expectEqual(Shape.stadium, graph.nodes[3].shape);

    try testing.expectEqualStrings("TimedOut", graph.edges[2].label);
    try testing.expectEqual(EdgeStyle.solid, graph.edges[2].style);
    try testing.expectEqualStrings("retry", graph.edges[3].label);
    try testing.expectEqual(EdgeStyle.dashed, graph.edges[3].style);
}

test "parse handles chained edges, inline arrow labels, classDef, and frontmatter" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();

    const src =
        \\---
        \\title: pipeline
        \\---
        \\graph LR
        \\  classDef ok fill:#98c379
        \\  A[Parse] -- tokens --> B{Valid?} ==> C([Run])
        \\  class C ok
    ;

    const graph = (try parse(arena.allocator(), src)).?;
    try testing.expectEqual(Direction.left_right, graph.direction);
    try testing.expectEqual(@as(usize, 3), graph.nodes.len);
    try testing.expectEqual(@as(usize, 2), graph.edges.len);
    try testing.expectEqualStrings("tokens", graph.edges[0].label);
    try testing.expectEqual(Shape.diamond, graph.nodes[1].shape);
    try testing.expectEqual(EdgeStyle.thick, graph.edges[1].style);
    try testing.expectEqual(Role.added, graph.nodes[2].role);
}

test "parse returns null for unsupported diagram types and oversized input" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();

    try testing.expectEqual(@as(?Graph, null), try parse(arena.allocator(), "pie title Pets\n  \"Dogs\" : 10"));
    try testing.expectEqual(@as(?Graph, null), try parse(arena.allocator(), "flowchart TB\n"));
    try testing.expectEqual(@as(?Graph, null), try parse(arena.allocator(), ""));
}

test "parse fuzz handles arbitrary bytes without crashing or leaking" {
    const Context = struct {
        const Self = @This();
        fn check(_: Self, smith: *testing.Smith) anyerror!void {
            var buf: [2048]u8 = undefined;
            const input = buf[0..smith.slice(&buf)];
            var arena: std.heap.ArenaAllocator = .init(testing.allocator);
            defer arena.deinit();
            _ = try parse(arena.allocator(), input);
        }
    };
    try testing.fuzz(Context{}, Context.check, .{
        .corpus = &.{
            "flowchart TB\n  A[One] --> B(Two)",
            "graph LR\n  subgraph g[T]\n    A & B -.->|x| C{D}\n  end",
            "flowchart TD\n  A[\"a<br/>b\"]:::accent ==> B",
        },
    });
}
