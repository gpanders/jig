//! Parses the statements of a Mermaid sequence diagram.

const std = @import("std");
const Allocator = std.mem.Allocator;

const Head = @import("drawing.zig").Head;
const lex = @import("lex.zig");

pub const participant_count_max: u16 = 32;
pub const event_count_max: u16 = 512;
pub const depth_max: u8 = 8;

pub const Participant = struct {
    id: []const u8,
    lines: []const []const u8,
    actor: bool = false,
};

/// A titled set of adjacent participants, from `first` to `last`.
pub const Box = struct {
    title: []const u8,
    first: u16,
    last: u16,
};

pub const Message = struct {
    from: u16,
    to: u16,
    lines: []const []const u8,
    dashed: bool,
    head: Head,
    /// Whether the end at `from` has an arrowhead too.
    both: bool,
};

pub const Note = struct {
    place: Place,
    first: u16,
    last: u16,
    lines: []const []const u8,

    pub const Place = enum { left, right, over };
};

/// The start of a frame such as `loop`, or one of its later sections such as `else`.
pub const Section = struct {
    keyword: []const u8,
    text: []const u8,
};

pub const Event = union(enum) {
    message: Message,
    note: Note,
    activate: u16,
    deactivate: u16,
    open: Section,
    divide: Section,
    close,
};

pub const Sequence = struct {
    title: []const u8,
    participants: []const Participant,
    boxes: []const Box,
    events: []const Event,
};

/// Parses the statements that follow a `sequenceDiagram` header. Returns null
/// when the diagram has no participants or exceeds a limit.
pub fn parse(arena: Allocator, lines: *lex.Lines) Allocator.Error!?Sequence {
    var parser: Parser = .{ .arena = arena };
    while (lines.next()) |line| {
        try parser.statement(std.mem.trimEnd(u8, line, "; \t"));
        if (parser.overflowed) return null;
    }
    if (parser.participants.items.len == 0) return null;
    try parser.closeBox();
    while (parser.depth > 0) : (parser.depth -= 1) try parser.events.append(arena, .close);
    return .{
        .title = parser.title,
        .participants = parser.participants.items,
        .boxes = parser.boxes.items,
        .events = parser.events.items,
    };
}

const Arrow = struct {
    token: []const u8,
    dashed: bool = false,
    head: Head = .arrow,
    both: bool = false,
};

/// Each token precedes the tokens that are a prefix of it.
const arrows = [_]Arrow{
    .{ .token = "<<-->>", .dashed = true, .both = true },
    .{ .token = "<<->>", .both = true },
    .{ .token = "-->>", .dashed = true },
    .{ .token = "->>" },
    .{ .token = "--x", .dashed = true, .head = .cross },
    .{ .token = "-x", .head = .cross },
    .{ .token = "--)", .dashed = true, .head = .open },
    .{ .token = "-)", .head = .open },
    .{ .token = "-->", .dashed = true, .head = .none },
    .{ .token = "->", .head = .none },
};

