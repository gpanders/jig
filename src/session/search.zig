//! Search over the entries of a session's transcripts.

const std = @import("std");
const assert = std.debug.assert;
const Io = std.Io;
const mem = std.mem;
const Allocator = std.mem.Allocator;

const Latch = @import("../base/Latch.zig");
const content = @import("../protocol/content.zig");
const protocol = @import("../protocol/protocol.zig");
const Kind = protocol.SearchRequest.Kind;
const Hit = protocol.SearchResult.Hit;
const helpers = @import("../testing.zig");
const findIgnoreCase = @import("dirs.zig").findIgnoreCase;
const Journal = @import("Journal.zig");

const Kinds = std.EnumSet(Kind);
const Snippet = protocol.SearchResult.Snippet;

/// Filters for the entries of a transcript. An entry matches when it passes
/// all of them.
pub const Query = struct {
    kinds: Kinds = .full,
    text: []const u8 = "",
    /// Tool name as the protocol spells it.
    tool: ?[]const u8 = null,
    since: ?i64 = null,
    until: ?i64 = null,
    /// Selects the entries of a record that can match.
    entries_of: *const EntriesOf = transcriptEntries,
};

/// Returns the entries of `record` in transcript order.
pub const EntriesOf = fn (arena: Allocator, record: *const Journal.Record) Allocator.Error![]const Entry;

/// A searchable part of a journal record.
pub const Entry = struct {
    kind: Kind,
    call_id: []const u8 = "",
    /// The called tool as the journal spells it. Empty for a result.
    tool: []const u8 = "",
    texts: [2][]const u8 = @splat(""),
};

/// A place between two entries of a transcript.
pub const Position = struct {
    /// How many records of the branch come before the entry's record.
    record: u64,
    /// How many entries of that record come before the place.
    entry: u32 = 0,
    /// How many matches of the next entry come before the place.
    match: u32 = 0,
};

/// The transcript that a scan reads.
pub const Scope = struct {
    /// The agent whose transcript it is.
    agent: []const u8,
    /// Whether call ids start with the agent's id on the wire.
    child: bool = false,
    /// The scan returns only entries before this place. Null starts at the end.
    before: ?Position = null,
    /// The most hits to return.
    limit: u32,
    /// Stops the scan when set.
    abort: ?*const Latch = null,
};

/// The hits of a scan, latest first, each with its place.
pub const Found = struct {
    hits: []const Hit = &.{},
    places: []const Position = &.{},
    /// Where the scan started.
    start: Position = .{ .record = 0 },
};

/// The entries that UIs show in the transcript.
pub fn transcriptEntries(arena: Allocator, record: *const Journal.Record) Allocator.Error![]const Entry {
    return switch (record.*) {
        .user => |*user| arena.dupe(Entry, &.{.{
            .kind = if (user.from == null) .user_message else .post,
            .texts = .{ user.text, "" },
        }}),
        .assistant => |*assistant| replyEntries(arena, assistant),
        .tool_call => |*call| if (try callEntry(
            arena,
            call.call_id,
            call.name,
            call.shown,
            call.args,
        )) |entry|
            arena.dupe(Entry, &.{entry})
        else
            &.{},
        .tool_result => |*result| blk: {
            const view = (try Journal.viewResult(arena, null, result)) orelse Journal.ResultView{
                .summary = result.summary,
                .body = try content.uiBody(arena, result.parts),
            };
            break :blk arena.dupe(Entry, &.{.{
                .kind = .tool_result,
                .call_id = result.call_id,
                .texts = .{ view.summary.text, try content.bodyText(arena, view.body) },
            }});
        },
        .event => |event| postEntries(arena, Journal.eventPost(event)),
        .post => |post| postEntries(arena, post),
        .compaction => arena.dupe(Entry, &.{.{ .kind = .compaction }}),
        .display,
        .surface,
        .surface_remove,
        .selection,
        .usage,
        .cwd,
        .title,
        .@"var",
        .transcription_model,
        .restart,
        .unknown,
        => &.{},
    };
}

