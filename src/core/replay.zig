//! The messages that replay a session to a UI.

const std = @import("std");
const Allocator = std.mem.Allocator;

const CountingAllocator = @import("../base/CountingAllocator.zig");
const content = @import("../protocol/content.zig");
const protocol = @import("../protocol/protocol.zig");
const wire = @import("../protocol/wire.zig");
const Journal = @import("../session/Journal.zig");

const RecordTag = std.meta.Tag(Journal.Record);

/// Soft byte budget per replay page so bursts of large artifacts stay below the
/// outbox limit. Always includes at least the final turn so pagination advances.
pub const default_page_bytes: usize = 4 << 20;

/// Optional context for artifact hydration and replay page sizing.
pub const Options = struct {
    io: ?std.Io = null,
    dir: ?std.Io.Dir = null,
    session_id: []const u8 = "",
    /// Agent wire-id prefix for child agent call ids (`"{prefix}/{id}"`), or empty for root.
    call_id_prefix: []const u8 = "",
    page_bytes: usize = default_page_bytes,
    /// Whether a reply comes as `reply_started` and deltas or as one `reply`.
    stream: bool = true,
};

/// Replays a page of records directly from an open journal file without reading
/// the entire file into memory. Indexes record offsets with a fixed buffer, then
/// reads and parses only the display records inside the requested window.
pub fn fromFile(
    gpa: Allocator,
    io: std.Io,
    file: std.Io.File,
    before: ?u64,
    limit: ?u32,
    options: Options,
    sink: anytype,
) !?u64 {
    if (limit) |n| if (n == 0) return null;
    var index_arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer index_arena_state.deinit();
    const index_arena = index_arena_state.allocator();
    const index = try Journal.readFileIndex(gpa, index_arena, io, file);

    const end: usize = if (before) |b| @intCast(@min(b, index.branch.len)) else index.branch.len;
    var start: usize = computeStart(Journal.FileLineRef, index.branch, end, limit);
    std.debug.assert(start <= end);
    std.debug.assert(end <= index.branch.len);

    var line_arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer line_arena_state.deinit();
    if (options.page_bytes > 0 and start < end) {
        start = try clampStartForBytes(
            Journal.FileLineRef,
            index.branch,
            start,
            end,
            options.page_bytes,
            FileTurnReader{ .gpa = gpa, .io = io, .file = file, .arena = &line_arena_state },
        );
    }

    var hidden: std.ArrayList([]const u8) = .empty;
    const window = index.branch[start..end];
    if (window.len > 0) {
        const first_offset = window[0].offset;
        const last = window[window.len - 1];
        const span_end = last.offset + last.len;
        const can_batch = span_end >= first_offset and (span_end - first_offset) <= (4 << 20);
        if (can_batch) {
            const span_len: usize = @intCast(span_end - first_offset);
            const buf = try gpa.alloc(u8, span_len);
            defer gpa.free(buf);
            const got = try file.readPositionalAll(io, buf, first_offset);
            if (got < span_len) return error.Invalid;
            for (window) |entry| {
                if (!isDisplayRecord(@TypeOf(entry), entry)) continue;
                defer _ = line_arena_state.reset(.retain_capacity);
                std.debug.assert(entry.offset >= first_offset);
                std.debug.assert(entry.offset + entry.len <= span_end);
                const rel: usize = @intCast(entry.offset - first_offset);
                const line = buf[rel .. rel + entry.len];
                const record = try Journal.parseRecord(line_arena_state.allocator(), entry.tag, line);
                try emitRecord(gpa, index_arena, io, options, &record, &hidden, sink);
            }
        } else {
            var line_buf: std.ArrayList(u8) = .empty;
            defer line_buf.deinit(gpa);
            for (window) |entry| {
                if (!isDisplayRecord(@TypeOf(entry), entry)) continue;
                defer _ = line_arena_state.reset(.retain_capacity);
                try line_buf.resize(gpa, entry.len);
                const got = try file.readPositionalAll(io, line_buf.items, entry.offset);
                if (got < entry.len) return error.Invalid;
                const record = try Journal.parseRecord(line_arena_state.allocator(), entry.tag, line_buf.items);
                try emitRecord(gpa, index_arena, io, options, &record, &hidden, sink);
            }
        }
    }

    return if (start > 0) @as(u64, @intCast(start)) else null;
}

/// Replays a page of records directly from raw JSONL session text, parsing
/// only the display records inside the requested window. Returns the next
/// `before` cursor, or null when no earlier display records remain.
pub fn fromText(
    gpa: Allocator,
    text: []const u8,
    before: ?u64,
    limit: ?u32,
    options: Options,
    sink: anytype,
) !?u64 {
    if (limit) |n| if (n == 0) return null;
    var index_arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer index_arena_state.deinit();
    const index_arena = index_arena_state.allocator();
    const index = try Journal.readIndex(index_arena, text);

    const end: usize = if (before) |b| @intCast(@min(b, index.branch.len)) else index.branch.len;
    var start: usize = computeStart(Journal.LineRef, index.branch, end, limit);
    std.debug.assert(start <= end);
    std.debug.assert(end <= index.branch.len);

    var line_arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer line_arena_state.deinit();
    if (options.page_bytes > 0 and start < end) {
        start = try clampStartForBytes(
            Journal.LineRef,
            index.branch,
            start,
            end,
            options.page_bytes,
            TextTurnReader{ .arena = &line_arena_state },
        );
    }

    var hidden: std.ArrayList([]const u8) = .empty;
    for (index.branch[start..end]) |entry| {
        if (!isDisplayRecord(@TypeOf(entry), entry)) continue;
        defer _ = line_arena_state.reset(.retain_capacity);
        const record = try Journal.parseRecord(line_arena_state.allocator(), entry.tag, entry.line);
        try emitRecord(gpa, index_arena, options.io, options, &record, &hidden, sink);
    }

    return if (start > 0) @as(u64, @intCast(start)) else null;
}

