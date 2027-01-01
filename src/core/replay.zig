//! The messages that replay a session to a UI.

const std = @import("std");
const Allocator = std.mem.Allocator;

const CountingAllocator = @import("../base/CountingAllocator.zig");
const content = @import("../protocol/content.zig");
const protocol = @import("../protocol/protocol.zig");
const fixtures = @import("../protocol/testing.zig");
const wire = @import("../protocol/wire.zig");
const Journal = @import("../session/Journal.zig");
const DeferredContent = @import("DeferredContent.zig");

const RecordTag = std.meta.Tag(Journal.Record);

/// Soft byte budget per replay page so bursts of large artifacts stay below the
/// outbox limit. Always includes at least the final step so pagination advances.
pub const default_page_bytes: usize = 4 << 20;

/// Optional context for artifact hydration and replay page sizing.
pub const Options = struct {
    io: ?std.Io = null,
    dir: ?std.Io.Dir = null,
    session_id: []const u8 = "",
    /// Receives the artifacts of the replayed displays when set.
    deferred: ?*DeferredContent = null,
    /// The agent that the records belong to.
    agent: []const u8 = "",
    /// Agent wire-id prefix for child agent call ids (`"{prefix}/{id}"`), or empty for root.
    call_id_prefix: []const u8 = "",
    page_bytes: usize = default_page_bytes,
};

const Page = protocol.ReplayPage;

/// The entries to replay. Ids are inclusive.
pub const Range = struct {
    /// Null counts `limit` back from `to`. Otherwise `limit` counts forward.
    from: ?u32 = null,
    /// Null means the last record.
    to: ?u32 = null,
    /// The number of transcript records. Null means every one in the range.
    limit: ?u32 = null,
};

/// Replays a page of an open journal file without reading the whole file into
/// memory. Calls `sink.start` with the page, then `sink.send` for each message.
pub fn fromFile(
    gpa: Allocator,
    io: std.Io,
    file: std.Io.File,
    range: Range,
    options: Options,
    sink: anytype,
) !Page {
    var hidden_arena: std.heap.ArenaAllocator = .init(gpa);
    defer hidden_arena.deinit();
    var hidden: std.ArrayList([]const u8) = .empty;
    return fromFileWithHidden(gpa, hidden_arena.allocator(), io, file, range, options, &hidden, sink);
}

/// Like `fromFile`, appending hidden call ids to `hidden` using `hidden_arena`.
pub fn fromFileWithHidden(
    gpa: Allocator,
    hidden_arena: Allocator,
    io: std.Io,
    file: std.Io.File,
    range: Range,
    options: Options,
    hidden: *std.ArrayList([]const u8),
    sink: anytype,
) !Page {
    var index_arena: std.heap.ArenaAllocator = .init(gpa);
    defer index_arena.deinit();
    const index = try Journal.readFileIndex(gpa, index_arena.allocator(), io, file);
    return fromLinesWithHidden(gpa, hidden_arena, io, file, index.branch, range, options, hidden, sink);
}

/// Like `fromFile`, for a file whose active branch is `branch`.
pub fn fromLines(
    gpa: Allocator,
    io: std.Io,
    file: std.Io.File,
    branch: []const Journal.FileLineRef,
    range: Range,
    options: Options,
    sink: anytype,
) !Page {
    var hidden_arena: std.heap.ArenaAllocator = .init(gpa);
    defer hidden_arena.deinit();
    var hidden: std.ArrayList([]const u8) = .empty;
    return fromLinesWithHidden(gpa, hidden_arena.allocator(), io, file, branch, range, options, &hidden, sink);
}

/// Like `fromLines`, appending hidden call ids to `hidden` using `hidden_arena`.
pub fn fromLinesWithHidden(
    gpa: Allocator,
    hidden_arena: Allocator,
    io: std.Io,
    file: std.Io.File,
    branch: []const Journal.FileLineRef,
    range: Range,
    options: Options,
    hidden: *std.ArrayList([]const u8),
    sink: anytype,
) !Page {
    var line_arena: std.heap.ArenaAllocator = .init(gpa);
    defer line_arena.deinit();
    const reader: FileStepReader = .{ .gpa = gpa, .io = io, .file = file, .arena = &line_arena };
    const window = try windowOf(Journal.FileLineRef, branch, range, options.page_bytes, reader);
    const page = pageOf(Journal.FileLineRef, branch, window);
    sink.start(page);
    _ = try emitFileLines(
        gpa,
        hidden_arena,
        io,
        file,
        branch[window.start..window.end],
        options,
        hidden,
        0,
        sink,
    );
    return page;
}

/// Emits transcript records in `branch` with id strictly greater than `after_id`,
/// suppressing tool results whose call ids are in `hidden`. When `max_bytes` is
/// nonzero and `sink.queuedBytes()` reaches `max_bytes` after at least one
/// emitted transcript record, stops early and returns the last processed id.
/// Returns the last branch record id when finished, or null when `branch` is empty.
pub fn fromLinesAfter(
    gpa: Allocator,
    hidden_arena: Allocator,
    io: std.Io,
    file: std.Io.File,
    branch: []const Journal.FileLineRef,
    after_id: u32,
    options: Options,
    hidden: *std.ArrayList([]const u8),
    max_bytes: usize,
    sink: anytype,
) !?u32 {
    if (branch.len == 0) return null;
    const last = branch[branch.len - 1].id;
    if (after_id == std.math.maxInt(u32)) return last;
    const start = positionOf(Journal.FileLineRef, branch, after_id + 1);
    if (start < branch.len) {
        return try emitFileLines(
            gpa,
            hidden_arena,
            io,
            file,
            branch[start..],
            options,
            hidden,
            max_bytes,
            sink,
        );
    }
    return last;
}

fn sinkBytes(sink: anytype) usize {
    const T = @TypeOf(sink.*);
    return if (comptime @hasDecl(T, "queuedBytes")) sink.queuedBytes() else 0;
}

fn emitFileLines(
    gpa: Allocator,
    hidden_arena: Allocator,
    io: std.Io,
    file: std.Io.File,
    lines: []const Journal.FileLineRef,
    options: Options,
    hidden: *std.ArrayList([]const u8),
    max_bytes: usize,
    sink: anytype,
) !u32 {
    if (lines.len == 0) return 0;
    var line_arena: std.heap.ArenaAllocator = .init(gpa);
    defer line_arena.deinit();
    const first_offset = lines[0].offset;
    const span_end = lines[lines.len - 1].offset + lines[lines.len - 1].len;
    std.debug.assert(span_end >= first_offset);
    const batched = span_end - first_offset <= max_batch_bytes;
    var buffer: std.ArrayList(u8) = .empty;
    defer buffer.deinit(gpa);
    if (batched) try readSpan(gpa, io, file, &buffer, first_offset, @intCast(span_end - first_offset));
    var emitted_any = false;
    var last_id = lines[0].id;
    for (lines) |entry| {
        if (!isTranscriptRecord(Journal.FileLineRef, entry)) {
            last_id = entry.id;
            continue;
        }
        if (emitted_any and max_bytes > 0 and sinkBytes(sink) >= max_bytes) {
            return last_id;
        }
        defer _ = line_arena.reset(.retain_capacity);
        if (!batched) try readSpan(gpa, io, file, &buffer, entry.offset, entry.len);
        const start: usize = if (batched) @intCast(entry.offset - first_offset) else 0;
        const record = try Journal.parseRecord(line_arena.allocator(), entry.tag, buffer.items[start..][0..entry.len]);
        try emitRecord(gpa, hidden_arena, io, options, &record, hidden, sink);
        emitted_any = true;
        last_id = entry.id;
    }
    return last_id;
}

