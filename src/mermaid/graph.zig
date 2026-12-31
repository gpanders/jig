//! The graph that a Mermaid flowchart or state diagram describes, and the
//! builder that its parsers share.

const std = @import("std");
const Allocator = std.mem.Allocator;

const urls = @import("../base/url.zig");
const Role = @import("../protocol/content.zig").Role;
const Head = @import("drawing.zig").Head;
const lex = @import("lex.zig");
const Style = @import("style.zig").Style;

pub const node_count_max: u16 = 128;
pub const edge_count_max: u16 = 256;
pub const group_count_max: u16 = 32;
pub const group_depth_max: u8 = 8;

/// The axis along which the edges of a graph run.
pub const Direction = enum {
    top_down,
    left_right,

    /// Parses `TB`, `TD`, `BT`, `LR`, or `RL`.
    pub fn parse(name: []const u8) ?Direction {
        const names: std.StaticStringMap(Direction) = comptime .initComptime(.{
            .{ "TB", .top_down },
            .{ "TD", .top_down },
            .{ "BT", .top_down },
            .{ "LR", .left_right },
            .{ "RL", .left_right },
        });
        return names.get(name);
    }
};

pub const Shape = enum {
    rect,
    rounded,
    stadium,
    diamond,
    circle,
    cylinder,
    subroutine,
    /// A comment attached to another node.
    note,
    /// The entry point of a state machine.
    start,
    /// The final state of a state machine.
    stop,
    /// A small diamond without text.
    choice,
    /// A bar that splits or joins transitions.
    bar,

    /// Reports whether the shape shows text.
    pub fn hasText(self: Shape) bool {
        return switch (self) {
            .start, .stop, .choice, .bar => false,
            .rect, .rounded, .stadium, .diamond, .circle, .cylinder, .subroutine, .note => true,
        };
    }
};

pub const Stroke = enum {
    solid,
    dashed,
    thick,
};

pub const Node = struct {
    id: []const u8,
    lines: []const []const u8,
    shape: Shape = .rect,
    role: Role = .normal,
    style: Style = .{},
    group: ?u16 = null,
    /// A URL that a browser can open safely.
    link: ?[]const u8 = null,
};

/// A node or a group, by index.
pub const End = union(enum) {
    node: u16,
    group: u16,
};

pub const Edge = struct {
    source: End,
    target: End,
    label: []const u8 = "",
    stroke: Stroke = .solid,
    start: Head = .none,
    end: Head = .arrow,
    /// The colors of the line and its label.
    style: Style = .{},
    /// The index that `linkStyle` uses. It also counts invisible edges.
    link: u16 = 0,
};

/// A container for nodes and other groups.
pub const Group = struct {
    id: []const u8,
    title: []const u8,
    parent: ?u16 = null,
    role: Role = .muted,
    style: Style = .{},
    /// The direction inside the group. Null means the direction of its parent.
    direction: ?Direction = null,
    kind: Kind = .cluster,

    pub const Kind = enum {
        cluster,
        /// One of the concurrent parts of a composite state. It has no title.
        region,
    };
};

pub const Graph = struct {
    direction: Direction = .top_down,
    nodes: []const Node = &.{},
    edges: []const Edge = &.{},
    groups: []const Group = &.{},
};