/// Turns records in `file.path` before `before` (or through the end when null)
/// into UI messages, taking the last `limit` display records and extending
/// back to the enclosing turn boundary so tool results stay paired with their
/// calls. Returns the next `before` cursor, or null when no earlier display
/// records remain.
pub fn messages(
    gpa: Allocator,
    arena: Allocator,
    file: *const Journal.File,
    before: ?u64,
    limit: ?u32,
    sink: anytype,
) !?u64 {
    if (limit) |n| if (n == 0) return null;
    const end: usize = if (before) |b| @intCast(@min(b, file.path.len)) else file.path.len;
    const start: usize = computeStart(Journal.Record, file.path, end, limit);
    std.debug.assert(start <= end);
    std.debug.assert(end <= file.path.len);

    var hidden: std.ArrayList([]const u8) = .empty;
    for (file.path[start..end]) |*record| {
        try emitRecord(gpa, arena, null, .{}, record, &hidden, sink);
    }

    return if (start > 0) @as(u64, @intCast(start)) else null;
}

fn emitRecord(
    gpa: Allocator,
    arena: Allocator,
    io: ?std.Io,
    options: Options,
    record: *const Journal.Record,
    hidden: *std.ArrayList([]const u8),
    sink: anytype,
) !void {
    switch (record.*) {
        .user => |*user| {
            if (user.from) |from| return sendPost(gpa, sink, .{
                .id = user.id,
                .parent = user.parent,
                .time = user.time,
                .text = user.text,
                .origin = .agent,
                .from = from,
            });
            const text = try gpa.dupe(u8, user.text);
            errdefer gpa.free(text);
            const images = try Journal.hydrateUserImages(gpa, io, options.dir, options.session_id, user);
            sink.send(.{ .user_message = .{ .text = text, .images = images, .time = user.time } });
        },
        .assistant => |*assistant| {
            if (options.stream) {
                sink.send(.{ .reply_started = .{ .time = assistant.time } });
                if (assistant.thinking.len > 0) sink.send(.{ .thinking_delta = try gpa.dupe(u8, assistant.thinking) });
                if (assistant.text.len > 0) sink.send(.{ .text_delta = try gpa.dupe(u8, assistant.text) });
            } else {
                sink.send(.{ .reply = try wire.own(@FieldType(protocol.Message, "reply"), gpa, .{
                    .time = assistant.time,
                    .thinking = assistant.thinking,
                    .text = assistant.text,
                }) });
            }
            for (assistant.calls) |*call| {
                const raw: Journal.Assistant.Shown = .{ .view = .{ .summary = .{ .text = call.args } } };
                const shown = switch (call.shown orelse raw) {
                    .view => |view| view,
                    .nothing => {
                        try hidden.append(arena, try arena.dupe(u8, call.id));
                        continue;
                    },
                };
                const wire_id = try scopedId(arena, options.call_id_prefix, call.id);
                sink.send(.{ .tool_call = try wire.own(@FieldType(protocol.Message, "tool_call"), gpa, .{
                    .id = wire_id,
                    .name = shown.name orelse call.name,
                    .icon = shown.icon,
                    .summary = shown.summary,
                    .body = shown.body,
                }) });
            }
        },
        .tool_result => |*result| {
            for (hidden.items) |id| {
                if (std.mem.eql(u8, id, result.call_id)) return;
            }
            const wire_id = try scopedId(arena, options.call_id_prefix, result.call_id);
            if (result.artifacts.len > 0) {
                const hydrated = try Journal.hydrateToolResultParts(
                    gpa,
                    io,
                    options.dir,
                    options.session_id,
                    result,
                );
                errdefer content.deinitBody(gpa, hydrated);
                const call_id = try gpa.dupe(u8, wire_id);
                errdefer gpa.free(call_id);
                const summary = try wire.own(content.Block, gpa, result.summary);
                sink.send(.{ .tool_result = .{
                    .call_id = call_id,
                    .is_error = result.is_error,
                    .summary = summary,
                    .body = hydrated,
                    .time = result.time,
                    .elapsed_ms = result.elapsed_ms,
                } });
                return;
            }
            const ui_body = try filterUiParts(arena, result.parts, 0);
            sink.send(.{ .tool_result = try wire.own(@FieldType(protocol.Message, "tool_result"), gpa, .{
                .call_id = wire_id,
                .is_error = result.is_error,
                .summary = result.summary,
                .body = ui_body,
                .time = result.time,
                .elapsed_ms = result.elapsed_ms,
            }) });
        },
        .tool_call => |*call| switch (call.shown) {
            .nothing => try hidden.append(arena, try arena.dupe(u8, call.call_id)),
            .view => |view| {
                const wire_id = try scopedId(arena, options.call_id_prefix, call.call_id);
                const wire_parent = if (call.parent_call_id) |parent_id|
                    try scopedId(arena, options.call_id_prefix, parent_id)
                else
                    null;
                sink.send(.{ .tool_call = try wire.own(@FieldType(protocol.Message, "tool_call"), gpa, .{
                    .id = wire_id,
                    .parent = wire_parent,
                    .name = view.name orelse call.name,
                    .icon = view.icon,
                    .summary = view.summary,
                    .body = view.body,
                }) });
            },
        },
        .event => |*event| try sendPost(gpa, sink, Journal.eventPost(event.*)),
        .post => |*post| try sendPost(gpa, sink, post.*),
        .display => |*disp| {
            const hydrated = try Journal.hydrateDisplayParts(gpa, io, options.dir, options.session_id, disp.parts);
            if (hydrated.len == 0) {
                content.deinitBody(gpa, hydrated);
                return;
            }
            sink.send(.{ .display = .{ .parts = hydrated, .time = disp.time } });
        },
        .compaction => |*done| sink.send(.{ .compaction = .{
            .tokens_before = done.tokens_before,
            .tokens_after = done.tokens_after,
            .elapsed_ms = done.elapsed_ms,
        } }),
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
        => {},
    }
}