fn replyEntries(arena: Allocator, assistant: *const Journal.Assistant) Allocator.Error![]const Entry {
    var entries: std.ArrayList(Entry) = try .initCapacity(arena, 2 + assistant.calls.len);
    if (assistant.thinking.len > 0) {
        entries.appendAssumeCapacity(.{ .kind = .thinking, .texts = .{ assistant.thinking, "" } });
    }
    if (assistant.text.len > 0) {
        entries.appendAssumeCapacity(.{ .kind = .reply, .texts = .{ assistant.text, "" } });
    }
    for (assistant.calls) |*call| {
        const entry = (try callEntry(arena, call.id, call.name, call.shown, call.args)) orelse continue;
        entries.appendAssumeCapacity(entry);
    }
    return entries.items;
}

fn callEntry(
    arena: Allocator,
    call_id: []const u8,
    tool: []const u8,
    shown: ?Journal.Assistant.Shown,
    args: []const u8,
) Allocator.Error!?Entry {
    const view = Journal.viewCall(shown, args) orelse return null;
    return .{
        .kind = .tool_call,
        .call_id = call_id,
        .tool = tool,
        .texts = .{ view.summary.text, try content.bodyText(arena, try content.uiBody(arena, view.body)) },
    };
}

fn postEntries(arena: Allocator, post: Journal.Post) Allocator.Error![]const Entry {
    if (!post.isShown()) return &.{};
    return arena.dupe(Entry, &.{.{ .kind = .post, .texts = .{ post.text, "" } }});
}

/// Searches the journal text `text`. The hits are in `arena`.
pub fn scanText(gpa: Allocator, arena: Allocator, text: []const u8, query: *const Query, scope: Scope) !Found {
    var index_arena: std.heap.ArenaAllocator = .init(gpa);
    defer index_arena.deinit();
    const index = try Journal.readIndex(index_arena.allocator(), text);
    var source: TextSource = .{ .refs = index.branch };
    return scan(gpa, arena, &source, query, scope);
}

/// Searches the open journal file `file`. Holds one part of the file in memory
/// at a time. The hits are in `arena`.
pub fn scanFile(
    gpa: Allocator,
    arena: Allocator,
    io: Io,
    file: Io.File,
    query: *const Query,
    scope: Scope,
) !Found {
    var index_arena: std.heap.ArenaAllocator = .init(gpa);
    defer index_arena.deinit();
    const index = try Journal.readFileIndex(gpa, index_arena.allocator(), io, file);
    var source: FileSource = .{ .gpa = gpa, .io = io, .file = file, .refs = index.branch };
    defer source.deinit();
    return scan(gpa, arena, &source, query, scope);
}

const TextSource = struct {
    refs: []const Journal.LineRef,

    fn line(self: *TextSource, index: u64) ![]const u8 {
        return self.refs[@intCast(index)].line;
    }
};

const chunk_bytes = 256 * 1024;

/// Reads lines through a chunk that ends with the line, since a scan goes from
/// the last line to the first.
const FileSource = struct {
    gpa: Allocator,
    io: Io,
    file: Io.File,
    refs: []const Journal.FileLineRef,
    chunk: std.ArrayList(u8) = .empty,
    chunk_start: u64 = 0,

    fn deinit(self: *FileSource) void {
        self.chunk.deinit(self.gpa);
        self.* = undefined;
    }

    /// The line stays valid until the next call.
    fn line(self: *FileSource, index: u64) ![]const u8 {
        const ref = self.refs[@intCast(index)];
        const end = ref.offset + ref.len;
        if (ref.offset < self.chunk_start or end > self.chunk_start + self.chunk.items.len) {
            const start = @min(ref.offset, end -| chunk_bytes);
            self.chunk.clearRetainingCapacity();
            const buffer = try self.chunk.addManyAsSlice(self.gpa, @intCast(end - start));
            errdefer self.chunk.clearRetainingCapacity();
            self.chunk_start = start;
            if (try self.file.readPositionalAll(self.io, buffer, start) < buffer.len) return error.Invalid;
        }
        return self.chunk.items[@intCast(ref.offset - self.chunk_start)..][0..ref.len];
    }
};

