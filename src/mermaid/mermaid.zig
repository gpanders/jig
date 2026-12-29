//! Parses Mermaid diagrams and lays them out on a grid of character cells.

const std = @import("std");
const Allocator = std.mem.Allocator;

const flowchart = @import("flowchart.zig");
const graph = @import("graph.zig");
const graph_layout = @import("graph_layout.zig");
const lex = @import("lex.zig");
const sequence = @import("sequence.zig");
const sequence_layout = @import("sequence_layout.zig");
const state = @import("state.zig");

pub const drawing = @import("drawing.zig");
pub const Drawing = drawing.Drawing;
pub const Measure = drawing.Measure;
pub const scene = @import("scene.zig");
pub const svg = @import("svg.zig");

pub const Diagram = union(enum) {
    graph: graph.Graph,
    sequence: sequence.Sequence,

    /// Lays out the diagram in at most `cols` columns when it fits.
    pub fn layout(self: *const Diagram, arena: Allocator, cols: u16, measure: Measure) Allocator.Error!Drawing {
        return switch (self.*) {
            .graph => |*value| graph_layout.compute(arena, value, cols, measure),
            .sequence => |*value| sequence_layout.compute(arena, value, cols, measure),
        };
    }
};

pub const Options = struct {
    /// Whether more text can follow, so that the last line may be incomplete.
    partial: bool = false,
};

/// Parses a `flowchart`, `graph`, `stateDiagram`, `stateDiagram-v2`, or
/// `sequenceDiagram`. Returns null for any other type, an empty diagram, or a
/// diagram that exceeds a limit. A flowchart with a statement that is not
/// understood also has no result. The other types skip such statements. The
/// result borrows from `source`.
pub fn parse(arena: Allocator, source: []const u8, options: Options) Allocator.Error!?Diagram {
    if (source.len > lex.input_bytes_max) return null;
    var lines: lex.Lines = .init(source);
    const line = lines.next() orelse return null;
    const header = std.mem.trimEnd(u8, line, "; \t");
    const word = lex.firstWord(header);
    if (std.mem.eql(u8, word, "flowchart") or std.mem.eql(u8, word, "graph")) {
        const parsed = try flowchart.parse(arena, header[word.len..], &lines, options.partial);
        return .{ .graph = parsed orelse return null };
    }
    if (std.mem.eql(u8, word, "stateDiagram") or std.mem.eql(u8, word, "stateDiagram-v2")) {
        return .{ .graph = (try state.parse(arena, &lines)) orelse return null };
    }
    if (std.mem.eql(u8, word, "sequenceDiagram")) {
        return .{ .sequence = (try sequence.parse(arena, &lines)) orelse return null };
    }
    return null;
}

const testing = std.testing;

fn measureBytes(text: []const u8) u16 {
    return @intCast(@min(text.len, std.math.maxInt(u16)));
}

test "other diagram types, empty diagrams, and large input have no result" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const large = try arena.allocator().alloc(u8, lex.input_bytes_max + 1);
    @memset(large, ' ');
    for ([_][]const u8{
        "",                "pie title Pets\n  \"Dogs\" : 10",  "flowchart TB\n", "flowchart XX\n  A --> B",
        "stateDiagram-v2", "sequenceDiagram\n  loop x\n  end", large,
    }) |source| {
        try testing.expectEqual(null, try parse(arena.allocator(), source, .{}));
    }
}

fn parseOnly(comptime header: []const u8) fn (Allocator, []const u8) anyerror!void {
    return struct {
        fn call(arena: Allocator, text: []const u8) anyerror!void {
            _ = try parse(arena, try std.mem.concat(arena, u8, &.{ header, "\n", text }), .{});
        }
    }.call;
}

test "the cost of parsing a diagram grows with the length of the source" {
    const growth = @import("../testing.zig").growth;
    const flowchart_tokens = [_][]const u8{
        "A --> B\n",    "A",     "[",  "]",  "\"", "&", " --> ", "|", "@{", "}", "shape: cyl,",
        "subgraph g\n", "end\n", "%%", "\n", ";",  "(",
    };
    const state_tokens = [_][]const u8{
        "A --> B\n", "state A {\n", "}\n", "--\n", "[*]", " : ", "a", "\n", "note right of A\n",
    };
    const sequence_tokens = [_][]const u8{
        "A->>B: a\n", "alt x\n", "else\n", "end\n", "activate A\n", "a", ":", "\n", "->>",
    };
    try growth.expectLinear(parseOnly("flowchart TD"), testing.io, &flowchart_tokens);
    try growth.expectLinear(parseOnly("stateDiagram-v2"), testing.io, &state_tokens);
    try growth.expectLinear(parseOnly("sequenceDiagram"), testing.io, &sequence_tokens);
}

test "fuzz: any text parses, lays out, and draws" {
    const Context = struct {
        const Self = @This();

        fn check(_: Self, smith: *testing.Smith) anyerror!void {
            var buffer: [2048]u8 = undefined;
            const source = buffer[0..smith.slice(&buffer)];
            var arena: std.heap.ArenaAllocator = .init(testing.allocator);
            defer arena.deinit();
            const diagram = (try parse(arena.allocator(), source, .{ .partial = true })) orelse return;
            for ([_]u16{ 20, 80 }) |cols| {
                const drawn = try diagram.layout(arena.allocator(), cols, &measureBytes);
                try drawn.check();
                var out: std.Io.Writer.Discarding = .init(&.{});
                try svg.write(arena.allocator(), &out.writer, &drawn, .{ .width = 8, .height = 18 });
            }
        }
    };
    try testing.fuzz(Context{}, Context.check, .{ .corpus = &.{
        "flowchart TB\n  A[One] --> B(Two)",
        "graph LR\n  subgraph g[T]\n    A & B -.->|x| C{D}\n  end\n  C --> g\n  A --> A",
        "flowchart TD\n  A[\"a<br/>b\"]:::accent ==> B --> C --> A --> C",
        "flowchart LR\nA@{ shape: cyl, label: \"a\nb\" } e@o--o B\ne@{ animate: true }",
        "stateDiagram-v2\n[*] --> A\nstate A {\n[*] --> B\nB --> B : again\n--\n[*] --> C\n}\nA --> [*]\nB --> A",
        "stateDiagram\nstate f <<fork>>\nf --> A\nf --> B\nnote right of A : hi",
        "sequenceDiagram\nautonumber\nbox Red T\nactor A\nend\nA->>+B: hi\nalt x\nB--xB: self\nelse y\n" ++
            "Note over A,B: note\nend\nB-->>-A: bye",
    } });
}