fn sendPost(gpa: Allocator, sink: anytype, post: Journal.Post) !void {
    if (!post.isShown()) return;
    sink.send(.{ .post = try wire.own(@FieldType(protocol.Message, "post"), gpa, .{
        .name = post.name,
        .text = post.text,
        .origin = post.origin,
        .from_agent = post.from,
        .time = post.time,
    }) });
}

fn scopedId(arena: Allocator, prefix: []const u8, id: []const u8) Allocator.Error![]const u8 {
    if (prefix.len == 0 or id.len == 0) return id;
    return arena.print("{s}/{s}", .{ prefix, id });
}

fn isDisplayRecord(comptime T: type, item: T) bool {
    if (!isShown(T, item)) return false;
    return switch (tagOf(T, item)) {
        .user, .assistant, .tool_call, .tool_result, .event, .display, .compaction, .post => true,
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
        => false,
    };
}

fn isTurnBoundary(comptime T: type, item: T) bool {
    if (!isShown(T, item)) return false;
    return switch (tagOf(T, item)) {
        .user, .assistant, .event, .compaction, .post => true,
        .tool_call,
        .tool_result,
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
        => false,
    };
}

fn filterUiParts(arena: Allocator, parts: content.Body, depth: usize) Allocator.Error!content.Body {
    if (parts.len == 0 or depth >= content.max_depth) return &.{};
    var kept: std.ArrayList(content.Part) = .empty;
    for (parts) |part| {
        if (!part.audience.ui()) continue;
        var shown = part;
        shown.audience = .both;
        shown.parts = if (part.parts.len > 0)
            try filterUiParts(arena, part.parts, depth + 1)
        else
            &.{};
        try kept.append(arena, shown);
    }
    return kept.items;
}

fn artifactWireBytes(mime: []const u8, bytes: u64) usize {
    const raw: usize = @intCast(@min(bytes, content.max_image_bytes));
    return if (Journal.isBinaryArtifactMime(mime)) (raw * 4) / 3 + 4 else raw;
}

fn displayArtifactWireBytes(disp: Journal.Display) usize {
    return displayPartSliceArtifactWireBytes(disp.parts, 0);
}

fn displayPartSliceArtifactWireBytes(parts: []const Journal.Display.Part, depth: usize) usize {
    if (depth >= content.max_depth) return 0;
    var total: usize = 0;
    for (parts) |part| {
        for (part.artifacts) |art| total +|= artifactWireBytes(art.mime, art.bytes);
        if (part.parts.len > 0) total +|= displayPartSliceArtifactWireBytes(part.parts, depth + 1);
    }
    return total;
}

fn recordArtifactWireBytes(arena: Allocator, tag: std.meta.Tag(Journal.Record), line: []const u8) !usize {
    return switch (tag) {
        .display => displayArtifactWireBytes((try Journal.parseRecord(arena, .display, line)).display),
        .user => if (std.mem.find(u8, line, "\"artifacts\":[") != null) blk: {
            const rec = try Journal.parseRecord(arena, .user, line);
            var total: usize = 0;
            for (rec.user.artifacts) |art| total +|= artifactWireBytes(art.mime, art.bytes);
            break :blk total;
        } else 0,
        .tool_result => if (std.mem.find(u8, line, "\"artifacts\":[") != null) blk: {
            const rec = try Journal.parseRecord(arena, .tool_result, line);
            var total: usize = 0;
            for (rec.tool_result.artifacts) |art| total +|= artifactWireBytes(art.mime, art.bytes);
            break :blk total;
        } else 0,
        else => 0,
    };
}

const FileTurnReader = struct {
    gpa: Allocator,
    io: std.Io,
    file: std.Io.File,
    arena: *std.heap.ArenaAllocator,

    fn entryBytes(self: FileTurnReader, line_buf: *std.ArrayList(u8), entry: Journal.FileLineRef) !usize {
        var bytes: usize = entry.len;
        if (entry.tag == .display or entry.tag == .user or entry.tag == .tool_result) {
            defer _ = self.arena.reset(.retain_capacity);
            try line_buf.resize(self.gpa, entry.len);
            const got = try self.file.readPositionalAll(self.io, line_buf.items, entry.offset);
            if (got < entry.len) return error.Invalid;
            bytes +|= try recordArtifactWireBytes(self.arena.allocator(), entry.tag, line_buf.items);
        }
        return bytes;
    }
};

const TextTurnReader = struct {
    arena: *std.heap.ArenaAllocator,

    fn entryBytes(self: TextTurnReader, _: *std.ArrayList(u8), entry: Journal.LineRef) !usize {
        var bytes: usize = entry.line.len;
        if (entry.tag == .display or entry.tag == .user or entry.tag == .tool_result) {
            defer _ = self.arena.reset(.retain_capacity);
            bytes +|= try recordArtifactWireBytes(self.arena.allocator(), entry.tag, entry.line);
        }
        return bytes;
    }
};