const max_batch_bytes = 4 << 20;

fn readSpan(
    gpa: Allocator,
    io: std.Io,
    file: std.Io.File,
    buffer: *std.ArrayList(u8),
    offset: u64,
    len: usize,
) !void {
    try buffer.ensureTotalCapacityPrecise(gpa, len);
    buffer.items.len = len;
    if (try file.readPositionalAll(io, buffer.items, offset) < len) return error.Invalid;
}

/// Like `fromFile`, for the text of a journal.
pub fn fromText(gpa: Allocator, text: []const u8, range: Range, options: Options, sink: anytype) !Page {
    var hidden_arena: std.heap.ArenaAllocator = .init(gpa);
    defer hidden_arena.deinit();
    var hidden: std.ArrayList([]const u8) = .empty;
    return fromTextWithHidden(gpa, hidden_arena.allocator(), text, range, options, &hidden, sink);
}

/// Like `fromText`, appending hidden call ids to `hidden` using `hidden_arena`.
pub fn fromTextWithHidden(
    gpa: Allocator,
    hidden_arena: Allocator,
    text: []const u8,
    range: Range,
    options: Options,
    hidden: *std.ArrayList([]const u8),
    sink: anytype,
) !Page {
    var index_arena: std.heap.ArenaAllocator = .init(gpa);
    defer index_arena.deinit();
    const index = try Journal.readIndex(index_arena.allocator(), text);

    var line_arena: std.heap.ArenaAllocator = .init(gpa);
    defer line_arena.deinit();
    const reader: TextStepReader = .{ .arena = &line_arena };
    const window = try windowOf(Journal.LineRef, index.branch, range, options.page_bytes, reader);
    const page = pageOf(Journal.LineRef, index.branch, window);
    sink.start(page);
    _ = try emitTextLines(gpa, hidden_arena, index.branch[window.start..window.end], options, hidden, 0, sink);
    return page;
}

/// Emits transcript records in `text` with id strictly greater than `after_id`,
/// suppressing tool results whose call ids are in `hidden`. When `max_bytes` is
/// nonzero and `sink.queuedBytes()` reaches `max_bytes` after at least one
/// emitted transcript record, stops early and returns the last processed id.
/// Returns the last branch record id when finished, or null when the branch is empty.
pub fn fromTextAfter(
    gpa: Allocator,
    hidden_arena: Allocator,
    text: []const u8,
    after_id: u32,
    options: Options,
    hidden: *std.ArrayList([]const u8),
    max_bytes: usize,
    sink: anytype,
) !?u32 {
    var index_arena: std.heap.ArenaAllocator = .init(gpa);
    defer index_arena.deinit();
    const index = try Journal.readIndex(index_arena.allocator(), text);
    if (index.branch.len == 0) return null;
    const last = index.branch[index.branch.len - 1].id;
    if (after_id == std.math.maxInt(u32)) return last;
    const start = positionOf(Journal.LineRef, index.branch, after_id + 1);
    if (start < index.branch.len) {
        return try emitTextLines(gpa, hidden_arena, index.branch[start..], options, hidden, max_bytes, sink);
    }
    return last;
}

fn emitTextLines(
    gpa: Allocator,
    hidden_arena: Allocator,
    lines: []const Journal.LineRef,
    options: Options,
    hidden: *std.ArrayList([]const u8),
    max_bytes: usize,
    sink: anytype,
) !u32 {
    if (lines.len == 0) return 0;
    var line_arena: std.heap.ArenaAllocator = .init(gpa);
    defer line_arena.deinit();
    var emitted_any = false;
    var last_id = lines[0].id;
    for (lines) |entry| {
        if (!isTranscriptRecord(Journal.LineRef, entry)) {
            last_id = entry.id;
            continue;
        }
        if (emitted_any and max_bytes > 0 and sinkBytes(sink) >= max_bytes) {
            return last_id;
        }
        defer _ = line_arena.reset(.retain_capacity);
        const record = try Journal.parseRecord(line_arena.allocator(), entry.tag, entry.line);
        try emitRecord(gpa, hidden_arena, options.io, options, &record, hidden, sink);
        emitted_any = true;
        last_id = entry.id;
    }
    return last_id;
}

