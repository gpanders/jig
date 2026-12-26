//! Maps rendered text back to its source bytes so selections can copy the
//! source. Renderers record each shown piece's source span and each
//! construct's outer and inner spans.

const std = @import("std");
const Allocator = std.mem.Allocator;

/// Byte offsets into a source text.
pub const Span = struct {
    start: u32,
    end: u32,

    pub fn len(self: Span) u32 {
        return self.end - self.start;
    }
};

/// Shown bytes `[at, at + len)` come from the source bytes `src`. When both
/// have the same length, each shown byte is the source byte at the same
/// place. Otherwise the piece maps as a whole, as an entity or an escape does.
pub const Piece = struct {
    at: u32,
    len: u32,
    src: Span,

    fn identity(self: Piece) bool {
        return self.len == self.src.len();
    }
};

/// Source construct: `outer` includes its markup, `inner` holds only content.
pub const Node = struct {
    outer: Span,
    inner: Span,
};

/// Source text and its constructs, shared across rendered pieces from the same
/// input.
pub const Origin = struct {
    text: []const u8,
    nodes: []const Node,
};

/// Shown text paired with its byte-level source spans.
pub const Text = struct {
    text: []const u8,
    pieces: []const Piece,

    pub const empty: Text = .{ .text = "", .pieces = &.{} };

    /// Subslice `[start, end)` with its source pieces.
    pub fn slice(self: Text, arena: Allocator, start: usize, end: usize) Allocator.Error!Text {
        if (self.pieces.len == 0) return .{ .text = self.text[start..end], .pieces = &.{} };
        if (start == 0 and end == self.text.len) return self;
        var builder: Builder = .{};
        const first = firstAt(self.pieces, start);
        const last = if (end > start) firstAt(self.pieces, end - 1) + 1 else first;
        try builder.pieces.ensureTotalCapacityPrecise(arena, @min(last, self.pieces.len) -| first);
        try builder.addPieces(arena, self.pieces, start, end, 0);
        return .{ .text = self.text[start..end], .pieces = builder.pieces.items };
    }

    /// Source offset where the shown byte at `at` starts. `at` may equal
    /// `text.len`.
    pub fn startOf(self: Text, at: usize) u32 {
        return startIn(self.pieces, at);
    }

    /// Source offset where the shown bytes before `end` end.
    pub fn endOf(self: Text, end: usize) u32 {
        return endIn(self.pieces, end);
    }
};