fn clampStartForBytes(
    comptime T: type,
    branch: []const T,
    start: usize,
    end: usize,
    budget: usize,
    reader: anytype,
) !usize {
    var line_buf: std.ArrayList(u8) = .empty;
    defer if (@hasField(@TypeOf(reader), "gpa")) line_buf.deinit(reader.gpa);
    var total: usize = 0;
    var kept_start = end;
    var cursor = end;
    while (cursor > start) {
        var turn_start = cursor - 1;
        while (turn_start > start and !isTurnBoundary(T, branch[turn_start])) {
            turn_start -= 1;
        }
        var turn_bytes: usize = 0;
        for (branch[turn_start..cursor]) |entry| {
            if (!isDisplayRecord(@TypeOf(entry), entry)) continue;
            turn_bytes +|= try reader.entryBytes(&line_buf, entry);
        }
        if (turn_bytes > 0 and kept_start < end and total +| turn_bytes > budget) break;
        total +|= turn_bytes;
        kept_start = turn_start;
        cursor = turn_start;
    }
    if (kept_start > 0) {
        const has_earlier = for (branch[0..kept_start]) |entry| {
            if (isDisplayRecord(@TypeOf(entry), entry)) break true;
        } else false;
        if (!has_earlier) return 0;
    }
    return kept_start;
}

fn isShown(comptime T: type, item: T) bool {
    if (T == Journal.LineRef or T == Journal.FileLineRef) return item.shown;
    return switch (item) {
        .post => |post| post.isShown(),
        .event => |event| Journal.eventPost(event).isShown(),
        else => true,
    };
}

fn tagOf(comptime T: type, item: T) RecordTag {
    return if (T == Journal.LineRef or T == Journal.FileLineRef) item.tag else std.meta.activeTag(item);
}

fn computeStart(comptime T: type, path: []const T, end: usize, limit: ?u32) usize {
    std.debug.assert(end <= path.len);
    const max_records = limit orelse return 0;
    std.debug.assert(max_records > 0);
    if (end == 0) return 0;

    var idx = end;
    var count: u32 = 0;
    while (idx > 0 and count < max_records) {
        idx -= 1;
        if (isDisplayRecord(T, path[idx])) count += 1;
    }
    // Extend back to the enclosing turn boundary so tool_call and tool_result
    // records always follow the assistant turn that issued them.
    while (idx > 0 and !isTurnBoundary(T, path[idx])) {
        idx -= 1;
    }
    // If only metadata records precede `idx`, start at 0 so the caller gets a null cursor.
    for (path[0..idx]) |rec| {
        if (isDisplayRecord(T, rec)) return idx;
    }
    return 0;
}

const testing = std.testing;

test "messages paginates on turn boundaries without orphaning tool results" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const path = [_]Journal.Record{
        .{ .cwd = .{ .id = 1, .parent = null, .time = 0, .cwd = "/tmp" } },
        .{ .user = .{ .id = 2, .parent = 1, .text = "u1", .time = 1 } },
        .{ .assistant = .{ .id = 3, .parent = 2, .model = "m", .text = "a1", .time = 2 } },
        .{ .user = .{ .id = 4, .parent = 3, .text = "u2", .time = 3 } },
        .{ .assistant = .{
            .id = 5,
            .parent = 4,
            .model = "m",
            .text = "",
            .time = 4,
            .calls = &.{.{ .id = "c1", .name = "read", .args = "{}" }},
        } },
        .{ .tool_result = .{ .id = 6, .parent = 5, .call_id = "c1", .is_error = false, .time = 5, .parts = &.{} } },
        .{ .assistant = .{ .id = 7, .parent = 6, .model = "m", .text = "a2", .time = 6 } },
    };
    const file: Journal.File = .{
        .id = "s",
        .path = &path,
        .used = .{},
        .last_request = null,
        .leaf = 7,
        .valid_len = 0,
    };

    const Collector = struct {
        const Self = @This();
        gpa: Allocator,
        items: std.ArrayList(protocol.Message) = .empty,

        pub fn send(self: *Self, msg: protocol.Message) void {
            self.items.append(self.gpa, msg) catch unreachable;
        }

        fn deinit(self: *Self) void {
            for (self.items.items) |m| m.deinit(self.gpa);
            self.items.deinit(self.gpa);
            self.* = undefined;
        }
    };

    var zero: Collector = .{ .gpa = testing.allocator };
    defer zero.deinit();
    try testing.expectEqual(@as(?u64, null), try messages(testing.allocator, arena, &file, null, 0, &zero));
    try testing.expectEqual(@as(usize, 0), zero.items.items.len);

    var page1: Collector = .{ .gpa = testing.allocator };
    defer page1.deinit();
    const cursor1 = try messages(testing.allocator, arena, &file, null, 2, &page1);
    try testing.expectEqual(@as(?u64, 4), cursor1);
    try testing.expectEqual(@as(usize, 5), page1.items.items.len);
    try testing.expectEqual(.reply_started, std.meta.activeTag(page1.items.items[0]));
    try testing.expectEqual(.tool_call, std.meta.activeTag(page1.items.items[1]));
    try testing.expectEqual(.tool_result, std.meta.activeTag(page1.items.items[2]));
    try testing.expectEqual(.reply_started, std.meta.activeTag(page1.items.items[3]));
    try testing.expectEqual(.text_delta, std.meta.activeTag(page1.items.items[4]));

    var page2: Collector = .{ .gpa = testing.allocator };
    defer page2.deinit();
    const cursor2 = try messages(testing.allocator, arena, &file, cursor1, 3, &page2);
    try testing.expectEqual(@as(?u64, null), cursor2);
    try testing.expectEqual(@as(usize, 4), page2.items.items.len);
    try testing.expectEqualStrings("u1", page2.items.items[0].user_message.text);
    try testing.expectEqualStrings("a1", page2.items.items[2].text_delta);
    try testing.expectEqualStrings("u2", page2.items.items[3].user_message.text);
}