fn scan(gpa: Allocator, arena: Allocator, source: anytype, query: *const Query, scope: Scope) !Found {
    assert(scope.limit > 0);
    var scratch_state: std.heap.ArenaAllocator = .init(gpa);
    defer scratch_state.deinit();
    const escaped = try escapedText(arena, query.text);
    const end: Position = .{ .record = source.refs.len };
    const start = if (scope.before) |before| if (before.record < end.record) before else end else end;

    var hits: std.ArrayList(Hit) = .empty;
    var places: std.ArrayList(Position) = .empty;
    var next = start;
    while (next.match > 0 or next.entry > 0 or next.record > 0) : ({
        next.entry = 0;
        next.match = 0;
    }) {
        if (scope.abort) |abort| if (abort.isSet()) return error.Canceled;
        const whole = next.entry == 0 and next.match == 0;
        if (whole) next.record -= 1;
        const ref = source.refs[@intCast(next.record)];
        if (!ref.shown or !canMatch(query, ref.tag)) continue;
        const line = try source.line(next.record);
        if (findIgnoreCase(line, escaped) == null and findIgnoreCase(line, query.text) == null) continue;

        _ = scratch_state.reset(.retain_capacity);
        const scratch = scratch_state.allocator();
        const record = try Journal.parseRecord(scratch, ref.tag, line);
        const time = timeOf(&record) orelse continue;
        if (query.since) |since| if (time < since) continue;
        if (query.until) |until| if (time >= until) continue;
        const entries = try query.entries_of(scratch, &record);
        const split = next.match > 0 and next.entry < entries.len;
        var left: u32 = @intCast(if (whole) entries.len else @min(entries.len, next.entry + @intFromBool(split)));
        while (left > 0) {
            left -= 1;
            const entry = entries[left];
            if (!try canShow(scratch, source, query, next.record, entry)) continue;
            const matches = try matchesOf(scratch, entry, query.text);
            const first_page = !split or left != next.entry;
            var match: u32 = @intCast(if (first_page) matches.len else @min(matches.len, next.match));
            while (match > 0) {
                match -= 1;
                const hit: Hit = .{
                    .agent = "",
                    .kind = entry.kind,
                    .time = time,
                    .call_id = entry.call_id,
                    .snippet = try snippetOf(scratch, matches[match].text, matches[match].range),
                    .id = ref.id,
                };
                try hits.append(arena, try ownHit(arena, hit, scope));
                try places.append(arena, .{ .record = next.record, .entry = left, .match = match });
                if (hits.items.len == scope.limit) {
                    return .{ .hits = hits.items, .places = places.items, .start = start };
                }
            }
        }
    }
    return .{ .hits = hits.items, .places = places.items, .start = start };
}

/// `text` as the inside of a JSON string.
pub fn escapedText(arena: Allocator, text: []const u8) Allocator.Error![]const u8 {
    var out: Io.Writer.Allocating = .init(arena);
    std.json.Stringify.encodeJsonStringChars(text, .{}, &out.writer) catch return error.OutOfMemory;
    return out.written();
}

/// Whether a record with `tag` can hold an entry with text.
pub fn hasText(tag: std.meta.Tag(Journal.Record)) bool {
    return kindsOf(tag).count() > 0 and tag != .compaction;
}

/// Whether a record with `tag` can hold an entry of a kind that `query` finds.
fn canMatch(query: *const Query, tag: std.meta.Tag(Journal.Record)) bool {
    var held = kindsOf(tag);
    held.setIntersection(query.kinds);
    if (query.tool != null) held.setIntersection(.initMany(&.{ .tool_call, .tool_result }));
    return held.count() > 0;
}

fn kindsOf(tag: std.meta.Tag(Journal.Record)) Kinds {
    return switch (tag) {
        .user => .initMany(&.{ .user_message, .post }),
        .assistant => .initMany(&.{ .reply, .thinking, .tool_call }),
        .tool_call => .initOne(.tool_call),
        .tool_result => .initOne(.tool_result),
        .event, .post => .initOne(.post),
        .compaction => .initOne(.compaction),
        .display,
        .surface,
        .surface_remove,
        .selection,
        .usage,
        .cwd,
        .title,
        .@"var",
        .transcription_model,
        .restart,
        .unknown,
        => .empty,
    };
}

fn timeOf(record: *const Journal.Record) ?i64 {
    return switch (record.*) {
        inline .user, .assistant, .tool_call, .tool_result, .event, .post, .compaction => |payload| payload.time,
        else => null,
    };
}