const Parser = struct {
    arena: Allocator,
    title: []const u8 = "",
    participants: std.ArrayList(Participant) = .empty,
    boxes: std.ArrayList(Box) = .empty,
    events: std.ArrayList(Event) = .empty,
    /// The title of the open `box` and the index of its first participant.
    box: ?struct { title: []const u8, first: u16 } = null,
    depth: u8 = 0,
    number: ?struct { next: u32, step: u32 } = null,
    overflowed: bool = false,

    fn statement(self: *Parser, line: []const u8) Allocator.Error!void {
        if (line.len == 0) return;
        if (std.ascii.eqlIgnoreCase(line, "end")) {
            if (self.box != null) return self.closeBox();
            if (self.depth == 0) return;
            self.depth -= 1;
            return self.add(.close);
        }
        if (try self.declaration(line)) return;
        if (try self.section(line)) return;
        if (keyword(line, "note")) |rest| return self.note(rest);
        if (keyword(line, "activate")) |rest| {
            if (try self.ensure(rest)) |index| try self.add(.{ .activate = index });
            return;
        }
        if (keyword(line, "deactivate")) |rest| {
            if (try self.ensure(rest)) |index| try self.add(.{ .deactivate = index });
            return;
        }
        if (keyword(line, "autonumber")) |rest| return self.autonumber(rest);
        if (keyword(line, "title") orelse keyword(line, "title:")) |rest| {
            self.title = try lex.unescapeSingleLine(self.arena, std.mem.trimStart(u8, rest, ": "));
            return;
        }
        try self.message(line);
    }

    fn declaration(self: *Parser, line: []const u8) Allocator.Error!bool {
        if (keyword(line, "create")) |rest| return self.declaration(rest);
        if (keyword(line, "destroy") != null) return true;
        if (keyword(line, "participant")) |rest| {
            try self.declare(rest, false);
        } else if (keyword(line, "actor")) |rest| {
            try self.declare(rest, true);
        } else if (keyword(line, "box")) |rest| {
            try self.closeBox();
            self.box = .{
                .title = try lex.unescapeSingleLine(self.arena, withoutColor(rest)),
                .first = @intCast(self.participants.items.len),
            };
        } else {
            return false;
        }
        return true;
    }

    fn declare(self: *Parser, text: []const u8, actor: bool) Allocator.Error!void {
        const split = std.mem.find(u8, text, " as ");
        var id = lex.trimSpace(text[0 .. split orelse text.len]);
        if (std.mem.find(u8, id, "@{")) |config| id = lex.trimSpace(id[0..config]);
        const index = (try self.ensure(id)) orelse return;
        const participant = &self.participants.items[index];
        participant.actor = actor;
        if (split) |at| participant.lines = try lex.splitLabelLines(self.arena, text[at + 4 ..]);
    }

    fn ensure(self: *Parser, id: []const u8) Allocator.Error!?u16 {
        if (id.len == 0) return null;
        for (self.participants.items, 0..) |participant, i| {
            if (std.mem.eql(u8, participant.id, id)) return @intCast(i);
        }
        if (self.participants.items.len >= participant_count_max) {
            self.overflowed = true;
            return null;
        }
        try self.participants.append(self.arena, .{ .id = id, .lines = try lex.splitLabelLines(self.arena, id) });
        return @intCast(self.participants.items.len - 1);
    }

    fn closeBox(self: *Parser) Allocator.Error!void {
        const box = self.box orelse return;
        self.box = null;
        const count: u16 = @intCast(self.participants.items.len);
        if (count == box.first) return;
        try self.boxes.append(self.arena, .{ .title = box.title, .first = box.first, .last = count - 1 });
    }

    fn section(self: *Parser, line: []const u8) Allocator.Error!bool {
        for ([_][]const u8{ "loop", "alt", "opt", "par", "critical", "break", "rect" }) |name| {
            const rest = keyword(line, name) orelse continue;
            if (self.depth >= depth_max) {
                self.overflowed = true;
                return true;
            }
            self.depth += 1;
            const colored = std.mem.eql(u8, name, "rect");
            try self.add(.{ .open = .{
                .keyword = if (colored) "" else name,
                .text = if (colored) "" else try lex.unescapeSingleLine(self.arena, rest),
            } });
            return true;
        }
        for ([_][]const u8{ "else", "and", "option" }) |name| {
            const rest = keyword(line, name) orelse continue;
            if (self.depth == 0) return true;
            try self.add(.{ .divide = .{
                .keyword = name,
                .text = try lex.unescapeSingleLine(self.arena, rest),
            } });
            return true;
        }
        return false;
    }

    fn note(self: *Parser, text: []const u8) Allocator.Error!void {
        const colon = std.mem.findScalar(u8, text, ':') orelse return;
        const places = [_]struct { []const u8, Note.Place }{
            .{ "left of", .left }, .{ "right of", .right }, .{ "over", .over },
        };
        for (places) |entry| {
            const name, const place = entry;
            const names = keyword(text[0..colon], name) orelse continue;
            const comma = std.mem.findScalar(u8, names, ',') orelse names.len;
            const a = (try self.ensure(lex.trimSpace(names[0..comma]))) orelse return;
            const b = if (comma < names.len) (try self.ensure(lex.trimSpace(names[comma + 1 ..]))) orelse a else a;
            return self.add(.{ .note = .{
                .place = place,
                .first = @min(a, b),
                .last = @max(a, b),
                .lines = try lex.splitLabelLines(self.arena, text[colon + 1 ..]),
            } });
        }
    }

    fn autonumber(self: *Parser, text: []const u8) void {
        if (std.ascii.eqlIgnoreCase(text, "off")) {
            self.number = null;
            return;
        }
        var words = std.mem.tokenizeAny(u8, text, " \t");
        const first = std.fmt.parseInt(u32, words.next() orelse "1", 10) catch 1;
        const step = std.fmt.parseInt(u32, words.next() orelse "1", 10) catch 1;
        self.number = .{ .next = first, .step = step };
    }

    fn message(self: *Parser, line: []const u8) Allocator.Error!void {
        const colon = std.mem.findScalar(u8, line, ':') orelse line.len;
        const at, const arrow = findArrow(line[0..colon]) orelse return;
        var target = lex.trimSpace(line[at + arrow.token.len .. colon]);
        const mark: u8 = if (target.len > 0) target[0] else return;
        if (mark == '+' or mark == '-') target = lex.trimSpace(target[1..]);
        if (target.len == 0) return;
        const from = (try self.ensure(lex.trimSpace(line[0..at]))) orelse return;
        const to = (try self.ensure(target)) orelse return;

        var text = lex.trimSpace(if (colon < line.len) line[colon + 1 ..] else "");
        if (self.number) |*number| {
            text = try self.arena.print("{d}. {s}", .{ number.next, text });
            number.next +|= number.step;
        }
        try self.add(.{ .message = .{
            .from = from,
            .to = to,
            .lines = if (text.len > 0) try lex.splitLabelLines(self.arena, text) else &.{},
            .dashed = arrow.dashed,
            .head = arrow.head,
            .both = arrow.both,
        } });
        if (mark == '+') try self.add(.{ .activate = to });
        if (mark == '-') try self.add(.{ .deactivate = from });
    }

    fn add(self: *Parser, event: Event) Allocator.Error!void {
        if (self.events.items.len >= event_count_max) {
            self.overflowed = true;
            return;
        }
        try self.events.append(self.arena, event);
    }
};