test "fromText paginates large sessions without parsing records outside the page" {
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(testing.allocator);
    try text.appendSlice(
        testing.allocator,
        "{\"type\":\"session\",\"version\":1,\"id\":\"20260102T030405-0123abcd\",\"cwd\":\"/work\",\"time\":1}\n",
    );

    const payload = try testing.allocator.alloc(u8, 4096);
    defer testing.allocator.free(payload);
    @memset(payload, 'a');

    var id: u32 = 0;
    for (0..80) |turn| {
        if (id == 0) {
            try text.print(
                testing.allocator,
                "{{\"type\":\"user\",\"id\":{d},\"parent\":null,\"time\":1,\"text\":\"q{d}\"}}\n",
                .{ id, turn },
            );
        } else {
            try text.print(
                testing.allocator,
                "{{\"type\":\"user\",\"id\":{d},\"parent\":{d},\"time\":1,\"text\":\"q{d}\"}}\n",
                .{ id, id - 1, turn },
            );
        }
        id += 1;
        try text.print(
            testing.allocator,
            "{{\"type\":\"assistant\",\"id\":{d},\"parent\":{d},\"time\":2,\"model\":\"m\",\"text\":\"a{d}\"," ++
                "\"calls\":[{{\"id\":\"c{d}\",\"name\":\"read\",\"args\":\"{{}}\"}}]}}\n",
            .{ id, id - 1, turn, turn },
        );
        id += 1;
        try text.print(
            testing.allocator,
            "{{\"type\":\"tool_result\",\"id\":{d},\"parent\":{d},\"time\":3,\"call_id\":\"c{d}\"," ++
                "\"is_error\":false,\"summary\":{{\"text\":\"ok\"}}," ++
                "\"parts\":[{{\"bundle\":{{\"text/plain\":\"{s}\\n\"}}}}]}}\n",
            .{ id, id - 1, turn, payload },
        );
        id += 1;
        try text.print(
            testing.allocator,
            "{{\"type\":\"post\",\"id\":{d},\"parent\":{d},\"time\":3,\"name\":\"test.data\"," ++
                "\"data\":\"{s}\\n\"}}\n",
            .{ id, id - 1, payload },
        );
        id += 1;
    }

    const Collector = struct {
        const Self = @This();
        gpa: Allocator,
        items: std.ArrayList(protocol.Message) = .empty,

        pub fn send(self: *Self, msg: protocol.Message) void {
            self.items.append(self.gpa, msg) catch unreachable;
        }

        fn deinit(self: *Self) void {
            for (self.items.items) |m| m.deinit(self.gpa);
            self.items.deinit(self.gpa);
            self.* = undefined;
        }
    };

    var counting: CountingAllocator = .init(testing.allocator);
    var page1: Collector = .{ .gpa = testing.allocator };
    defer page1.deinit();
    const cursor1 = try fromText(counting.allocator(), text.items, null, 2, .{}, &page1);
    try testing.expectEqual(@as(?u64, 317), cursor1);
    try testing.expectEqual(@as(usize, 4), page1.items.items.len);
    try testing.expectEqual(.reply_started, std.meta.activeTag(page1.items.items[0]));
    try testing.expectEqual(.text_delta, std.meta.activeTag(page1.items.items[1]));
    try testing.expectEqual(.tool_call, std.meta.activeTag(page1.items.items[2]));
    try testing.expectEqual(.tool_result, std.meta.activeTag(page1.items.items[3]));
    try testing.expect(counting.counts().bytes < text.items.len / 4);
}

test "fromText follows active branch with reordered keys and hides omitted calls" {
    const text =
        "{\"type\":\"session\",\"version\":1,\"id\":\"20260102T030405-0123abcd\",\"cwd\":\"/work\",\"time\":1}\n" ++
        "{\"type\":\"user\",\"id\":0,\"parent\":null,\"time\":1,\"text\":\"root\"}\n" ++
        "{\"type\":\"assistant\",\"id\":1,\"parent\":0,\"time\":2,\"model\":\"m\",\"text\":\"left\"}\n" ++
        "{\"id\":2,\"parent\":0,\"type\":\"user\",\"time\":3,\"text\":\"branch\"}\n" ++
        "{\"type\":\"assistant\",\"id\":3,\"parent\":2,\"time\":4,\"model\":\"m\",\"text\":\"right\"," ++
        "\"calls\":[{\"id\":\"h1\",\"name\":\"secret\",\"args\":\"{}\",\"shown\":false}," ++
        "{\"id\":\"v1\",\"name\":\"read\",\"args\":\"{}\"}]}\n" ++
        "{\"type\":\"tool_result\",\"id\":4,\"parent\":3,\"time\":5,\"call_id\":\"h1\"," ++
        "\"is_error\":false,\"parts\":[{\"bundle\":{\"text/plain\":\"hidden\"}}]}\n" ++
        "{\"type\":\"tool_result\",\"id\":5,\"parent\":4,\"time\":6,\"call_id\":\"v1\"," ++
        "\"is_error\":false,\"summary\":{\"text\":\"v1-ok\"},\"parts\":[{\"bundle\":{\"text/plain\":\"shown\"}}]}\n";
    const Collector = struct {
        const Self = @This();
        gpa: Allocator,
        items: std.ArrayList(protocol.Message) = .empty,

        pub fn send(self: *Self, msg: protocol.Message) void {
            self.items.append(self.gpa, msg) catch unreachable;
        }

        fn deinit(self: *Self) void {
            for (self.items.items) |m| m.deinit(self.gpa);
            self.items.deinit(self.gpa);
            self.* = undefined;
        }
    };

    var out: Collector = .{ .gpa = testing.allocator };
    defer out.deinit();
    const cursor = try fromText(testing.allocator, text, null, 10, .{}, &out);
    try testing.expectEqual(@as(?u64, null), cursor);
    try testing.expectEqual(@as(usize, 6), out.items.items.len);
    try testing.expectEqualStrings("root", out.items.items[0].user_message.text);
    try testing.expectEqualStrings("branch", out.items.items[1].user_message.text);
    try testing.expectEqual(.reply_started, std.meta.activeTag(out.items.items[2]));
    try testing.expectEqualStrings("right", out.items.items[3].text_delta);
    try testing.expectEqualStrings("v1", out.items.items[4].tool_call.id);
    try testing.expectEqualStrings("v1", out.items.items[5].tool_result.call_id);
}