/// Builds shown text and merges contiguous identity pieces.
pub const Builder = struct {
    text: std.ArrayList(u8) = .empty,
    pieces: std.ArrayList(Piece) = .empty,
    /// Keep pieces alongside text when true.
    keep: bool = true,

    pub fn len(self: *const Builder) u32 {
        return @intCast(self.text.items.len);
    }

    /// Appends `bytes` mapped to source span `src`.
    pub fn append(self: *Builder, arena: Allocator, bytes: []const u8, src: Span) Allocator.Error!void {
        try self.text.appendSlice(arena, bytes);
        try self.add(
            arena,
            .{ .at = self.len() - @as(u32, @intCast(bytes.len)), .len = @intCast(bytes.len), .src = src },
        );
    }

    /// Appends `from.text[start..end]` with its source pieces.
    pub fn appendFrom(self: *Builder, arena: Allocator, from: Text, start: usize, end: usize) Allocator.Error!void {
        std.debug.assert(start <= end);
        std.debug.assert(end <= from.text.len);
        const shift = self.len();
        try self.text.appendSlice(arena, from.text[start..end]);
        try self.addPieces(arena, from.pieces, start, end, shift);
    }

    /// Copies pieces covering `[start, end)`, shifted to `shift`. Non-identity
    /// pieces are kept whole.
    pub fn addPieces(
        self: *Builder,
        arena: Allocator,
        pieces: []const Piece,
        start: usize,
        end: usize,
        shift: u32,
    ) Allocator.Error!void {
        for (pieces[firstAt(pieces, start)..]) |piece| {
            if (piece.at >= end) break;
            const from = @max(piece.at, start);
            const to = @min(piece.at + piece.len, end);
            if (to <= from) continue;
            const src: Span = if (piece.identity()) .{
                .start = piece.src.start + @as(u32, @intCast(from - piece.at)),
                .end = piece.src.start + @as(u32, @intCast(to - piece.at)),
            } else piece.src;
            try self.add(
                arena,
                .{ .at = shift + @as(u32, @intCast(from - start)), .len = @intCast(to - from), .src = src },
            );
        }
    }

    pub fn add(self: *Builder, arena: Allocator, piece: Piece) Allocator.Error!void {
        if (!self.keep) return;
        if (piece.len == 0 and piece.src.len() == 0) return;
        if (self.pieces.items.len > 0) {
            const last = &self.pieces.items[self.pieces.items.len - 1];
            if (last.identity() and
                piece.identity() and last.at + last.len == piece.at and last.src.end == piece.src.start)
            {
                last.len += piece.len;
                last.src.end = piece.src.end;
                return;
            }
        }
        try self.pieces.append(arena, piece);
    }

    /// Keeps only the first `count` shown bytes.
    pub fn truncate(self: *Builder, count: usize) void {
        self.text.shrinkRetainingCapacity(count);
        while (self.pieces.items.len > 0) {
            const last = &self.pieces.items[self.pieces.items.len - 1];
            if (last.at >= count) {
                _ = self.pieces.pop();
                continue;
            }
            if (last.at + last.len > count) {
                const keep: u32 = @intCast(count - last.at);
                if (last.identity()) last.src.end = last.src.start + keep;
                last.len = keep;
            }
            break;
        }
    }

    pub fn finish(self: *const Builder) Text {
        return .{ .text = self.text.items, .pieces = self.pieces.items };
    }
};

/// Index of the first piece ending after `at`.
fn firstAt(pieces: []const Piece, at: usize) usize {
    var low: usize = 0;
    var high: usize = pieces.len;
    while (low < high) {
        const mid = low + (high - low) / 2;
        if (pieces[mid].at + pieces[mid].len <= at) low = mid + 1 else high = mid;
    }
    return low;
}

/// The piece that holds the shown byte at `at`.
pub fn pieceAt(pieces: []const Piece, at: usize) ?Piece {
    const index = firstAt(pieces, at);
    if (index == pieces.len or at < pieces[index].at) return null;
    return pieces[index];
}

/// Source offset where the shown byte at `at` starts, or where the last piece
/// ends when `at` is past every piece.
pub fn startIn(pieces: []const Piece, at: usize) u32 {
    const index = firstAt(pieces, at);
    if (index == pieces.len) return if (pieces.len == 0) 0 else pieces[pieces.len - 1].src.end;
    const piece = pieces[index];
    if (at < piece.at) return piece.src.start;
    if (!piece.identity()) return piece.src.start;
    return piece.src.start + @as(u32, @intCast(at - piece.at));
}

/// Source offset where the shown bytes before `end` end, or where the first
/// piece starts when `end` is before every piece.
pub fn endIn(pieces: []const Piece, end: usize) u32 {
    if (end == 0 or pieces.len == 0) return if (pieces.len == 0) 0 else pieces[0].src.start;
    const index = firstAt(pieces, end - 1);
    if (index == pieces.len) return pieces[pieces.len - 1].src.end;
    const piece = pieces[index];
    if (end <= piece.at) return if (index > 0) pieces[index - 1].src.end else piece.src.start;
    if (!piece.identity()) return piece.src.end;
    return piece.src.start + @as(u32, @intCast(end - piece.at));
}