/// Whether `entry` of the record at `index` passes the filters other than the text.
fn canShow(scratch: Allocator, source: anytype, query: *const Query, index: u64, entry: Entry) !bool {
    if (!query.kinds.contains(entry.kind)) return false;
    if (query.tool) |tool| switch (entry.kind) {
        .tool_call => if (!try isTool(scratch, entry.tool, tool)) return false,
        .tool_result => {},
        else => return false,
    };
    if (entry.kind != .tool_result) return true;
    if (query.text.len > 0) for (entry.texts) |text| {
        if (findIgnoreCase(text, query.text) != null) break;
    } else return false;
    return hasShownCall(scratch, source, query, index, entry.call_id);
}

const TextMatch = struct { text: []const u8, range: Range };

/// The matches of `wanted` in the texts of `entry`, in order. Without `wanted`,
/// an entry has one empty match.
fn matchesOf(scratch: Allocator, entry: Entry, wanted: []const u8) Allocator.Error![]const TextMatch {
    if (wanted.len == 0) {
        const text = for (entry.texts) |text| {
            if (text.len > 0) break text;
        } else "";
        return scratch.dupe(TextMatch, &.{.{ .text = text, .range = .{ .start = 0, .len = 0 } }});
    }
    var matches: std.ArrayList(TextMatch) = .empty;
    for (entry.texts) |text| {
        var from: usize = 0;
        while (findIgnoreCase(text[from..], wanted)) |position| {
            const range: Range = .{ .start = from + position, .len = wanted.len };
            try matches.append(scratch, .{ .text = text, .range = range });
            from = range.start + range.len;
        }
    }
    return matches.items;
}

fn isTool(scratch: Allocator, name: []const u8, wanted: []const u8) Allocator.Error!bool {
    return mem.eql(u8, try protocol.dottedToolName(scratch, name), wanted);
}

/// Whether the call `call_id`, made before the record at `index`, is an entry
/// and passes the tool filter. A result without a call in the journal counts
/// as shown.
fn hasShownCall(
    scratch: Allocator,
    source: anytype,
    query: *const Query,
    index: u64,
    call_id: []const u8,
) !bool {
    const escaped = try escapedText(scratch, call_id);
    var at = index;
    while (at > 0) {
        at -= 1;
        const tag = source.refs[@intCast(at)].tag;
        if (tag != .assistant and tag != .tool_call) continue;
        const line = try source.line(at);
        if (mem.find(u8, line, escaped) == null) continue;
        const record = try Journal.parseRecord(scratch, tag, line);
        if (!makesCall(&record, call_id)) continue;
        for (try query.entries_of(scratch, &record)) |entry| {
            if (entry.kind != .tool_call or !mem.eql(u8, entry.call_id, call_id)) continue;
            return if (query.tool) |tool| isTool(scratch, entry.tool, tool) else true;
        }
        return false;
    }
    return query.tool == null;
}

fn makesCall(record: *const Journal.Record, call_id: []const u8) bool {
    return switch (record.*) {
        .tool_call => |*call| mem.eql(u8, call.call_id, call_id),
        .assistant => |*assistant| for (assistant.calls) |*call| {
            if (mem.eql(u8, call.id, call_id)) break true;
        } else false,
        else => false,
    };
}

fn ownHit(arena: Allocator, hit: Hit, scope: Scope) Allocator.Error!Hit {
    var owned = hit;
    owned.agent = scope.agent;
    owned.call_id = if (scope.child and hit.call_id.len > 0)
        try arena.print("{s}/{s}", .{ scope.agent, hit.call_id })
    else
        try arena.dupe(u8, hit.call_id);
    owned.snippet = .{
        .before = try arena.dupe(u8, hit.snippet.before),
        .match = try arena.dupe(u8, hit.snippet.match),
        .after = try arena.dupe(u8, hit.snippet.after),
    };
    return owned;
}

const Range = struct { start: usize, len: usize };

const snippet_before_bytes = 40;
const snippet_after_bytes = 80;