/// Collects the statements of a diagram. Sets `overflowed` and drops the
/// statement when the diagram exceeds a limit.
pub const Builder = struct {
    arena: Allocator,
    direction: Direction = .top_down,
    nodes: std.ArrayList(Node) = .empty,
    edges: std.ArrayList(Edge) = .empty,
    groups: std.ArrayList(Group) = .empty,
    classes: std.ArrayList(Class) = .empty,
    assignments: std.ArrayList(Assignment) = .empty,
    styles: std.ArrayList(Styled) = .empty,
    link_styles: std.ArrayList(Styled) = .empty,
    stack: [group_depth_max]Open = undefined,
    depth: u8 = 0,
    link_count: u16 = 0,
    overflowed: bool = false,
    /// Set when a parser does not understand a statement.
    unknown: bool = false,

    const Class = struct { name: []const u8, style: Style };
    /// `target` is an ID, or a list of edge indexes or `default` for `linkStyle`.
    const Styled = struct { target: []const u8, style: Style };
    const Assignment = struct { id: []const u8, class: []const u8 };
    const Open = struct { group: u16, region: ?u16 = null };

    pub const NodeSpec = struct {
        id: []const u8,
        lines: ?[]const []const u8 = null,
        shape: Shape = .rect,
        class: ?[]const u8 = null,
    };

    pub fn currentGroup(self: *const Builder) ?u16 {
        if (self.depth == 0) return null;
        const open = self.stack[self.depth - 1];
        return open.region orelse open.group;
    }

    pub fn findNode(self: *const Builder, id: []const u8) ?u16 {
        for (self.nodes.items, 0..) |node, i| {
            if (std.mem.eql(u8, node.id, id)) return @intCast(i);
        }
        return null;
    }

    pub fn findGroup(self: *const Builder, id: []const u8) ?u16 {
        for (self.groups.items, 0..) |group, i| {
            if (group.kind == .cluster and std.mem.eql(u8, group.id, id)) return @intCast(i);
        }
        return null;
    }

    /// Returns the colors of a class. A later definition replaces the colors
    /// that it sets.
    fn classStyle(self: *const Builder, name: []const u8) Style {
        var style: Style = .{};
        for (self.classes.items) |class| {
            if (std.mem.eql(u8, class.name, name)) style.apply(class.style);
        }
        return style;
    }

    /// Returns the node that `spec` names. Creates it in the current group
    /// when it does not exist.
    pub fn ensureNode(self: *Builder, spec: NodeSpec) Allocator.Error!?u16 {
        if (spec.class) |class| try self.assignments.append(self.arena, .{ .id = spec.id, .class = class });
        if (self.findNode(spec.id)) |index| {
            const node = &self.nodes.items[index];
            if (spec.lines) |lines| {
                node.lines = lines;
                node.shape = spec.shape;
            }
            if (node.group == null) node.group = self.currentGroup();
            return index;
        }
        if (self.nodes.items.len >= node_count_max) {
            self.overflowed = true;
            return null;
        }
        try self.nodes.append(self.arena, .{
            .id = spec.id,
            .lines = spec.lines orelse try self.arena.dupe([]const u8, &.{spec.id}),
            .shape = spec.shape,
            .group = self.currentGroup(),
        });
        return @intCast(self.nodes.items.len - 1);
    }

    pub fn addEdge(self: *Builder, edge: Edge) Allocator.Error!void {
        if (self.edges.items.len >= edge_count_max) {
            self.overflowed = true;
            return;
        }
        var numbered = edge;
        numbered.link = self.link_count;
        self.link_count +|= 1;
        try self.edges.append(self.arena, numbered);
    }

    /// Counts invisible edges, which the graph does not have.
    pub fn skipLinks(self: *Builder, count: u16) void {
        self.link_count +|= count;
    }

    /// Opens the group `id`. Statements add nodes to it until `closeGroup`.
    pub fn openGroup(self: *Builder, id: []const u8, title: []const u8) Allocator.Error!void {
        if (self.depth >= group_depth_max) {
            self.overflowed = true;
            return;
        }
        const index = self.findGroup(id) orelse
            (try self.addGroup(.{ .id = id, .title = title, .parent = self.currentGroup() })) orelse return;
        self.stack[self.depth] = .{ .group = index };
        self.depth += 1;
    }

    pub fn closeGroup(self: *Builder) void {
        self.depth -|= 1;
    }

    /// Ends the current concurrent region of the open group and starts the
    /// next one. The first call moves the group's members into a region.
    pub fn splitRegion(self: *Builder) Allocator.Error!void {
        if (self.depth == 0) return;
        const open = &self.stack[self.depth - 1];
        if (open.region == null) {
            const first = (try self.addRegion(open.group)) orelse return;
            for (self.nodes.items) |*node| {
                if (node.group == open.group) node.group = first;
            }
            for (self.groups.items, 0..) |*group, i| {
                if (i != first and group.parent == open.group) group.parent = first;
            }
        }
        open.region = (try self.addRegion(open.group)) orelse return;
    }

    fn addRegion(self: *Builder, parent: u16) Allocator.Error!?u16 {
        return self.addGroup(.{ .id = "", .title = "", .parent = parent, .kind = .region });
    }

    fn addGroup(self: *Builder, group: Group) Allocator.Error!?u16 {
        if (self.groups.items.len >= group_count_max) {
            self.overflowed = true;
            return null;
        }
        try self.groups.append(self.arena, group);
        return @intCast(self.groups.items.len - 1);
    }

    /// Sets the direction of the open group, or of the graph when no group is open.
    pub fn setDirection(self: *Builder, name: []const u8) void {
        const direction = Direction.parse(name) orelse return;
        if (self.currentGroup()) |group| {
            self.groups.items[group].direction = direction;
        } else {
            self.direction = direction;
        }
    }

    /// Handles a statement that both diagram types share: `direction`,
    /// `classDef`, `class`, `click`, `style`, and `linkStyle`. Returns false for
    /// any other statement.
    pub fn commonStatement(self: *Builder, statement: []const u8) Allocator.Error!bool {
        if (lex.consumeKeyword(statement, "direction")) |rest| {
            self.setDirection(lex.firstWord(lex.trimSpace(rest)));
        } else if (lex.consumeKeyword(statement, "classDef")) |rest| {
            try self.defineClass(lex.trimSpace(rest));
        } else if (lex.consumeKeyword(statement, "class")) |rest| {
            try self.assignClass(lex.trimSpace(rest));
        } else if (lex.consumeKeyword(statement, "click")) |rest| {
            self.setLink(lex.trimSpace(rest));
        } else if (lex.consumeKeyword(statement, "style")) |rest| {
            try self.addStyle(&self.styles, lex.trimSpace(rest));
        } else if (lex.consumeKeyword(statement, "linkStyle")) |rest| {
            try self.addStyle(&self.link_styles, lex.trimSpace(rest));
        } else {
            return false;
        }
        return true;
    }

    fn defineClass(self: *Builder, rest: []const u8) Allocator.Error!void {
        const list = lex.firstWord(rest);
        const style: Style = .parse(rest[list.len..]);
        var names = std.mem.tokenizeScalar(u8, list, ',');
        while (names.next()) |name| try self.classes.append(self.arena, .{ .name = name, .style = style });
    }

    fn addStyle(self: *Builder, styles: *std.ArrayList(Styled), rest: []const u8) Allocator.Error!void {
        const target = lex.firstWord(rest);
        try styles.append(self.arena, .{ .target = target, .style = .parse(rest[target.len..]) });
    }

    fn assignClass(self: *Builder, rest: []const u8) Allocator.Error!void {
        const split = std.mem.findLastAny(u8, rest, " \t") orelse return;
        var ids = std.mem.splitScalar(u8, rest[0..split], ',');
        while (ids.next()) |raw| {
            try self.assignments.append(self.arena, .{ .id = lex.trimSpace(raw), .class = rest[split + 1 ..] });
        }
    }

    /// A `style` statement takes precedence over the classes of its target,
    /// and those take precedence over the class `default`.
    fn applyStyles(self: *Builder) void {
        const default = self.classStyle("default");
        for (self.nodes.items) |*node| {
            if (node.shape.hasText() and node.shape != .note) node.style = default;
        }
        for (self.assignments.items) |assignment| {
            const style = self.classStyle(assignment.class);
            const role = if (style.isEmpty()) lex.roleFromName(assignment.class) else null;
            self.restyle(assignment.id, role, style);
        }
        for (self.styles.items) |styled| self.restyle(styled.target, null, styled.style);
    }

    fn restyle(self: *Builder, id: []const u8, role: ?Role, style: Style) void {
        if (self.findGroup(id)) |index| {
            const group = &self.groups.items[index];
            group.role = role orelse group.role;
            group.style.apply(style);
        } else if (self.findNode(id)) |index| {
            const node = &self.nodes.items[index];
            node.role = role orelse node.role;
            node.style.apply(style);
        }
    }

    fn applyLinkStyles(self: *Builder) void {
        for ([_]bool{ true, false }) |defaults| {
            for (self.link_styles.items) |styled| {
                if (std.mem.eql(u8, styled.target, "default") != defaults) continue;
                if (defaults) {
                    for (self.edges.items) |*edge| edge.style.apply(styled.style);
                    continue;
                }
                var indexes = std.mem.tokenizeScalar(u8, styled.target, ',');
                while (indexes.next()) |text| {
                    const index = std.fmt.parseInt(u16, text, 10) catch continue;
                    for (self.edges.items) |*edge| {
                        if (edge.link == index) edge.style.apply(styled.style);
                    }
                }
            }
        }
    }

    fn setLink(self: *Builder, rest: []const u8) void {
        const id = lex.firstWord(rest);
        const node = self.findNode(id) orelse return;
        var quoted = std.mem.splitScalar(u8, rest[id.len..], '"');
        const kind = lex.trimSpace(quoted.first());
        if (kind.len > 0 and !std.mem.eql(u8, kind, "href")) return;
        const link = quoted.next() orelse return;
        if (link.len == 0 or quoted.next() == null) return;
        if (!hasIgnoredByte(link) and urls.isSafe(link)) self.nodes.items[node].link = link;
    }

    /// Returns the graph, or null when it is empty or exceeds a limit. An edge
    /// that names a group connects to the group, and a class applies to its nodes
    /// and groups, wherever each is defined.
    pub fn finish(self: *Builder) Allocator.Error!?Graph {
        if (self.overflowed or self.nodes.items.len == 0) return null;
        self.applyStyles();
        self.applyLinkStyles();
        const ends = try self.arena.alloc(End, self.nodes.items.len);
        var kept: u16 = 0;
        for (self.nodes.items, ends) |node, *end| {
            if (self.findGroup(node.id)) |index| {
                const group = &self.groups.items[index];
                if (node.role != .normal) group.role = node.role;
                if (std.mem.eql(u8, group.title, group.id)) {
                    group.title = try std.mem.join(self.arena, " ", node.lines);
                }
                end.* = .{ .group = index };
            } else {
                self.nodes.items[kept] = node;
                end.* = .{ .node = kept };
                kept += 1;
            }
        }
        self.nodes.shrinkRetainingCapacity(kept);
        for (self.edges.items) |*edge| {
            edge.source = ends[edge.source.node];
            edge.target = ends[edge.target.node];
        }
        return .{
            .direction = self.direction,
            .nodes = self.nodes.items,
            .edges = self.edges.items,
            .groups = self.groups.items,
        };
    }
};

/// Whether `url` has a byte that a browser ignores when it reads the scheme.
fn hasIgnoredByte(url: []const u8) bool {
    for (url) |byte| if (byte == ' ' or std.ascii.isControl(byte)) return true;
    return false;
}