/// Widens `span` to include each construct's outer span whenever `span` covers
/// its full inner span.
pub fn widen(nodes: []const Node, span: Span) Span {
    var out = span;
    var changed = true;
    // Each pass that changes the span takes in at least one more node.
    var passes: usize = 0;
    while (changed) : (passes += 1) {
        std.debug.assert(passes <= nodes.len);
        changed = false;
        for (nodes) |node| {
            if (node.inner.len() == 0) continue;
            if (out.start > node.inner.start or out.end < node.inner.end) continue;
            if (out.start <= node.outer.start and out.end >= node.outer.end) continue;
            out.start = @min(out.start, node.outer.start);
            out.end = @max(out.end, node.outer.end);
            changed = true;
        }
    }
    return out;
}

const testing = std.testing;

test "the source of a shown byte follows its piece" {
    // "a &amp; b" shows as "a & b".
    const pieces = [_]Piece{
        .{ .at = 0, .len = 2, .src = .{ .start = 0, .end = 2 } },
        .{ .at = 2, .len = 1, .src = .{ .start = 2, .end = 7 } },
        .{ .at = 3, .len = 2, .src = .{ .start = 7, .end = 9 } },
    };
    try testing.expectEqual(0, startIn(&pieces, 0));
    try testing.expectEqual(1, startIn(&pieces, 1));
    try testing.expectEqual(2, startIn(&pieces, 2));
    try testing.expectEqual(8, startIn(&pieces, 4));
    try testing.expectEqual(9, startIn(&pieces, 5));
    try testing.expectEqual(0, endIn(&pieces, 0));
    try testing.expectEqual(2, endIn(&pieces, 2));
    try testing.expectEqual(7, endIn(&pieces, 3));
    try testing.expectEqual(9, endIn(&pieces, 5));

    // Across a gap between pieces, endIn returns the previous piece's end.
    const gapped = [_]Piece{
        .{ .at = 2, .len = 2, .src = .{ .start = 1, .end = 3 } },
        .{ .at = 6, .len = 2, .src = .{ .start = 10, .end = 12 } },
    };
    try testing.expectEqual(1, endIn(&gapped, 1));
    try testing.expectEqual(3, endIn(&gapped, 5));
    try testing.expectEqual(10, startIn(&gapped, 5));
}

test "a span widens to the constructs whose content it holds" {
    // "**bold** [**in** link](u)"
    const nodes = [_]Node{
        .{ .outer = .{ .start = 0, .end = 8 }, .inner = .{ .start = 2, .end = 6 } },
        .{ .outer = .{ .start = 10, .end = 16 }, .inner = .{ .start = 12, .end = 14 } },
        .{ .outer = .{ .start = 9, .end = 25 }, .inner = .{ .start = 10, .end = 21 } },
    };
    try testing.expectEqual(Span{ .start = 0, .end = 8 }, widen(&nodes, .{ .start = 2, .end = 6 }));
    try testing.expectEqual(Span{ .start = 3, .end = 5 }, widen(&nodes, .{ .start = 3, .end = 5 }));
    try testing.expectEqual(Span{ .start = 10, .end = 16 }, widen(&nodes, .{ .start = 12, .end = 14 }));
    try testing.expectEqual(Span{ .start = 9, .end = 25 }, widen(&nodes, .{ .start = 12, .end = 21 }));
}

test "a builder joins pieces that continue each other and truncates" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var builder: Builder = .{};
    try builder.append(arena, "ab", .{ .start = 0, .end = 2 });
    try builder.append(arena, "c", .{ .start = 2, .end = 3 });
    try builder.append(arena, "*", .{ .start = 3, .end = 5 });
    try testing.expectEqual(2, builder.pieces.items.len);
    builder.truncate(2);
    const text = builder.finish();
    try testing.expectEqualStrings("ab", text.text);
    try testing.expectEqual(1, text.pieces.len);
    try testing.expectEqual(Span{ .start = 0, .end = 2 }, text.pieces[0].src);
    const part = try text.slice(arena, 1, 2);
    try testing.expectEqual(1, part.startOf(0));
    try testing.expectEqual(2, part.endOf(1));
}