fn snippetOf(arena: Allocator, text: []const u8, match: Range) Allocator.Error!Snippet {
    const end = match.start + match.len;
    var start = match.start -| snippet_before_bytes;
    while (start < match.start and text[start] & 0xC0 == 0x80) start += 1;
    const rest = text[end..];
    const kept = content.cut(rest, snippet_after_bytes);
    return .{
        .before = try oneLine(arena, if (start > 0) "…" else "", text[start..match.start], ""),
        .match = try arena.dupe(u8, text[match.start..end]),
        .after = try oneLine(arena, "", rest[0..kept], if (kept < rest.len) "…" else ""),
    };
}

/// `text` between `head` and `tail`, with each run of whitespace as one space.
fn oneLine(arena: Allocator, head: []const u8, text: []const u8, tail: []const u8) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = try .initCapacity(arena, head.len + text.len + tail.len);
    out.appendSliceAssumeCapacity(head);
    var in_space = false;
    for (text) |byte| {
        const space = std.ascii.isWhitespace(byte);
        if (!space) out.appendAssumeCapacity(byte) else if (!in_space) out.appendAssumeCapacity(' ');
        in_space = space;
    }
    out.appendSliceAssumeCapacity(tail);
    return out.items;
}

/// Merges the hits of several transcripts into one page. Each scan needs a
/// limit above the page's, which shows whether hits remain.
pub const Pages = struct {
    arena: Allocator,
    limit: u32,
    merged: []const Merged = &.{},
    scans: std.ArrayList(Scan) = .empty,

    const Merged = struct { hit: Hit, place: Position, number: u32 };

    const Scan = struct { number: u32, start: Position, count: usize };

    /// Adds the hits of agent `number`. Hits of one agent keep their order.
    pub fn add(self: *Pages, number: u32, found: Found) Allocator.Error!void {
        assert(found.hits.len == found.places.len);
        assert(found.hits.len <= self.limit + 1);
        try self.scans.append(self.arena, .{ .number = number, .start = found.start, .count = found.hits.len });
        if (found.hits.len == 0) return;
        const old = self.merged;
        const merged = try self.arena.alloc(Merged, @min(old.len + found.hits.len, self.limit + 1));
        var from_old: usize = 0;
        var from_new: usize = 0;
        for (merged) |*slot| {
            const take_old = from_new == found.hits.len or
                (from_old < old.len and old[from_old].hit.time >= found.hits[from_new].time);
            if (take_old) {
                slot.* = old[from_old];
                from_old += 1;
            } else {
                slot.* = .{ .hit = found.hits[from_new], .place = found.places[from_new], .number = number };
                from_new += 1;
            }
        }
        self.merged = merged;
    }

    /// The page, with a cursor when hits remain.
    pub fn result(self: *Pages) Allocator.Error!protocol.SearchResult {
        const page = self.merged[0..@min(self.merged.len, self.limit)];
        const hits = try self.arena.alloc(Hit, page.len);
        for (hits, page) |*hit, merged| hit.* = merged.hit;
        if (self.merged.len <= self.limit) return .{ .hits = hits };

        var cursor: Io.Writer.Allocating = .init(self.arena);
        for (self.scans.items) |scanned| {
            var position = scanned.start;
            var returned: usize = 0;
            for (page) |merged| if (merged.number == scanned.number) {
                position = merged.place;
                returned += 1;
            };
            if (returned == scanned.count) continue;
            const separator: []const u8 = if (cursor.written().len > 0) "," else "";
            cursor.writer.print("{s}{d}:{d}.{d}.{d}", .{
                separator,
                scanned.number,
                position.record,
                position.entry,
                position.match,
            }) catch return error.OutOfMemory;
        }
        return .{ .hits = hits, .cursor = cursor.written() };
    }
};