/// Returns the first arrow in `text` that has a participant before it.
fn findArrow(text: []const u8) ?struct { usize, Arrow } {
    for (0..text.len) |at| {
        if (at == 0) continue;
        for (arrows) |arrow| {
            if (std.mem.startsWith(u8, text[at..], arrow.token)) return .{ at, arrow };
        }
    }
    return null;
}

/// Returns the trimmed text after `name` when `line` starts with that word.
/// Ignores case, as Mermaid does for these keywords.
fn keyword(line: []const u8, name: []const u8) ?[]const u8 {
    if (!std.ascii.startsWithIgnoreCase(line, name)) return null;
    const rest = line[name.len..];
    if (rest.len > 0 and rest[0] != ' ' and rest[0] != '\t') return null;
    return lex.trimSpace(rest);
}

/// Removes the optional color before the title of a `box`.
fn withoutColor(text: []const u8) []const u8 {
    if (std.ascii.startsWithIgnoreCase(text, "rgb")) {
        const close = std.mem.findScalar(u8, text, ')') orelse return text;
        return lex.trimSpace(text[close + 1 ..]);
    }
    const word = lex.firstWord(text);
    for ([_][]const u8{
        "transparent", "aqua",   "black",    "blue",      "gray",        "green",     "grey",      "orange",
        "pink",        "purple", "red",      "white",     "yellow",      "lightblue", "lightgray", "lightgreen",
        "lightgrey",   "cyan",   "lavender", "lightcyan", "lightyellow",
    }) |color| {
        if (std.ascii.eqlIgnoreCase(word, color)) return lex.trimSpace(text[word.len..]);
    }
    return text;
}

const testing = std.testing;

fn parseTest(arena: Allocator, source: []const u8) !Sequence {
    var lines: lex.Lines = .init(source);
    return (try parse(arena, &lines)) orelse error.TestUnexpectedResult;
}