test "fromText pages skip posts that the UI does not show" {
    const head = "{\"type\":\"session\",\"version\":1,\"id\":\"20260102T030405-0123abcd\",\"cwd\":\"/w\",\"time\":1}\n";
    const Collector = struct {
        const Self = @This();
        gpa: Allocator,
        items: std.ArrayList(protocol.Message) = .empty,

        pub fn send(self: *Self, msg: protocol.Message) void {
            self.items.append(self.gpa, msg) catch unreachable;
        }

        fn deinit(self: *Self) void {
            for (self.items.items) |m| m.deinit(self.gpa);
            self.items.deinit(self.gpa);
            self.* = undefined;
        }
    };

    const trailing = head ++
        "{\"type\":\"user\",\"id\":0,\"parent\":null,\"time\":1,\"text\":\"first\"}\n" ++
        "{\"type\":\"assistant\",\"id\":1,\"parent\":0,\"time\":2,\"model\":\"m\",\"text\":\"one\"}\n" ++
        "{\"type\":\"user\",\"id\":2,\"parent\":1,\"time\":3,\"text\":\"second\"}\n" ++
        "{\"type\":\"assistant\",\"id\":3,\"parent\":2,\"time\":4,\"model\":\"m\",\"text\":\"two\"}\n" ++
        "{\"type\":\"post\",\"id\":4,\"parent\":3,\"time\":5,\"text\":\"note\",\"visibility\":\"agent\"}\n" ++
        "{\"type\":\"post\",\"id\":5,\"parent\":4,\"time\":6,\"name\":\"eval.result\"}\n";
    var page: Collector = .{ .gpa = testing.allocator };
    defer page.deinit();
    try testing.expectEqual(@as(?u64, 2), try fromText(testing.allocator, trailing, null, 2, .{}, &page));
    try testing.expectEqualStrings("second", page.items.items[0].user_message.text);

    const between = head ++
        "{\"type\":\"user\",\"id\":0,\"parent\":null,\"time\":1,\"text\":\"go\"}\n" ++
        "{\"type\":\"assistant\",\"id\":1,\"parent\":0,\"time\":2,\"model\":\"m\",\"text\":\"\"," ++
        "\"calls\":[{\"id\":\"c1\",\"name\":\"read\",\"args\":\"{}\"}]}\n" ++
        "{\"type\":\"post\",\"id\":2,\"parent\":1,\"time\":3,\"text\":\"note\",\"visibility\":\"agent\"}\n" ++
        "{\"type\":\"tool_result\",\"id\":3,\"parent\":2,\"time\":4,\"call_id\":\"c1\"," ++
        "\"is_error\":false,\"parts\":[{\"bundle\":{\"text/plain\":\"ok\"}}]}\n";
    var paired: Collector = .{ .gpa = testing.allocator };
    defer paired.deinit();
    try testing.expectEqual(@as(?u64, 1), try fromText(testing.allocator, between, null, 1, .{}, &paired));
    try testing.expectEqualStrings("c1", paired.items.items[1].tool_call.id);
}

test "fromFile paginates a large journal file without reading the whole file into memory" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const payload = try testing.allocator.alloc(u8, 4096);
    defer testing.allocator.free(payload);
    @memset(payload, 'b');

    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(testing.allocator);
    try text.appendSlice(
        testing.allocator,
        "{\"type\":\"session\",\"version\":1,\"id\":\"20260102T030405-0123abcd\",\"cwd\":\"/work\",\"time\":1}\n",
    );
    var id: u32 = 0;
    for (0..80) |turn| {
        if (id == 0) {
            try text.print(
                testing.allocator,
                "{{\"type\":\"user\",\"id\":{d},\"parent\":null,\"time\":1,\"text\":\"q{d}\"}}\n",
                .{ id, turn },
            );
        } else {
            try text.print(
                testing.allocator,
                "{{\"type\":\"user\",\"id\":{d},\"parent\":{d},\"time\":1,\"text\":\"q{d}\"}}\n",
                .{ id, id - 1, turn },
            );
        }
        id += 1;
        try text.print(
            testing.allocator,
            "{{\"type\":\"assistant\",\"id\":{d},\"parent\":{d},\"time\":2,\"model\":\"m\",\"text\":\"a{d}\"," ++
                "\"calls\":[{{\"id\":\"c{d}\",\"name\":\"read\",\"args\":\"{{}}\"}}]}}\n",
            .{ id, id - 1, turn, turn },
        );
        id += 1;
        try text.print(
            testing.allocator,
            "{{\"type\":\"tool_result\",\"id\":{d},\"parent\":{d},\"time\":3,\"call_id\":\"c{d}\"," ++
                "\"is_error\":false,\"summary\":{{\"text\":\"ok\"}}," ++
                "\"parts\":[{{\"bundle\":{{\"text/plain\":\"{s}\\n\"}}}}]}}\n",
            .{ id, id - 1, turn, payload },
        );
        id += 1;
    }
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "session.jsonl", .data = text.items });

    const file = try tmp.dir.openFile(testing.io, "session.jsonl", .{ .mode = .read_only });
    defer file.close(testing.io);

    const Collector = struct {
        const Self = @This();
        gpa: Allocator,
        items: std.ArrayList(protocol.Message) = .empty,

        pub fn send(self: *Self, msg: protocol.Message) void {
            self.items.append(self.gpa, msg) catch unreachable;
        }

        fn deinit(self: *Self) void {
            for (self.items.items) |m| m.deinit(self.gpa);
            self.items.deinit(self.gpa);
            self.* = undefined;
        }
    };

    var counting: CountingAllocator = .init(testing.allocator);
    var page1: Collector = .{ .gpa = testing.allocator };
    defer page1.deinit();
    const cursor1 = try fromFile(counting.allocator(), testing.io, file, null, 2, .{}, &page1);
    try testing.expectEqual(@as(?u64, 238), cursor1);
    try testing.expectEqual(@as(usize, 4), page1.items.items.len);
    try testing.expectEqualStrings("a79", page1.items.items[1].text_delta);
    try testing.expect(counting.counts().peak < text.items.len / 4);
    try testing.expect(counting.counts().bytes < text.items.len / 4);

    var page2: Collector = .{ .gpa = testing.allocator };
    defer page2.deinit();
    const cursor2 = try fromFile(testing.allocator, testing.io, file, cursor1, 3, .{}, &page2);
    try testing.expectEqual(@as(?u64, 235), cursor2);
    try testing.expectEqualStrings("a78", page2.items.items[1].text_delta);
}