/// Where the next page starts in each transcript that has hits left.
pub const Cursor = struct {
    starts: []const Start,

    pub const Start = struct { number: u32, position: Position };

    pub fn parse(arena: Allocator, text: []const u8) error{ Invalid, OutOfMemory }!Cursor {
        var starts: std.ArrayList(Start) = .empty;
        var items = mem.splitScalar(u8, text, ',');
        while (items.next()) |item| {
            const number, const position = mem.cutScalar(u8, item, ':') orelse return error.Invalid;
            const record, const rest = mem.cutScalar(u8, position, '.') orelse return error.Invalid;
            const entry, const match = mem.cutScalar(u8, rest, '.') orelse return error.Invalid;
            try starts.append(arena, .{
                .number = try parseDigits(u32, number),
                .position = .{
                    .record = try parseDigits(u64, record),
                    .entry = try parseDigits(u32, entry),
                    .match = try parseDigits(u32, match),
                },
            });
        }
        return .{ .starts = starts.items };
    }

    fn parseDigits(comptime T: type, text: []const u8) error{Invalid}!T {
        for (text) |byte| if (!std.ascii.isDigit(byte)) return error.Invalid;
        return std.fmt.parseInt(T, text, 10) catch error.Invalid;
    }

    /// Where the page starts for agent `number`. Null when it has no hits left.
    pub fn of(self: Cursor, number: u32) ?Position {
        return for (self.starts) |start| {
            if (start.number == number) break start.position;
        } else null;
    }
};

const testing = std.testing;

const header_line = "{\"type\":\"session\",\"version\":1,\"id\":\"\",\"cwd\":\"/w\",\"time\":0}\n";

fn journalText(arena: Allocator, records: []const Journal.Record) ![]const u8 {
    var out: Io.Writer.Allocating = .init(arena);
    try out.writer.writeAll(header_line);
    for (records) |record| {
        switch (record) {
            inline else => |payload| try std.json.Stringify.value(payload, .{}, &out.writer),
        }
        try out.writer.writeByte('\n');
    }
    return out.written();
}

fn textBody(comptime text: []const u8) content.Body {
    return comptime &.{.{ .bundle = .{ .entries = &.{.{ .mime = "text/plain", .value = .{ .text = text } }} } }};
}

const sample = [_]Journal.Record{
    .{ .user = .{ .id = 0, .parent = null, .time = 10, .text = "Fix the Timeout in\nthe parser" } },
    .{ .assistant = .{
        .id = 1,
        .parent = 0,
        .time = 20,
        .model = "m",
        .text = "I will run the tests",
        .thinking = "the timeout is likely in the lexer",
        .calls = &.{
            .{
                .id = "c1",
                .name = "bash",
                .args = "{}",
                .shown = .{ .view = .{ .summary = .{ .text = "zig build test" } } },
            },
            .{ .id = "c2", .name = "quiet", .args = "{\"a\":\"timeout\"}", .shown = .nothing },
            .{ .id = "c3", .name = "docs__find", .args = "{\"q\":\"timeout\"}" },
        },
    } },
    .{ .tool_result = .{
        .id = 2,
        .parent = 1,
        .time = 30,
        .call_id = "c1",
        .is_error = false,
        .parts = textBody("error: timeout after 5s"),
    } },
    .{ .tool_result = .{
        .id = 3,
        .parent = 2,
        .time = 31,
        .call_id = "c2",
        .is_error = false,
        .parts = textBody("a hidden timeout"),
    } },
    .{ .tool_result = .{
        .id = 4,
        .parent = 3,
        .time = 32,
        .call_id = "c3",
        .is_error = false,
        .parts = textBody("path \"C:\\tmp\""),
    } },
    .{ .post = .{ .id = 5, .parent = 4, .time = 40, .text = "timeout for the user", .visibility = .user } },
    .{ .post = .{ .id = 6, .parent = 5, .time = 41, .text = "timeout for the agent", .visibility = .agent } },
    .{ .compaction = .{
        .id = 7,
        .parent = 6,
        .time = 50,
        .summary = "a timeout was fixed",
        .kept = 0,
        .tokens_before = 9,
        .tokens_after = 1,
        .model = "m",
    } },
};

fn expectKinds(expected: []const Kind, hits: []const Hit) !void {
    var kinds: [32]Kind = undefined;
    for (hits, kinds[0..hits.len]) |hit, *kind| kind.* = hit.kind;
    try testing.expectEqualSlices(Kind, expected, kinds[0..hits.len]);
}

fn scanSample(arena: Allocator, query: Query) ![]const Hit {
    const text = try journalText(arena, &sample);
    const found = try scanText(testing.allocator, arena, text, &query, .{ .agent = "s", .limit = 32 });
    return found.hits;
}