test "a sequence has declared and implied participants in order" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const parsed = try parseTest(arena.allocator(),
        \\participant W as Web UI<br/>(browser)
        \\actor U
        \\U->>W: click
        \\W-->>Core: run
    );
    try testing.expectEqual(3, parsed.participants.len);
    try testing.expectEqualDeep(&[_][]const u8{ "Web UI", "(browser)" }, parsed.participants[0].lines);
    try testing.expect(parsed.participants[1].actor);
    try testing.expectEqualStrings("Core", parsed.participants[2].id);
}

test "each message arrow has a stroke and a head" {
    const cases = [_]struct { []const u8, bool, Head, bool }{
        .{ "A->B: x", false, .none, false },
        .{ "A-->B: x", true, .none, false },
        .{ "A->>B: x", false, .arrow, false },
        .{ "A-->>B: x", true, .arrow, false },
        .{ "A<<->>B: x", false, .arrow, true },
        .{ "A<<-->>B: x", true, .arrow, true },
        .{ "A-xB: x", false, .cross, false },
        .{ "A--xB: x", true, .cross, false },
        .{ "A-)B: x", false, .open, false },
        .{ "A --) B: x", true, .open, false },
    };
    for (cases) |case| {
        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        const source, const dashed, const head, const both = case;
        const parsed = try parseTest(arena.allocator(), source);
        try testing.expectEqualStrings("A", parsed.participants[0].id);
        try testing.expectEqualStrings("B", parsed.participants[1].id);
        const message = parsed.events[0].message;
        try testing.expectEqual(dashed, message.dashed);
        try testing.expectEqual(head, message.head);
        try testing.expectEqual(both, message.both);
        try testing.expectEqualStrings("x", message.lines[0]);
    }
}

test "message marks activate the recipient and deactivate the sender" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const parsed = try parseTest(arena.allocator(),
        \\autonumber 5 5
        \\A->>+B: ask
        \\B-->>-A: answer: yes
        \\autonumber off
        \\A->>A: think
    );
    try testing.expectEqual(5, parsed.events.len);
    try testing.expectEqualStrings("5. ask", parsed.events[0].message.lines[0]);
    try testing.expectEqual(Event{ .activate = 1 }, parsed.events[1]);
    try testing.expectEqualStrings("10. answer: yes", parsed.events[2].message.lines[0]);
    try testing.expectEqual(Event{ .deactivate = 1 }, parsed.events[3]);
    try testing.expectEqualStrings("think", parsed.events[4].message.lines[0]);
}

test "a sequence has frames, notes, and participant boxes" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const parsed = try parseTest(arena.allocator(),
        \\title Login
        \\box Aqua Servers
        \\participant A
        \\participant B
        \\end
        \\alt is valid
        \\  Note over A,B: both<br/>sides
        \\else expired
        \\  loop every minute
        \\    note right of B: waits
        \\  end
        \\end
        \\A->>B: open
        \\opt unclosed
    );
    try testing.expectEqualStrings("Login", parsed.title);
    try testing.expectEqualDeep(&[_]Box{.{ .title = "Servers", .first = 0, .last = 1 }}, parsed.boxes);
    const tags = [_]std.meta.Tag(Event){
        .open, .note, .divide, .open, .note, .close, .close, .message, .open, .close,
    };
    try testing.expectEqual(tags.len, parsed.events.len);
    for (tags, parsed.events) |tag, event| try testing.expectEqual(tag, std.meta.activeTag(event));
    try testing.expectEqualStrings("alt", parsed.events[0].open.keyword);
    try testing.expectEqualStrings("is valid", parsed.events[0].open.text);
    try testing.expectEqual(Note.Place.over, parsed.events[1].note.place);
    try testing.expectEqual(1, parsed.events[1].note.last);
    try testing.expectEqual(2, parsed.events[1].note.lines.len);
    try testing.expectEqualStrings("expired", parsed.events[2].divide.text);
}

test "keywords ignore case" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const value = try parseTest(arena.allocator(), "AutoNumber\nAUTONUMBER OFF\nLOOP x\nA->>B: hi\nEND");
    try testing.expectEqual(3, value.events.len);
    try testing.expectEqualStrings("hi", value.events[1].message.lines[0]);
}

test "statements without a sender or a receiver are skipped" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const value = try parseTest(arena.allocator(), ": x\n->>B: x\nA->>: x\nA->>+: x\nnote over\nA->>B: hi");
    try testing.expectEqual(1, value.events.len);
}