test "fromText page budget counts externalized user and tool_result image artifact bytes" {
    const text =
        "{\"type\":\"session\",\"version\":1,\"id\":\"20260102T030405-0123abcd\",\"cwd\":\"/work\",\"time\":1}\n" ++
        "{\"type\":\"user\",\"id\":0,\"parent\":null,\"time\":1,\"text\":\"t0\"," ++
        "\"artifacts\":[{\"mime\":\"image/png\",\"file\":\"a1.png\",\"bytes\":2097152}]}\n" ++
        "{\"type\":\"assistant\",\"id\":1,\"parent\":0,\"time\":2,\"model\":\"m\",\"text\":\"a0\"}\n" ++
        "{\"type\":\"user\",\"id\":2,\"parent\":1,\"time\":3,\"text\":\"t1\"}\n" ++
        "{\"type\":\"assistant\",\"id\":3,\"parent\":2,\"time\":4,\"model\":\"m\",\"text\":\"a1\"," ++
        "\"calls\":[{\"id\":\"c1\",\"name\":\"read\",\"args\":\"{}\"}]}\n" ++
        "{\"type\":\"tool_result\",\"id\":4,\"parent\":3,\"time\":5,\"call_id\":\"c1\"," ++
        "\"is_error\":false,\"parts\":[{\"bundle\":{}}]," ++
        "\"artifacts\":[{\"part\":0,\"mime\":\"image/png\",\"file\":\"a2.png\",\"bytes\":2097152}]}\n";
    const Collector = struct {
        const Self = @This();
        gpa: Allocator,
        items: std.ArrayList(protocol.Message) = .empty,

        pub fn send(self: *Self, msg: protocol.Message) void {
            self.items.append(self.gpa, msg) catch unreachable;
        }

        fn deinit(self: *Self) void {
            for (self.items.items) |m| m.deinit(self.gpa);
            self.items.deinit(self.gpa);
            self.* = undefined;
        }
    };

    var out: Collector = .{ .gpa = testing.allocator };
    defer out.deinit();
    const cursor = try fromText(testing.allocator, text, null, 10, .{}, &out);
    try testing.expectEqual(@as(?u64, 1), cursor);
    try testing.expectEqual(.reply_started, std.meta.activeTag(out.items.items[0]));
    try testing.expectEqualStrings("a0", out.items.items[1].text_delta);
}

test "fromFile hydrates display artifacts and splits pages by byte budget" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = testing.io;
    const sid = "20260102T030405-0123abcd";

    const html1 = try testing.allocator.alloc(u8, 600);
    defer testing.allocator.free(html1);
    @memset(html1, 'x');
    const html2 = try testing.allocator.alloc(u8, 600);
    defer testing.allocator.free(html2);
    @memset(html2, 'y');

    try Journal.writeArtifact(io, tmp.dir, sid, "a1.html", html1);
    try Journal.writeArtifact(io, tmp.dir, sid, "a2.html", html2);

    var journal: Journal = undefined;
    try journal.create(io, tmp.dir, sid, "/work");
    try journal.selection("fake/m", .off);
    _ = try journal.user(.{ .text = "first" }, 1);
    _ = try journal.display(&.{.{
        .title = .{ .text = "One" },
        .caption = "First chart",
        .artifacts = &.{.{ .mime = content.mime_html, .file = "a1.html", .bytes = html1.len }},
    }}, 2);
    _ = try journal.user(.{ .text = "second" }, 3);
    _ = try journal.display(&.{.{
        .title = .{ .text = "Two" },
        .caption = "Second chart",
        .artifacts = &.{
            .{ .mime = content.mime_html, .file = "a2.html", .bytes = html2.len },
            .{ .mime = "image/png", .file = "a2.png", .bytes = 600 },
        },
    }}, 4);
    journal.close();

    const file = try tmp.dir.openFile(io, sid ++ Journal.extension, .{ .mode = .read_only });
    defer file.close(io);

    const Collector = struct {
        const Self = @This();
        gpa: Allocator,
        items: std.ArrayList(protocol.Message) = .empty,

        pub fn send(self: *Self, msg: protocol.Message) void {
            self.items.append(self.gpa, msg) catch unreachable;
        }

        fn deinit(self: *Self) void {
            for (self.items.items) |m| m.deinit(self.gpa);
            self.items.deinit(self.gpa);
            self.* = undefined;
        }
    };

    const opts: Options = .{ .dir = tmp.dir, .session_id = sid, .page_bytes = 900 };
    var page1: Collector = .{ .gpa = testing.allocator };
    defer page1.deinit();
    const cursor1 = try fromFile(testing.allocator, io, file, null, 20, opts, &page1);
    try testing.expect(cursor1 != null);
    try testing.expectEqual(@as(usize, 2), page1.items.items.len);
    try testing.expectEqualStrings("second", page1.items.items[0].user_message.text);
    try testing.expectEqualStrings("Two", page1.items.items[1].display.parts[0].title.?.text);
    try testing.expectEqualStrings(html2, page1.items.items[1].display.parts[0].bundle.get(content.mime_html).?.text);

    var page2: Collector = .{ .gpa = testing.allocator };
    defer page2.deinit();
    const cursor2 = try fromFile(testing.allocator, io, file, cursor1, 20, opts, &page2);
    try testing.expectEqual(@as(?u64, null), cursor2);
    try testing.expectEqual(@as(usize, 2), page2.items.items.len);
    try testing.expectEqualStrings("first", page2.items.items[0].user_message.text);
    try testing.expectEqualStrings("One", page2.items.items[1].display.parts[0].title.?.text);
    try testing.expectEqualStrings(html1, page2.items.items[1].display.parts[0].bundle.get(content.mime_html).?.text);
}