test "a search finds the shown entries that contain the text, latest first" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const hits = try scanSample(arena_state.allocator(), .{ .text = "TIMEOUT" });
    try expectKinds(&.{ .post, .tool_result, .tool_call, .thinking, .user_message }, hits);
    try testing.expectEqualDeep(Hit{
        .agent = "s",
        .kind = .tool_result,
        .time = 30,
        .call_id = "c1",
        .snippet = .{ .before = "error: ", .match = "timeout", .after = " after 5s" },
        .id = 2,
    }, hits[1]);
    try testing.expectEqualStrings("Timeout", hits[4].snippet.match);
    try testing.expectEqualStrings(" in the parser", hits[4].snippet.after);
}

test "each match in an entry is a hit, and pages can split an entry" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const text = try journalText(arena, &.{.{ .user = .{
        .id = 0,
        .parent = null,
        .time = 5,
        .text = "one test, two tests, three testers",
    } }});
    for (1..5) |limit| {
        var seen: std.ArrayList(u8) = .empty;
        var cursor: ?Cursor = null;
        for (0..5) |_| {
            var pages: Pages = .{ .arena = arena, .limit = @intCast(limit) };
            const before = if (cursor) |from| from.of(0) else null;
            try pages.add(0, try scanText(testing.allocator, arena, text, &.{ .text = "TEST" }, .{
                .agent = "s",
                .before = before,
                .limit = @intCast(limit + 1),
            }));
            const page = try pages.result();
            for (page.hits) |hit| try seen.print(arena, "{s}|", .{hit.snippet.after});
            cursor = try .parse(arena, page.cursor orelse break);
        } else return error.TooManyPages;
        try testing.expectEqualStrings("ers|s, three testers|, two tests, three testers|", seen.items);
    }
}

test "a search without text finds every shown entry of the selected kinds" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try expectKinds(&.{
        .compaction,   .post,      .tool_result, .tool_result,
        .tool_call,    .tool_call, .reply,       .thinking,
        .user_message,
    }, try scanSample(arena, .{}));
    const prompts = try scanSample(arena, .{ .kinds = .initOne(.user_message) });
    try expectKinds(&.{.user_message}, prompts);
    try testing.expectEqualDeep(Snippet{ .after = "Fix the Timeout in the parser" }, prompts[0].snippet);
}

test "a search finds text that JSON escapes" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try expectKinds(&.{.tool_result}, try scanSample(arena, .{ .text = "\"c:\\TMP\"" }));
    try expectKinds(&.{.user_message}, try scanSample(arena, .{ .text = "in\nthe" }));
}

test "a tool filter finds the calls and results of that tool" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const bash = try scanSample(arena, .{ .tool = "bash" });
    try expectKinds(&.{ .tool_result, .tool_call }, bash);
    for (bash) |hit| try testing.expectEqualStrings("c1", hit.call_id);
    const docs = try scanSample(arena, .{ .tool = "docs.find" });
    try expectKinds(&.{ .tool_result, .tool_call }, docs);
    try expectKinds(&.{}, try scanSample(arena, .{ .tool = "quiet" }));
}

test "a time range includes its start and excludes its end" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const hits = try scanSample(arena_state.allocator(), .{ .since = 30, .until = 40 });
    try expectKinds(&.{ .tool_result, .tool_result }, hits);
}

test "a search leaves out result parts that only the model reads" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const text = try journalText(arena, &.{.{ .tool_result = .{
        .id = 0,
        .parent = null,
        .time = 1,
        .call_id = "c1",
        .is_error = false,
        .parts = &.{
            .{ .audience = .model_only, .bundle = textBody("for the model")[0].bundle },
            .{ .audience = .ui_only, .bundle = textBody("for the UI")[0].bundle },
        },
    } }});
    const scope: Scope = .{ .agent = "s", .limit = 9 };
    const model = try scanText(testing.allocator, arena, text, &.{ .text = "for the model" }, scope);
    try testing.expectEqual(0, model.hits.len);
    const ui = try scanText(testing.allocator, arena, text, &.{ .text = "for the ui" }, scope);
    try testing.expectEqual(1, ui.hits.len);
}