/// Like `fromFile`, for the parsed records of `file`, without a byte budget.
pub fn messages(gpa: Allocator, arena: Allocator, file: *const Journal.File, range: Range, sink: anytype) !Page {
    const window = try windowOf(Journal.Record, file.path, range, 0, {});
    const page = pageOf(Journal.Record, file.path, window);
    sink.start(page);
    var hidden: std.ArrayList([]const u8) = .empty;
    for (file.path[window.start..window.end]) |*record| {
        try emitRecord(gpa, arena, null, .{}, record, &hidden, sink);
    }
    return page;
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
            const hydrated = Journal.hydrateUserAttachments(
                gpa,
                io,
                options.dir,
                options.session_id,
                user,
            ) catch |err| {
                gpa.free(text);
                return err;
            };
            try sink.send(.{ .user_message = .{
                .id = user.id,
                .text = text,
                .occurrences = hydrated.occurrences,
                .payloads = hydrated.payloads,
                .time = user.time,
            } });
        },
        .assistant => |*assistant| {
            try sink.send(.{ .reply = try wire.own(@FieldType(protocol.Message, "reply"), gpa, .{
                .id = assistant.id,
                .time = assistant.time,
                .thinking = assistant.thinking,
                .text = assistant.text,
            }) });
            for (assistant.calls) |*call| {
                const shown = Journal.viewCall(call.shown, call.args) orelse {
                    try hidden.append(arena, try arena.dupe(u8, call.id));
                    continue;
                };
                const wire_id = try scopedId(arena, options.call_id_prefix, call.id);
                try sink.send(.{ .tool_call = try wire.own(@FieldType(protocol.Message, "tool_call"), gpa, .{
                    .id = assistant.id,
                    .call_id = wire_id,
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
            const source: ?Journal.ArtifactSource = if (io) |disk|
                if (options.dir) |dir| .{ .io = disk, .dir = dir, .session_id = options.session_id } else null
            else
                null;
            const shared = try Journal.viewResult(arena, source, result);
            if (shared == null and result.artifacts.len > 0) {
                const hydrated = try Journal.hydrateToolResultParts(
                    gpa,
                    io,
                    options.dir,
                    options.session_id,
                    result,
                );
                const call_id = gpa.dupe(u8, wire_id) catch |err| {
                    content.deinitBody(gpa, hydrated);
                    return err;
                };
                const summary = wire.own(content.Block, gpa, result.summary) catch |err| {
                    gpa.free(call_id);
                    content.deinitBody(gpa, hydrated);
                    return err;
                };
                try sink.send(.{ .tool_result = .{
                    .id = result.id,
                    .call_id = call_id,
                    .is_error = result.is_error,
                    .summary = summary,
                    .body = hydrated,
                    .time = result.time,
                    .elapsed_ms = result.elapsed_ms,
                } });
                return;
            }
            const view = shared orelse Journal.ResultView{
                .summary = result.summary,
                .body = try content.uiBody(arena, result.parts),
            };
            try sink.send(.{ .tool_result = try wire.own(@FieldType(protocol.Message, "tool_result"), gpa, .{
                .id = result.id,
                .call_id = wire_id,
                .is_error = result.is_error,
                .summary = view.summary,
                .body = view.body,
                .time = result.time,
                .elapsed_ms = result.elapsed_ms,
            }) });
        },
        .tool_call => |*call| {
            const view = Journal.viewCall(call.shown, call.args) orelse {
                try hidden.append(arena, try arena.dupe(u8, call.call_id));
                return;
            };
            const wire_id = try scopedId(arena, options.call_id_prefix, call.call_id);
            const wire_parent = if (call.parent_call_id) |parent_id|
                try scopedId(arena, options.call_id_prefix, parent_id)
            else
                null;
            try sink.send(.{ .tool_call = try wire.own(@FieldType(protocol.Message, "tool_call"), gpa, .{
                .id = call.id,
                .call_id = wire_id,
                .parent = wire_parent,
                .name = view.name orelse call.name,
                .icon = view.icon,
                .summary = view.summary,
                .body = view.body,
            }) });
        },
        .event => |*event| try sendPost(gpa, sink, Journal.eventPost(event.*)),
        .post => |*post| try sendPost(gpa, sink, post.*),
        .display => |*disp| {
            if (disp.parts.len == 0) return;
            if (options.deferred) |deferred| {
                try deferred.putArtifacts(options.session_id, options.agent, disp.parts);
            }
            var parts_arena: std.heap.ArenaAllocator = .init(gpa);
            defer parts_arena.deinit();
            const parts = try DeferredContent.partsOf(parts_arena.allocator(), options.session_id, disp.parts);
            try sink.send(.{ .display = .{
                .id = disp.id,
                .parts = try content.dupeBody(gpa, parts),
                .time = disp.time,
            } });
        },
        .compaction => |*done| try sink.send(.{ .compaction = .{
            .id = done.id,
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
    try sink.send(.{ .post = try wire.own(@FieldType(protocol.Message, "post"), gpa, .{
        .id = post.id,
        .name = post.name,
        .text = if (post.result) |result| result.preview() else post.text,
        .result = if (post.result) |result| result.forUser() else null,
        .origin = post.origin,
        .from_agent = post.from,
        .time = post.time,
    }) });
}

fn scopedId(arena: Allocator, prefix: []const u8, id: []const u8) Allocator.Error![]const u8 {
    if (prefix.len == 0 or id.len == 0) return id;
    return arena.print("{s}/{s}", .{ prefix, id });
}

fn isTranscriptRecord(comptime T: type, item: T) bool {
    return isShown(T, item) and Journal.isTranscriptTag(tagOf(T, item));
}

/// Whether a page can start at `position` without separating a call from its
/// result. A post can come between them.
fn isStepStart(comptime T: type, branch: []const T, position: usize) bool {
    if (!isShown(T, branch[position])) return false;
    switch (tagOf(T, branch[position])) {
        .user, .assistant, .compaction => return true,
        .event, .post => {},
        else => return false,
    }
    for (branch[position + 1 ..]) |entry| switch (tagOf(T, entry)) {
        .tool_call, .tool_result => return false,
        .user, .assistant, .compaction => return true,
        else => {},
    };
    return false;
}

fn artifactWireBytes(mime: []const u8, bytes: u64) usize {
    const raw: usize = @intCast(@min(bytes, content.max_image_bytes));
    return if (Journal.isBinaryArtifactMime(mime)) (raw * 4) / 3 + 4 else raw;
}

fn recordArtifactWireBytes(arena: Allocator, tag: std.meta.Tag(Journal.Record), line: []const u8) !usize {
    return switch (tag) {
        .user => if (Journal.hasArtifacts(line)) blk: {
            const rec = try Journal.parseRecord(arena, .user, line);
            var total: usize = 0;
            for (rec.user.artifacts) |art| total +|= artifactWireBytes(art.mime, art.bytes);
            for (rec.user.payload_artifacts) |art| total +|= artifactWireBytes(art.mime, art.bytes);
            break :blk total;
        } else 0,
        .tool_result => if (Journal.hasArtifacts(line)) blk: {
            const rec = try Journal.parseRecord(arena, .tool_result, line);
            var total: usize = 0;
            for (rec.tool_result.artifacts) |art| total +|= artifactWireBytes(art.mime, art.bytes);
            for (rec.tool_result.content_artifacts) |art| total +|= artifactWireBytes(art.mime, art.bytes);
            break :blk total;
        } else 0,
        else => 0,
    };
}

const FileStepReader = struct {
    gpa: Allocator,
    io: std.Io,
    file: std.Io.File,
    arena: *std.heap.ArenaAllocator,

    fn entryBytes(self: FileStepReader, line_buf: *std.ArrayList(u8), entry: Journal.FileLineRef) !usize {
        var bytes: usize = entry.len;
        if (entry.tag == .user or entry.tag == .tool_result) {
            defer _ = self.arena.reset(.retain_capacity);
            try line_buf.resize(self.gpa, entry.len);
            const got = try self.file.readPositionalAll(self.io, line_buf.items, entry.offset);
            if (got < entry.len) return error.Invalid;
            bytes +|= try recordArtifactWireBytes(self.arena.allocator(), entry.tag, line_buf.items);
        }
        return bytes;
    }
};

const TextStepReader = struct {
    arena: *std.heap.ArenaAllocator,

    fn entryBytes(self: TextStepReader, _: *std.ArrayList(u8), entry: Journal.LineRef) !usize {
        var bytes: usize = entry.line.len;
        if (entry.tag == .user or entry.tag == .tool_result) {
            defer _ = self.arena.reset(.retain_capacity);
            bytes +|= try recordArtifactWireBytes(self.arena.allocator(), entry.tag, entry.line);
        }
        return bytes;
    }
};

/// Positions in a branch. `end` is exclusive.
const Window = struct { start: usize, end: usize };

/// The whole steps that `range` selects, cut to `budget` bytes unless it is 0.
/// Keeps at least one step, at the end that `range` counts from.
fn windowOf(comptime T: type, branch: []const T, range: Range, budget: usize, reader: anytype) !Window {
    const empty: Window = .{ .start = 0, .end = 0 };
    if (branch.len == 0 or range.limit == 0) return empty;
    var start = if (range.from) |from| positionOf(T, branch, from) else 0;
    var end = if (range.to) |to| positionOf(T, branch, to +| 1) else branch.len;
    if (start >= end) return empty;

    var count = range.limit orelse std.math.maxInt(u32);
    end = stepEnd(T, branch, end);
    if (range.from != null) {
        start = stepStart(T, branch, start);
        var limited = start;
        while (limited < end and count > 0) : (limited += 1) {
            if (isTranscriptRecord(T, branch[limited])) count -= 1;
        }
        end = stepEnd(T, branch, limited);
    } else if (range.limit != null) {
        start = end;
        while (start > 0 and count > 0) {
            start -= 1;
            if (isTranscriptRecord(T, branch[start])) count -= 1;
        }
        start = stepStart(T, branch, start);
    }

    var window: Window = .{ .start = start, .end = end };
    if (T != Journal.Record and budget > 0) {
        window = try cutToBudget(T, branch, window, range.from != null, budget, reader);
    }
    const has_earlier = for (branch[0..window.start]) |entry| {
        if (isTranscriptRecord(T, entry)) break true;
    } else false;
    if (!has_earlier) window.start = 0;
    std.debug.assert(window.start < window.end);
    std.debug.assert(window.end <= branch.len);
    return window;
}

fn cutToBudget(
    comptime T: type,
    branch: []const T,
    window: Window,
    forward: bool,
    budget: usize,
    reader: anytype,
) !Window {
    var line_buf: std.ArrayList(u8) = .empty;
    defer if (@hasField(@TypeOf(reader), "gpa")) line_buf.deinit(reader.gpa);
    var kept: Window = if (forward)
        .{ .start = window.start, .end = window.start }
    else
        .{ .start = window.end, .end = window.end };
    var total: usize = 0;
    while (if (forward) kept.end < window.end else kept.start > window.start) {
        const step: Window = if (forward)
            .{ .start = kept.end, .end = stepEnd(T, branch, kept.end + 1) }
        else
            .{ .start = stepStart(T, branch, kept.start - 1), .end = kept.start };
        var bytes: usize = 0;
        for (branch[step.start..step.end]) |entry| {
            if (isTranscriptRecord(T, entry)) bytes +|= try reader.entryBytes(&line_buf, entry);
        }
        if (total > 0 and bytes > 0 and total +| bytes > budget) break;
        total +|= bytes;
        if (forward) kept.end = step.end else kept.start = step.start;
    }
    return kept;
}

fn pageOf(comptime T: type, branch: []const T, window: Window) Page {
    if (branch.len == 0) return .{};
    const last = idOf(T, branch[branch.len - 1]);
    if (window.start == window.end) return .{ .last = last };
    return .{
        .from = if (window.start == 0) 0 else idOf(T, branch[window.start]),
        .to = idOf(T, branch[window.end - 1]),
        .last = last,
    };
}

/// The position of the first entry with `id` or a later id.
fn positionOf(comptime T: type, branch: []const T, id: u32) usize {
    var low: usize = 0;
    var high = branch.len;
    while (low < high) {
        const middle = low + (high - low) / 2;
        if (idOf(T, branch[middle]) < id) low = middle + 1 else high = middle;
    }
    return low;
}

/// The start of the step that holds `position`.
fn stepStart(comptime T: type, branch: []const T, position: usize) usize {
    var start = position;
    while (start > 0 and !isStepStart(T, branch, start)) start -= 1;
    return start;
}

/// The first step start at `position` or after it, or the branch's end.
fn stepEnd(comptime T: type, branch: []const T, position: usize) usize {
    var end = position;
    while (end < branch.len and !isStepStart(T, branch, end)) end += 1;
    return end;
}

fn idOf(comptime T: type, item: T) u32 {
    if (T != Journal.Record) return item.id;
    return switch (item) {
        inline else => |record| record.id,
    };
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

const testing = std.testing;

const Collector = struct {
    gpa: Allocator,
    started: ?Page = null,
    items: std.ArrayList(protocol.Message) = .empty,

    pub fn start(self: *Collector, page: Page) void {
        std.debug.assert(self.started == null);
        std.debug.assert(self.items.items.len == 0);
        self.started = page;
    }

    pub fn send(self: *Collector, message: protocol.Message) Allocator.Error!void {
        errdefer message.deinit(self.gpa);
        try self.items.append(self.gpa, message);
    }

    fn deinit(self: *Collector) void {
        for (self.items.items) |message| message.deinit(self.gpa);
        self.items.deinit(self.gpa);
        self.* = undefined;
    }
};

test "messages paginates on step boundaries without orphaning tool results" {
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

    var zero: Collector = .{ .gpa = testing.allocator };
    defer zero.deinit();
    try testing.expectEqual(Page{ .last = 7 }, try messages(testing.allocator, arena, &file, .{ .limit = 0 }, &zero));
    try testing.expectEqual(@as(usize, 0), zero.items.items.len);

    var page1: Collector = .{ .gpa = testing.allocator };
    defer page1.deinit();
    const last = try messages(testing.allocator, arena, &file, .{ .limit = 2 }, &page1);
    try testing.expectEqual(Page{ .from = 5, .to = 7, .last = 7 }, last);
    try testing.expectEqual(@as(usize, 4), page1.items.items.len);
    try testing.expectEqualStrings("", page1.items.items[0].reply.text);
    try testing.expectEqual(.tool_call, std.meta.activeTag(page1.items.items[1]));
    try testing.expectEqual(.tool_result, std.meta.activeTag(page1.items.items[2]));
    try testing.expectEqualStrings("a2", page1.items.items[3].reply.text);

    var page2: Collector = .{ .gpa = testing.allocator };
    defer page2.deinit();
    const first = try messages(testing.allocator, arena, &file, .{ .to = 4, .limit = 3 }, &page2);
    try testing.expectEqual(Page{ .from = 0, .to = 4, .last = 7 }, first);
    try testing.expectEqual(@as(usize, 3), page2.items.items.len);
    try testing.expectEqualStrings("u1", page2.items.items[0].user_message.text.?);
    try testing.expectEqualStrings("a1", page2.items.items[1].reply.text);
    try testing.expectEqualStrings("u2", page2.items.items[2].user_message.text.?);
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
    for (0..80) |step| {
        if (id == 0) {
            try text.print(
                testing.allocator,
                "{{\"type\":\"user\",\"id\":{d},\"parent\":null,\"time\":1,\"text\":\"q{d}\"}}\n",
                .{ id, step },
            );
        } else {
            try text.print(
                testing.allocator,
                "{{\"type\":\"user\",\"id\":{d},\"parent\":{d},\"time\":1,\"text\":\"q{d}\"}}\n",
                .{ id, id - 1, step },
            );
        }
        id += 1;
        try text.print(
            testing.allocator,
            "{{\"type\":\"assistant\",\"id\":{d},\"parent\":{d},\"time\":2,\"model\":\"m\",\"text\":\"a{d}\"," ++
                "\"calls\":[{{\"id\":\"c{d}\",\"name\":\"read\",\"args\":\"{{}}\"}}]}}\n",
            .{ id, id - 1, step, step },
        );
        id += 1;
        try text.print(
            testing.allocator,
            "{{\"type\":\"tool_result\",\"id\":{d},\"parent\":{d},\"time\":3,\"call_id\":\"c{d}\"," ++
                "\"is_error\":false,\"summary\":{{\"text\":\"ok\"}}," ++
                "\"parts\":[{{\"bundle\":{{\"text/plain\":\"{s}\\n\"}}}}]}}\n",
            .{ id, id - 1, step, payload },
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

    var counting: CountingAllocator = .init(testing.allocator);
    var page1: Collector = .{ .gpa = testing.allocator };
    defer page1.deinit();
    const page = try fromText(counting.allocator(), text.items, .{ .limit = 2 }, .{}, &page1);
    try testing.expectEqual(Page{ .from = 317, .to = 319, .last = 319 }, page);
    try testing.expectEqual(@as(usize, 3), page1.items.items.len);
    try testing.expectEqualStrings("a79", page1.items.items[0].reply.text);
    try testing.expectEqual(.tool_call, std.meta.activeTag(page1.items.items[1]));
    try testing.expectEqual(.tool_result, std.meta.activeTag(page1.items.items[2]));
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
    var out: Collector = .{ .gpa = testing.allocator };
    defer out.deinit();
    const page = try fromText(testing.allocator, text, .{ .limit = 10 }, .{}, &out);
    try testing.expectEqual(Page{ .from = 0, .to = 5, .last = 5 }, page);
    try testing.expectEqual(@as(usize, 5), out.items.items.len);
    try testing.expectEqualStrings("root", out.items.items[0].user_message.text.?);
    try testing.expectEqualStrings("branch", out.items.items[1].user_message.text.?);
    try testing.expectEqualStrings("right", out.items.items[2].reply.text);
    try testing.expectEqual(3, out.items.items[2].reply.id);
    try testing.expectEqualStrings("v1", out.items.items[3].tool_call.call_id);
    try testing.expectEqualStrings("v1", out.items.items[4].tool_result.call_id);
}

test "fromText pages skip posts that the UI does not show" {
    const head = "{\"type\":\"session\",\"version\":1,\"id\":\"20260102T030405-0123abcd\",\"cwd\":\"/w\",\"time\":1}\n";
    const trailing = head ++
        "{\"type\":\"user\",\"id\":0,\"parent\":null,\"time\":1,\"text\":\"first\"}\n" ++
        "{\"type\":\"assistant\",\"id\":1,\"parent\":0,\"time\":2,\"model\":\"m\",\"text\":\"one\"}\n" ++
        "{\"type\":\"user\",\"id\":2,\"parent\":1,\"time\":3,\"text\":\"second\"}\n" ++
        "{\"type\":\"assistant\",\"id\":3,\"parent\":2,\"time\":4,\"model\":\"m\",\"text\":\"two\"}\n" ++
        "{\"type\":\"post\",\"id\":4,\"parent\":3,\"time\":5,\"text\":\"note\",\"visibility\":\"agent\"}\n" ++
        "{\"type\":\"post\",\"id\":5,\"parent\":4,\"time\":6,\"name\":\"eval.result\"}\n";
    var page: Collector = .{ .gpa = testing.allocator };
    defer page.deinit();
    try testing.expectEqual(2, (try fromText(testing.allocator, trailing, .{ .limit = 2 }, .{}, &page)).from);
    try testing.expectEqualStrings("second", page.items.items[0].user_message.text.?);

    const between = head ++
        "{\"type\":\"user\",\"id\":0,\"parent\":null,\"time\":1,\"text\":\"go\"}\n" ++
        "{\"type\":\"assistant\",\"id\":1,\"parent\":0,\"time\":2,\"model\":\"m\",\"text\":\"\"," ++
        "\"calls\":[{\"id\":\"c1\",\"name\":\"read\",\"args\":\"{}\"}]}\n" ++
        "{\"type\":\"post\",\"id\":2,\"parent\":1,\"time\":3,\"text\":\"note\",\"visibility\":\"agent\"}\n" ++
        "{\"type\":\"tool_result\",\"id\":3,\"parent\":2,\"time\":4,\"call_id\":\"c1\"," ++
        "\"is_error\":false,\"parts\":[{\"bundle\":{\"text/plain\":\"ok\"}}]}\n";
    var paired: Collector = .{ .gpa = testing.allocator };
    defer paired.deinit();
    try testing.expectEqual(1, (try fromText(testing.allocator, between, .{ .limit = 1 }, .{}, &paired)).from);
    try testing.expectEqualStrings("c1", paired.items.items[1].tool_call.call_id);
}

test "fromFile paginates a large journal file without reading the whole file into memory" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const payload = try testing.allocator.alloc(u8, 8192);
    defer testing.allocator.free(payload);
    @memset(payload, 'b');

    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(testing.allocator);
    try text.appendSlice(
        testing.allocator,
        "{\"type\":\"session\",\"version\":1,\"id\":\"20260102T030405-0123abcd\",\"cwd\":\"/work\",\"time\":1}\n",
    );
    var id: u32 = 0;
    for (0..80) |step| {
        if (id == 0) {
            try text.print(
                testing.allocator,
                "{{\"type\":\"user\",\"id\":{d},\"parent\":null,\"time\":1,\"text\":\"q{d}\"}}\n",
                .{ id, step },
            );
        } else {
            try text.print(
                testing.allocator,
                "{{\"type\":\"user\",\"id\":{d},\"parent\":{d},\"time\":1,\"text\":\"q{d}\"}}\n",
                .{ id, id - 1, step },
            );
        }
        id += 1;
        try text.print(
            testing.allocator,
            "{{\"type\":\"assistant\",\"id\":{d},\"parent\":{d},\"time\":2,\"model\":\"m\",\"text\":\"a{d}\"," ++
                "\"calls\":[{{\"id\":\"c{d}\",\"name\":\"read\",\"args\":\"{{}}\"}}]}}\n",
            .{ id, id - 1, step, step },
        );
        id += 1;
        try text.print(
            testing.allocator,
            "{{\"type\":\"tool_result\",\"id\":{d},\"parent\":{d},\"time\":3,\"call_id\":\"c{d}\"," ++
                "\"is_error\":false,\"summary\":{{\"text\":\"ok\"}}," ++
                "\"parts\":[{{\"bundle\":{{\"text/plain\":\"{s}\\n\"}}}}]}}\n",
            .{ id, id - 1, step, payload },
        );
        id += 1;
    }
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "session.jsonl", .data = text.items });

    const file = try tmp.dir.openFile(testing.io, "session.jsonl", .{ .mode = .read_only });
    defer file.close(testing.io);

    var counting: CountingAllocator = .init(testing.allocator);
    var page1: Collector = .{ .gpa = testing.allocator };
    defer page1.deinit();
    const last = try fromFile(counting.allocator(), testing.io, file, .{ .limit = 2 }, .{}, &page1);
    try testing.expectEqual(Page{ .from = 238, .to = 239, .last = 239 }, last);
    try testing.expectEqual(@as(usize, 3), page1.items.items.len);
    try testing.expectEqualStrings("a79", page1.items.items[0].reply.text);
    try testing.expect(counting.counts().peak < text.items.len / 4);
    try testing.expect(counting.counts().bytes < text.items.len / 4);

    var page2: Collector = .{ .gpa = testing.allocator };
    defer page2.deinit();
    const earlier = try fromFile(testing.allocator, testing.io, file, .{ .to = 236, .limit = 2 }, .{}, &page2);
    try testing.expectEqual(Page{ .from = 235, .to = 236, .last = 239 }, earlier);
    try testing.expectEqualStrings("a78", page2.items.items[0].reply.text);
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
    var out: Collector = .{ .gpa = testing.allocator };
    defer out.deinit();
    const page = try fromText(testing.allocator, text, .{ .limit = 10 }, .{}, &out);
    try testing.expectEqual(Page{ .from = 1, .to = 4, .last = 4 }, page);
    try testing.expectEqualStrings("a0", out.items.items[0].reply.text);
}

test "a replayed display defers its artifact without opening the file" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = testing.io;
    const sid = "20260102T030405-0123abcd";
    var journal: Journal = undefined;
    try journal.create(io, tmp.dir, sid, "/work");
    try journal.selection("fake/m", .off);
    for ([_]?[]const u8{ "First chart", null }, [_][]const u8{ "a1.html", "a2.html" }, 1..) |caption, name, time| {
        _ = try journal.user(.{ .text = "draw" }, @intCast(time));
        _ = try journal.display(&.{.{
            .title = .{ .text = "Chart" },
            .caption = caption,
            .artifacts = &.{.{ .mime = content.mime_html, .file = name, .bytes = content.max_image_bytes }},
        }}, @intCast(time));
    }
    journal.close();
    const file = try tmp.dir.openFile(io, sid ++ Journal.extension, .{ .mode = .read_only });
    defer file.close(io);

    var index: DeferredContent = .init(testing.allocator, io);
    defer index.deinit();
    var page: Collector = .{ .gpa = testing.allocator };
    defer page.deinit();
    const opts: Options = .{ .dir = tmp.dir, .session_id = sid, .agent = sid, .deferred = &index };
    const sent = try fromFile(testing.allocator, io, file, .{ .limit = 20 }, opts, &page);
    try testing.expectEqual(0, sent.from);
    try testing.expectEqual(4, page.items.items.len);

    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const fallbacks = [_][]const u8{ "First chart", "[text/html]" };
    for ([_]usize{ 1, 3 }, fallbacks, [_][]const u8{ "a1.html", "a2.html" }) |at, fallback, name| {
        const part = page.items.items[at].display.parts[0];
        try testing.expectEqual(1, part.bundle.entries.len);
        try testing.expectEqualStrings(fallback, part.bundle.plain().?);
        const deferred = part.deferred.?;
        try testing.expectEqualStrings(&DeferredContent.artifactId(sid, name), deferred.id);
        try testing.expectEqual(content.max_image_bytes, deferred.bytes);
        const source = (try index.find(arena_state.allocator(), deferred.id)).?;
        try testing.expectEqualStrings(name, source.body.artifact);
        try testing.expectEqualStrings(sid, source.agent);
    }
}

test "replay strips nested model_only parts of a tool_result and defers nested display artifacts" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = testing.io;
    const sid = "20260102T030405-0123abce";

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
        .artifacts = &.{.{ .mime = content.mime_html, .file = "n1.html", .bytes = 600 }},
    }};
    const nested_disp2 = [_]Journal.Display.Part{.{
        .caption = "Nested two",
        .artifacts = &.{.{ .mime = content.mime_html, .file = "n2.html", .bytes = 600 }},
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

    const opts: Options = .{ .dir = tmp.dir, .session_id = sid };
    var page1: Collector = .{ .gpa = testing.allocator };
    defer page1.deinit();
    const page = try fromFile(testing.allocator, io, file, .{ .limit = 20 }, opts, &page1);
    try testing.expectEqual(0, page.from);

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
    const drawn = page1.items.items[page1.items.items.len - 1].display.parts[0];
    try testing.expectEqualStrings("Nested two", drawn.parts[0].bundle.plain().?);
    try testing.expectEqualStrings(&DeferredContent.artifactId(sid, "n2.html"), drawn.parts[0].deferred.?.id);
}

test "a page covers whole steps around the requested ids and reports the ids it covers" {
    const text =
        "{\"type\":\"session\",\"version\":1,\"id\":\"20260102T030405-0123abcd\",\"cwd\":\"/w\",\"time\":1}\n" ++
        "{\"type\":\"cwd\",\"id\":0,\"parent\":null,\"time\":1,\"cwd\":\"/w\"}\n" ++
        "{\"type\":\"user\",\"id\":1,\"parent\":0,\"time\":1,\"text\":\"u1\"}\n" ++
        "{\"type\":\"assistant\",\"id\":2,\"parent\":1,\"time\":2,\"model\":\"m\",\"text\":\"\"," ++
        "\"calls\":[{\"id\":\"c1\",\"name\":\"read\",\"args\":\"{}\"}]}\n" ++
        "{\"type\":\"post\",\"id\":3,\"parent\":2,\"time\":3,\"text\":\"note\",\"visibility\":\"user\"}\n" ++
        "{\"type\":\"tool_result\",\"id\":4,\"parent\":3,\"time\":4,\"call_id\":\"c1\"," ++
        "\"is_error\":false,\"parts\":[{\"bundle\":{\"text/plain\":\"ok\"}}]}\n" ++
        "{\"type\":\"user\",\"id\":5,\"parent\":4,\"time\":5,\"text\":\"u2\"}\n" ++
        "{\"type\":\"assistant\",\"id\":6,\"parent\":5,\"time\":6,\"model\":\"m\",\"text\":\"a2\"}\n";
    const cases = [_]struct { range: Range, budget: usize = default_page_bytes, from: ?u32, to: ?u32 }{
        .{ .range = .{}, .from = 0, .to = 6 },
        .{ .range = .{ .limit = 1 }, .from = 6, .to = 6 },
        .{ .range = .{ .limit = 2, .to = 4 }, .from = 2, .to = 4 },
        .{ .range = .{ .limit = 1, .to = 3 }, .from = 2, .to = 4 },
        .{ .range = .{ .limit = 3, .to = 4 }, .from = 2, .to = 4 },
        .{ .range = .{ .limit = 4, .to = 4 }, .from = 0, .to = 4 },
        .{ .range = .{ .from = 3, .limit = 1 }, .from = 2, .to = 4 },
        .{ .range = .{ .from = 5, .limit = 1 }, .from = 5, .to = 5 },
        .{ .range = .{ .from = 2, .to = 5 }, .from = 2, .to = 5 },
        .{ .range = .{ .from = 1, .to = 6 }, .budget = 1, .from = 0, .to = 1 },
        .{ .range = .{ .to = 6 }, .budget = 1, .from = 6, .to = 6 },
        .{ .range = .{ .from = 7 }, .from = null, .to = null },
        .{ .range = .{ .from = 5, .to = 4 }, .from = null, .to = null },
        .{ .range = .{ .limit = 0 }, .from = null, .to = null },
    };
    for (cases) |case| {
        errdefer std.debug.print("range: {any}\n", .{case.range});
        var out: Collector = .{ .gpa = testing.allocator };
        defer out.deinit();
        const page = try fromText(testing.allocator, text, case.range, .{ .page_bytes = case.budget }, &out);
        try testing.expectEqual(Page{ .from = case.from, .to = case.to, .last = 6 }, page);
        try testing.expectEqual(page, out.started.?);
    }
}

test "replay shows a shared result's content unless its presentation replaces or hides it" {
    const png = fixtures.result_png;
    const image = "{\"image\":{\"media_type\":\"image/png\",\"data\":\"" ++ png ++ "\"}}";
    const head = "{\"type\":\"session\",\"version\":2,\"id\":\"20260102T030405-0123abcd\"," ++
        "\"cwd\":\"/w\",\"time\":1}\n" ++
        "{\"type\":\"user\",\"id\":0,\"parent\":null,\"time\":1,\"text\":\"u1\"}\n" ++
        "{\"type\":\"tool_result\",\"id\":1,\"parent\":0,\"time\":2,\"call_id\":\"c1\",\"is_error\":true,";
    const cases = [_]struct { fields: []const u8, summary: []const u8 = "", body: []const u8 = "", images: usize = 0 }{
        .{ .fields = "\"content\":null" },
        .{ .fields = "\"content\":{\"text\":\"out\"},\"details\":7", .body = "out" },
        .{ .fields = "\"content\":{\"json\":false}", .body = "false" },
        .{ .fields = "\"content\":{\"text\":\"out\"},\"presentation\":false" },
        .{
            .fields = "\"content\":{\"text\":\"out\"},\"presentation\":" ++
                "{\"summary\":{\"text\":\"3 matches\",\"runs\":[]}}",
            .summary = "3 matches",
            .body = "out",
        },
        .{
            .fields = "\"content\":{\"text\":\"out\"},\"presentation\":" ++
                "{\"body\":[{\"bundle\":{\"text/plain\":\"shown\"}}]}",
            .body = "shown",
        },
        .{ .fields = "\"content\":{\"text\":\"out\"},\"presentation\":{\"body\":[]}" },
        .{
            .fields = "\"content\":{\"sequence\":[{\"text\":\"a\"}," ++ image ++ ",{\"text\":\"b\"}]}",
            .body = "a\nb",
            .images = 1,
        },
    };
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    for (cases) |case| {
        errdefer std.debug.print("{s}\n", .{case.fields});
        const text = try std.mem.concat(arena, u8, &.{ head, case.fields, "}\n" });
        var out: Collector = .{ .gpa = testing.allocator };
        defer out.deinit();
        _ = try fromText(testing.allocator, text, .{}, .{}, &out);
        const result = out.items.items[1].tool_result;
        try testing.expect(result.is_error);
        try testing.expectEqualStrings(case.summary, result.summary.text);
        try testing.expectEqualStrings(case.body, try content.bodyText(arena, result.body));
        var images: usize = 0;
        for (result.body) |part| for (part.bundle.entries) |entry| {
            if (!std.mem.eql(u8, entry.mime, "image/png")) continue;
            try testing.expectEqualStrings(png, entry.value.text);
            images += 1;
        };
        try testing.expectEqual(case.images, images);
    }
}

test "a version 1 session replays the same after version 2 records and compression" {
    const io = testing.io;
    const id = "20261231T205726-ab574653";
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    {
        var fixture = try std.Io.Dir.cwd().openDir(io, "test/fixtures/journal-v1", .{});
        defer fixture.close(io);
        for ([_][]const u8{ id ++ ".jsonl.gz", id ++ "/artifacts/a1.png" }) |path| {
            try fixture.copyFile(path, tmp.dir, path, io, .{ .make_path = true });
        }
    }
    const old_text = text: {
        const file = try tmp.dir.openFile(io, id ++ ".jsonl.gz", .{});
        defer file.close(io);
        break :text try Journal.readGzipFile(arena, io, file);
    };
    {
        var journal: Journal = undefined;
        const loaded = try journal.open(testing.allocator, io, tmp.dir, id, null);
        defer loaded.deinit(testing.allocator);
        defer journal.close();
        try testing.expectEqualStrings(old_text, try journal.snapshot(arena));
        try expectVersion1History(loaded.history.items(.message));
        _ = try journal.assistant("m", .{ .text = "", .tool_calls = &.{
            .{ .id = "new", .name = "read", .args_json = "{}" },
        } }, &.{.{ .view = .{ .icon = "file", .summary = null, .body = null } }}, 1);
        _ = try journal.toolResultRecord(&.{
            .call_id = "new",
            .is_error = false,
            .result = .{
                .content = .{ .text = "for the model" },
                .details = .{ .text = "null" },
                .presentation = .{ .shown = .{ .summary = .{ .text = "Custom" } } },
            },
            .time = 1,
        });
    }
    try Journal.compressSession(testing.allocator, io, tmp.dir, id);

    var journal: Journal = undefined;
    const loaded = try journal.open(testing.allocator, io, tmp.dir, id, null);
    defer loaded.deinit(testing.allocator);
    defer journal.close();
    const history = loaded.history.items(.message);
    try expectVersion1History(history);
    try testing.expectEqualStrings("for the model", history[history.len - 1].tool_result.text);
    const mixed_text = try journal.snapshot(arena);
    try testing.expect(std.mem.find(u8, mixed_text, "\"version\":2,") != null);
    const first_line = std.mem.findScalar(u8, old_text, '\n').?;
    const mixed_first_line = std.mem.findScalar(u8, mixed_text, '\n').?;
    try testing.expectStringStartsWith(mixed_text[mixed_first_line..], old_text[first_line..]);

    const options: Options = .{ .io = io, .dir = tmp.dir, .session_id = id, .page_bytes = std.math.maxInt(usize) };
    var old: Collector = .{ .gpa = testing.allocator };
    defer old.deinit();
    _ = try fromText(testing.allocator, old_text, .{}, options, &old);
    try expectVersion1Messages(arena, old.items.items);
    var mixed: Collector = .{ .gpa = testing.allocator };
    defer mixed.deinit();
    _ = try fromText(testing.allocator, mixed_text, .{}, options, &mixed);
    try testing.expectEqual(old.items.items.len + 3, mixed.items.items.len);
    try testing.expectEqualDeep(old.items.items, mixed.items.items[0..old.items.items.len]);
    const call = mixed.items.items[old.items.items.len + 1].tool_call;
    try testing.expectEqualStrings("file", call.icon orelse "");
    try testing.expectEqualStrings("{}", call.summary.text);
    const added = mixed.items.items[old.items.items.len + 2].tool_result;
    try testing.expectEqualStrings("Custom", added.summary.text);
    try testing.expectEqualStrings("for the model", try content.bodyText(arena, added.body));
}

fn expectVersion1History(history: anytype) !void {
    try testing.expectEqualStrings("[paste]", history[0].user.text);
    try testing.expectEqualStrings("pasted text", history[0].user.payloads[0].paste);
    try testing.expectEqual(1, history[0].user.imageCount());
    const expected = [_][]const u8{ "partial\nfailed", "rich" };
    var next: usize = 0;
    for (history) |message| {
        if (message != .tool_result or next == expected.len) continue;
        const result = message.tool_result;
        try testing.expectStringStartsWith(result.text, expected[next]);
        next += 1;
    }
    try testing.expectEqual(expected.len, next);
    var for_agent: usize = 0;
    for (history) |message| {
        if (message != .post) continue;
        try testing.expect(std.mem.find(u8, message.post.text, "for user") == null);
        if (std.mem.find(u8, message.post.text, "for agent") != null) for_agent += 1;
    }
    try testing.expectEqual(1, for_agent);
}

fn expectVersion1Messages(arena: Allocator, items: []const protocol.Message) !void {
    const user = items[0].user_message;
    try testing.expectEqualStrings("[paste]", user.text orelse "");
    try testing.expectEqualStrings("pasted text", user.payloads[0].paste);
    try testing.expectEqual(68, try std.base64.standard.Decoder.calcSizeForSlice(user.payloads[1].image.data));
    var shown: usize = 0;
    var posts: std.ArrayList(u8) = .empty;
    for (items) |item| switch (item) {
        .tool_result => |result| if (result.id == 5 or result.id == 9 or result.id == 34) {
            try testing.expectEqual(result.id == 5, result.is_error);
            try testing.expectEqualStrings("Sample", result.summary.text);
            try testing.expectEqualStrings("Rendered body", try content.bodyText(arena, result.body));
            shown += 1;
        },
        .post => |post| try posts.print(arena, "{s};", .{post.text orelse ""}),
        else => {},
    };
    try testing.expectEqual(3, shown);
    try testing.expectEqualStrings("for user;for both;", posts.items);
}

test "fromTextAfter suppresses hidden tool results from an earlier pass and guards maxInt" {
    const head = "{\"type\":\"session\",\"version\":1,\"id\":\"20260102T030405-0123abcd\",\"cwd\":\"/w\",\"time\":1}\n";
    const prefix = head ++
        "{\"type\":\"user\",\"id\":0,\"parent\":null,\"time\":1,\"text\":\"go\"}\n" ++
        "{\"type\":\"assistant\",\"id\":1,\"parent\":0,\"time\":2,\"model\":\"m\",\"text\":\"\"," ++
        "\"calls\":[{\"id\":\"h1\",\"name\":\"secret\",\"args\":\"{}\",\"shown\":false}," ++
        "{\"id\":\"v1\",\"name\":\"read\",\"args\":\"{}\"}]}\n";
    const text = prefix ++
        "{\"type\":\"tool_result\",\"id\":2,\"parent\":1,\"time\":3,\"call_id\":\"h1\"," ++
        "\"is_error\":false,\"parts\":[{\"bundle\":{\"text/plain\":\"hidden\"}}]}\n" ++
        "{\"type\":\"tool_result\",\"id\":3,\"parent\":2,\"time\":4,\"call_id\":\"v1\"," ++
        "\"is_error\":false,\"parts\":[{\"bundle\":{\"text/plain\":\"shown\"}}]}\n";

    var hidden_arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer hidden_arena.deinit();
    var hidden: std.ArrayList([]const u8) = .empty;
    var out: Collector = .{ .gpa = testing.allocator };
    defer out.deinit();

    const first = try fromTextWithHidden(
        testing.allocator,
        hidden_arena.allocator(),
        prefix,
        .{ .limit = 10 },
        .{},
        &hidden,
        &out,
    );
    try testing.expectEqual(@as(?u32, 1), first.to);

    const last = try fromTextAfter(
        testing.allocator,
        hidden_arena.allocator(),
        text,
        first.to.?,
        .{},
        &hidden,
        0,
        &out,
    );
    try testing.expectEqual(@as(?u32, 3), last);

    var tool_results: usize = 0;
    for (out.items.items) |msg| {
        if (msg == .tool_result) {
            try testing.expectEqualStrings("v1", msg.tool_result.call_id);
            tool_results += 1;
        }
    }
    try testing.expectEqual(@as(usize, 1), tool_results);

    const before_empty = out.items.items.len;
    try testing.expectEqual(
        @as(?u32, 3),
        try fromTextAfter(testing.allocator, hidden_arena.allocator(), text, 3, .{}, &hidden, 0, &out),
    );
    try testing.expectEqual(
        @as(?u32, 3),
        try fromTextAfter(
            testing.allocator,
            hidden_arena.allocator(),
            text,
            std.math.maxInt(u32),
            .{},
            &hidden,
            0,
            &out,
        ),
    );
    try testing.expectEqual(before_empty, out.items.items.len);
}

test "fromLinesAfter replays records appended after an earlier pass with hidden state" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = testing.io;
    const head = "{\"type\":\"session\",\"version\":1,\"id\":\"20260102T030405-0123abcd\",\"cwd\":\"/w\",\"time\":1}\n";
    const text = head ++
        "{\"type\":\"user\",\"id\":0,\"parent\":null,\"time\":1,\"text\":\"go\"}\n" ++
        "{\"type\":\"tool_call\",\"id\":1,\"parent\":0,\"time\":2,\"call_id\":\"h1\"," ++
        "\"name\":\"secret\",\"shown\":false}\n" ++
        "{\"type\":\"tool_result\",\"id\":2,\"parent\":1,\"time\":3,\"call_id\":\"h1\"," ++
        "\"is_error\":false,\"parts\":[]}\n" ++
        "{\"type\":\"tool_call\",\"id\":3,\"parent\":2,\"time\":4,\"call_id\":\"v1\"," ++
        "\"name\":\"read\",\"shown\":{\"summary\":{\"text\":\"read\"}}}\n" ++
        "{\"type\":\"tool_result\",\"id\":4,\"parent\":3,\"time\":5,\"call_id\":\"v1\"," ++
        "\"is_error\":false,\"parts\":[]}\n";
    try tmp.dir.writeFile(io, .{ .sub_path = "s.jsonl", .data = text });
    const file = try tmp.dir.openFile(io, "s.jsonl", .{ .mode = .read_only });
    defer file.close(io);

    var index_arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer index_arena.deinit();
    const index = try Journal.readFileIndex(testing.allocator, index_arena.allocator(), io, file);

    var hidden_arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer hidden_arena.deinit();
    var hidden: std.ArrayList([]const u8) = .empty;
    var out: Collector = .{ .gpa = testing.allocator };
    defer out.deinit();

    const first = try fromLinesWithHidden(
        testing.allocator,
        hidden_arena.allocator(),
        io,
        file,
        index.branch[0..2],
        .{ .limit = 10 },
        .{},
        &hidden,
        &out,
    );
    try testing.expectEqual(@as(?u32, 1), first.to);

    const last = try fromLinesAfter(
        testing.allocator,
        hidden_arena.allocator(),
        io,
        file,
        index.branch,
        1,
        .{},
        &hidden,
        0,
        &out,
    );
    try testing.expectEqual(@as(?u32, 4), last);

    var calls: usize = 0;
    var results: usize = 0;
    for (out.items.items) |msg| switch (msg) {
        .tool_call => |c| {
            try testing.expectEqualStrings("v1", c.call_id);
            calls += 1;
        },
        .tool_result => |r| {
            try testing.expectEqualStrings("v1", r.call_id);
            results += 1;
        },
        else => {},
    };
    try testing.expectEqual(@as(usize, 1), calls);
    try testing.expectEqual(@as(usize, 1), results);
    try testing.expectEqual(
        @as(?u32, 4),
        try fromLinesAfter(
            testing.allocator,
            hidden_arena.allocator(),
            io,
            file,
            index.branch,
            std.math.maxInt(u32),
            .{},
            &hidden,
            0,
            &out,
        ),
    );
}