test "replay strips nested model_only parts on artifact-less tool_result and counts nested display artifact bytes" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = testing.io;
    const sid = "20260102T030405-0123abce";

    const html1 = try testing.allocator.alloc(u8, 600);
    defer testing.allocator.free(html1);
    @memset(html1, 'a');
    const html2 = try testing.allocator.alloc(u8, 600);
    defer testing.allocator.free(html2);
    @memset(html2, 'b');

    try Journal.writeArtifact(io, tmp.dir, sid, "n1.html", html1);
    try Journal.writeArtifact(io, tmp.dir, sid, "n2.html", html2);

    const nested_tool_children = [_]content.Part{
        .{
            .audience = .model_only,
            .bundle = .{ .entries = &.{.{ .mime = content.mime_plain, .value = .{ .text = "secret model note" } }} },
        },
        .{
            .audience = .ui_only,
            .bundle = .{ .entries = &.{.{ .mime = content.mime_plain, .value = .{ .text = "visible ui note" } }} },
        },
    };
    const tool_parts = [_]content.Part{.{
        .title = .{ .text = "Parent" },
        .bundle = .{ .entries = &.{.{ .mime = content.mime_plain, .value = .{ .text = "header" } }} },
        .parts = &nested_tool_children,
    }};

    const nested_disp1 = [_]Journal.Display.Part{.{
        .caption = "Nested one",
        .artifacts = &.{.{ .mime = content.mime_html, .file = "n1.html", .bytes = html1.len }},
    }};
    const nested_disp2 = [_]Journal.Display.Part{.{
        .caption = "Nested two",
        .artifacts = &.{.{ .mime = content.mime_html, .file = "n2.html", .bytes = html2.len }},
    }};

    var journal: Journal = undefined;
    try journal.create(io, tmp.dir, sid, "/work");
    try journal.selection("fake/m", .off);
    _ = try journal.user(.{ .text = "u1" }, 1);
    _ = try journal.display(&.{.{ .title = .{ .text = "D1" }, .parts = &nested_disp1 }}, 2);
    _ = try journal.user(.{ .text = "u2" }, 3);
    _ = try journal.toolCallRecord(&.{
        .call_id = "c1",
        .name = "read",
        .args = "{}",
        .shown = .{ .view = .{ .summary = .{ .text = "read" } } },
        .time = 4,
    });
    _ = try journal.toolResultRecord(&.{
        .call_id = "c1",
        .is_error = false,
        .summary = .{ .text = "ok" },
        .parts = &tool_parts,
        .time = 5,
    });
    _ = try journal.display(&.{.{ .title = .{ .text = "D2" }, .parts = &nested_disp2 }}, 6);
    journal.close();

    const file = try tmp.dir.openFile(io, sid ++ Journal.extension, .{ .mode = .read_only });
    defer file.close(io);

    const Collector = struct {
        const Self = @This();
        gpa: Allocator,
        items: std.ArrayList(protocol.Message) = .empty,

        pub fn send(self: *Self, msg: protocol.Message) void {
            self.items.append(self.gpa, msg) catch unreachable;
        }

        fn deinit(self: *Self) void {
            for (self.items.items) |m| m.deinit(self.gpa);
            self.items.deinit(self.gpa);
            self.* = undefined;
        }
    };

    const opts: Options = .{ .dir = tmp.dir, .session_id = sid, .page_bytes = 700 };
    var page1: Collector = .{ .gpa = testing.allocator };
    defer page1.deinit();
    const cursor1 = try fromFile(testing.allocator, io, file, null, 20, opts, &page1);
    try testing.expect(cursor1 != null);

    var found_tool = false;
    for (page1.items.items) |msg| {
        if (msg == .tool_result) {
            found_tool = true;
            try testing.expectEqual(@as(usize, 1), msg.tool_result.body.len);
            try testing.expectEqual(@as(usize, 1), msg.tool_result.body[0].parts.len);
            const child = msg.tool_result.body[0].parts[0];
            try testing.expectEqual(content.Audience.both, child.audience);
            try testing.expectEqualStrings("visible ui note", child.bundle.plain().?);
        }
    }
    try testing.expect(found_tool);
}