test "a file and its text have the same hits" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const io = testing.io;
    var tmp: helpers.TempDir = try .init(io);
    defer tmp.cleanup();
    var records: std.ArrayList(Journal.Record) = .empty;
    const long = try arena.alloc(u8, chunk_bytes / 3);
    @memset(long, 'x');
    for (0..10) |i| {
        const id: u32 = @intCast(i);
        try records.append(arena, .{ .user = .{
            .id = id,
            .parent = if (id > 0) id - 1 else null,
            .time = id,
            .text = try arena.print("needle {d} {s}", .{ id, long[0 .. long.len - i * 100] }),
        } });
    }
    const text = try journalText(arena, records.items);
    try tmp.dir.writeFile(io, .{ .sub_path = "j", .data = text });
    const file = try tmp.dir.openFile(io, "j", .{});
    defer file.close(io);
    const query: Query = .{ .text = "needle" };
    const scope: Scope = .{ .agent = "s", .limit = 20 };
    const from_text = try scanText(testing.allocator, arena, text, &query, scope);
    const from_file = try scanFile(testing.allocator, arena, io, file, &query, scope);
    try testing.expectEqual(10, from_file.hits.len);
    try testing.expectEqualDeep(from_text, from_file);
}

test "a snippet shortens long text at character boundaries" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const around: [200]u8 = @bitCast(@as([100][2]u8, @splat("é".*)));
    const text = try arena.print("{s}x needle y{s}", .{ around, around });
    const snippet = try snippetOf(arena, text, .{ .start = 202, .len = 6 });
    try testing.expectEqualStrings("needle", snippet.match);
    try testing.expect(std.unicode.utf8ValidateSlice(snippet.before));
    try testing.expect(std.unicode.utf8ValidateSlice(snippet.after));
    try testing.expectStringStartsWith(snippet.before, "…é");
    try testing.expectStringEndsWith(snippet.after, "é…");
}

test "pages over several transcripts hold each hit once" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const root = try journalText(arena, &sample);
    const child = try journalText(arena, sample[0..3]);
    for (1..12) |limit| {
        var seen: std.ArrayList(Hit) = .empty;
        var cursor: ?Cursor = null;
        for (0..20) |_| {
            var pages: Pages = .{ .arena = arena, .limit = @intCast(limit) };
            for ([_][]const u8{ root, child }, 0..) |text, number| {
                const before = if (cursor) |from| from.of(@intCast(number)) orelse continue else null;
                try pages.add(@intCast(number), try scanText(testing.allocator, arena, text, &.{}, .{
                    .agent = if (number == 0) "s" else "s/1",
                    .child = number > 0,
                    .before = before,
                    .limit = @intCast(limit + 1),
                }));
            }
            const page = try pages.result();
            try testing.expect(page.hits.len <= limit);
            try seen.appendSlice(arena, page.hits);
            cursor = try .parse(arena, page.cursor orelse break);
            try testing.expectEqual(limit, page.hits.len);
        } else return error.TooManyPages;
        try testing.expectEqual(9 + 6, seen.items.len);
        for (seen.items[1..], seen.items[0 .. seen.items.len - 1]) |later, earlier| {
            try testing.expect(later.time <= earlier.time);
        }
        for (seen.items, 0..) |hit, i| for (seen.items[0..i]) |other| {
            try testing.expect(!std.meta.eql(hit.kind, other.kind) or hit.time != other.time or
                !mem.eql(u8, hit.agent, other.agent) or !mem.eql(u8, hit.call_id, other.call_id));
        };
    }
}

test "a cursor that search did not make is invalid" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    for ([_][]const u8{ "", "1", "1:2", "1:2.", "1:2.3", "x:1.2.0", "1:2.3.0,", "-1:2.3.0", "1:2.3.0 " }) |text| {
        try testing.expectError(error.Invalid, Cursor.parse(arena_state.allocator(), text));
    }
    const cursor: Cursor = try .parse(arena_state.allocator(), "0:12.3.2,4:5.0.0");
    try testing.expectEqual(Position{ .record = 12, .entry = 3, .match = 2 }, cursor.of(0).?);
    try testing.expectEqual(null, cursor.of(1));
}

test "a set latch stops a scan" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var abort: Latch = .{};
    abort.set(testing.io);
    const text = try journalText(arena, &sample);
    try testing.expectError(error.Canceled, scanText(testing.allocator, arena, text, &.{}, .{
        .agent = "s",
        .limit = 9,
        .abort = &abort,
    }));
}
