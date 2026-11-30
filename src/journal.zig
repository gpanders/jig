//! Append-only JSONL journals storing one conversation tree, in a session
//! file or in memory.
//!
//! Line 1 is the header. Each subsequent line is a record with an incrementing
//! `id` (from 0) and a `parent` id. The active conversation is the path from
//! the last record back to the root.

const std = @import("std");

const content = @import("ui/content.zig");
const CountingAllocator = @import("CountingAllocator.zig");
const models = @import("models.zig");
const provider = @import("provider.zig");
const trace = @import("trace.zig");
const tools = @import("tools.zig");
const Message = provider.Message;

const Allocator = std.mem.Allocator;
const Permissions = Io.File.Permissions;
pub const private_file: Permissions = if (@hasDecl(Permissions, "fromMode")) .fromMode(0o600) else .default_file;
pub const private_dir: Permissions = if (@hasDecl(Permissions, "fromMode")) .fromMode(0o700) else .default_dir;
const Io = std.Io;

pub const version = 1;

/// The length of a session id.
pub const id_len = "20260102T030405-0123abcd".len;

pub const extension = ".jsonl";

/// The text of the result that a call gets when the core stopped before the
/// call had one. The call may have run.
pub const result_unknown = "result unknown: the core stopped";

const Header = struct {
    type: []const u8,
    version: u32,
    id: []const u8,
    cwd: []const u8,
    /// Unix milliseconds.
    time: i64,
};

pub const User = struct {
    type: []const u8 = "user",
    id: u32,
    parent: ?u32,
    time: i64,
    text: []const u8,
};

pub const Assistant = struct {
    type: []const u8 = "assistant",
    id: u32,
    parent: ?u32,
    time: i64,
    /// The short name of the model that wrote the reply.
    model: []const u8,
    text: []const u8,
    thinking: []const u8 = "",
    calls: []const Call = &.{},
    state: ?provider.State = null,

    pub const Call = struct {
        id: []const u8,
        name: []const u8,
        args: []const u8,
        /// Null when the file does not hold it.
        shown: ?Shown = null,
    };

    /// UI display metadata for a tool call (`false` in JSON when hidden).
    pub const Shown = union(enum) {
        nothing,
        view: View,

        pub fn jsonParse(
            allocator: Allocator,
            source: anytype,
            options: std.json.ParseOptions,
        ) std.json.ParseError(@TypeOf(source.*))!Shown {
            if (try source.peekNextTokenType() == .false) {
                _ = try source.next();
                return .nothing;
            }
            return .{ .view = try std.json.innerParse(View, allocator, source, options) };
        }

        pub fn jsonStringify(self: Shown, json: anytype) !void {
            switch (self) {
                .nothing => try json.write(false),
                .view => |view| try json.write(view),
            }
        }
    };

    pub const View = struct {
        /// Display title overriding the tool name. Null uses the tool name.
        name: ?[]const u8 = null,
        summary: content.Block,
        expanded: content.Block = .{},
    };
};

pub const ToolResult = struct {
    type: []const u8 = "tool_result",
    id: u32,
    parent: ?u32,
    time: i64,
    call_id: []const u8,
    is_error: bool,
    /// Result text sent to the model.
    text: []const u8,
    images: []const tools.Image = &.{},
    /// Result content rendered in the UI.
    summary: content.Block = .{},
    expanded: content.Block,
};

pub const Selection = struct {
    type: []const u8 = "selection",
    id: u32,
    parent: ?u32,
    time: i64,
    model: []const u8,
    /// The level the user asked for.
    level: models.Level,
};

pub const Usage = struct {
    type: []const u8 = "usage",
    id: u32,
    parent: ?u32,
    time: i64,
    model: []const u8,
    input: u64,
    output: u64,
    cache_read: u64,
    cache_write: u64,
};

/// Token usage for one provider request.
pub const Request = struct {
    model: []const u8,
    usage: provider.Usage,
};

pub const ParseError = error{
    /// The text is not a session file.
    Invalid,
    /// A newer jig wrote the file.
    UnsupportedVersion,
    OutOfMemory,
};

/// Where a session file is not valid.
pub const Damage = struct {
    /// The first line that is not valid, counted from 1.
    line: usize = 0,
};

/// Parsed contents of a session file.
pub const Loaded = struct {
    id: []const u8,
    /// The conversation, oldest message first.
    history: []Message,
    /// How many messages at the end of `history` are results that the file
    /// does not hold: one for each call that had no result.
    added: usize,
    /// The last selection of the conversation. Null when the file has none.
    selection: ?struct { model: []const u8, level: models.Level },
    /// Cumulative per-model usage across all branches in the file.
    used: models.Used,
    /// The last request of the file. Null when the file has none.
    last_request: ?Request,
    /// The id of the last record. Null when the file has no record.
    leaf: ?u32,
    /// How many bytes of the text are whole lines.
    valid_len: usize,

    pub fn deinit(self: Loaded, gpa: Allocator) void {
        gpa.free(self.id);
        if (self.last_request) |last| gpa.free(last.model);
        for (self.history) |message| message.deinit(gpa);
        gpa.free(self.history);
        if (self.selection) |selection| gpa.free(selection.model);
        var used = self.used;
        models.freeUsed(gpa, &used);
    }
};

pub const Event = struct {
    type: []const u8 = "event",
    id: u32,
    parent: ?u32,
    time: i64,
    /// What raised it, such as the name of a tool.
    source: []const u8,
    text: []const u8,
};

/// A summary took the place of the conversation before the last `kept`
/// messages.
pub const Compaction = struct {
    type: []const u8 = "compaction",
    id: u32,
    parent: ?u32,
    time: i64,
    summary: []const u8,
    /// How many messages at the end of the conversation stay after the summary.
    kept: u32,
    /// Context token count before compaction and estimated count after.
    tokens_before: u64,
    tokens_after: u64,
    /// The full name of the model that wrote the summary.
    model: []const u8,
};

pub const Record = union(enum) {
    user: User,
    event: Event,
    assistant: Assistant,
    tool_result: ToolResult,
    selection: Selection,
    usage: Usage,
    compaction: Compaction,
};

/// A session file as its records.
pub const File = struct {
    id: []const u8,
    /// The records of the conversation, oldest first.
    path: []const Record,
    /// Cumulative per-model usage across all branches in the file.
    used: models.Used,
    /// The usage record that the file got last.
    last_request: ?Usage,
    /// The id of the last record. Null when the file has no record.
    leaf: ?u32,
    /// How many bytes of the text are whole lines.
    valid_len: usize,
};

const Node = struct { parent: ?u32, record: Record };

/// Reads the text of a session file. `arena` owns the result. Drops a last
/// line that has no line break, because it was cut.
pub fn read(arena: Allocator, text: []const u8) ParseError!File {
    return readLines(arena, text, null);
}

fn readLines(arena: Allocator, text: []const u8, damage: ?*Damage) ParseError!File {
    var line_number: usize = 0;
    errdefer if (damage) |found| {
        found.line = line_number;
    };
    var nodes: std.ArrayList(Node) = .empty;
    var header: ?Header = null;
    var valid_len: usize = 0;
    while (std.mem.findScalarPos(u8, text, valid_len, '\n')) |end| {
        const line = text[valid_len..end];
        valid_len = end + 1;
        line_number += 1;
        if (header == null) {
            header = try parseLine(Header, arena, line);
            try checkHeader(header.?);
            continue;
        }
        const kind = try kindOf(arena, line);
        const tag = std.meta.stringToEnum(std.meta.Tag(Record), kind) orelse return error.Invalid;
        const node: Node = switch (tag) {
            inline else => |known| node: {
                const record = try parseLine(@FieldType(Record, @tagName(known)), arena, line);
                if (record.id != nodes.items.len) {
                    return error.Invalid;
                }
                if (record.parent) |parent| if (parent >= record.id) {
                    return error.Invalid;
                };
                break :node .{ .parent = record.parent, .record = @unionInit(Record, @tagName(known), record) };
            },
        };
        try nodes.append(arena, node);
    }
    line_number += 1;
    const head = header orelse return error.Invalid;

    var used: models.Used = .{};
    var last_request: ?Usage = null;
    for (nodes.items) |node| switch (node.record) {
        .usage => |record| {
            try models.addUsed(arena, &used, record.model, tokens(record));
            last_request = record;
        },
        else => {},
    };

    var path: std.ArrayList(Record) = .empty;
    var next: ?u32 = if (nodes.items.len == 0) null else @intCast(nodes.items.len - 1);
    while (next) |index| : (next = nodes.items[index].parent) {
        try path.append(arena, nodes.items[index].record);
    }
    std.mem.reverse(Record, path.items);

    return .{
        .id = head.id,
        .path = path.items,
        .used = used,
        .last_request = last_request,
        .leaf = if (nodes.items.len == 0) null else @intCast(nodes.items.len - 1),
        .valid_len = valid_len,
    };
}

fn checkHeader(header: Header) ParseError!void {
    if (!std.mem.eql(u8, header.type, "session")) {
        return error.Invalid;
    }
    if (header.version != version) {
        return error.UnsupportedVersion;
    }
}

/// The line of a record in its file.
fn lineOf(id: u32) usize {
    return @as(usize, id) + 2;
}

/// Checks that the results at the end of the conversation answer the calls
/// before them in order, so that the calls left without one are known.
fn checkLastResults(path: []const Record, damage: ?*Damage) ParseError!void {
    var calls: []const Assistant.Call = &.{};
    var first = path.len;
    while (first > 0) : (first -= 1) switch (path[first - 1]) {
        .tool_result, .usage, .selection => {},
        .assistant => |record| {
            calls = record.calls;
            break;
        },
        else => break,
    };
    var answered: usize = 0;
    for (path[first..]) |record| if (record == .tool_result) {
        const result = record.tool_result;
        if (answered >= calls.len or !std.mem.eql(u8, calls[answered].id, result.call_id)) {
            if (damage) |found| found.line = lineOf(result.id);
            return error.Invalid;
        }
        answered += 1;
    };
}

/// The token counts of a usage record.
pub fn tokens(record: Usage) provider.Usage {
    return .{
        .input = record.input,
        .output = record.output,
        .cache_read = record.cache_read,
        .cache_write = record.cache_write,
    };
}

/// Parses session file text into state needed to resume a conversation.
/// Caller owns the returned value.
pub fn parse(gpa: Allocator, text: []const u8) ParseError!Loaded {
    return parseLines(gpa, text, null);
}

fn parseLines(gpa: Allocator, text: []const u8, damage: ?*Damage) ParseError!Loaded {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const file = try readLines(arena, text, damage);
    try checkLastResults(file.path, damage);

    var history: std.ArrayList(Message) = .empty;
    errdefer {
        for (history.items) |message| message.deinit(gpa);
        history.deinit(gpa);
    }
    var selection: ?Selection = null;
    for (file.path) |entry| switch (entry) {
        .user => |record| try appendOwned(gpa, &history, .{ .user = record.text }),
        .assistant => |record| {
            const calls = try arena.alloc(provider.ToolCall, record.calls.len);
            for (calls, record.calls) |*call, saved| call.* = .{
                .id = saved.id,
                .name = saved.name,
                .args_json = saved.args,
            };
            try appendOwned(
                gpa,
                &history,
                .{
                    .assistant = .{
                        .text = record.text,
                        .thinking = record.thinking,
                        .tool_calls = calls,
                        .state = record.state,
                    },
                },
            );
        },
        .tool_result => |record| try appendOwned(
            gpa,
            &history,
            .{ .tool_result = .{ .call_id = record.call_id, .text = record.text, .images = record.images } },
        ),
        .event => |record| try appendOwned(
            gpa,
            &history,
            .{ .event = .{ .source = record.source, .text = record.text } },
        ),
        .compaction => |record| try compact(gpa, &history, record),
        .selection => |record| selection = record,
        .usage => {},
    };

    const complete = history.items.len;
    try addMissingResults(gpa, &history);

    const id = try gpa.dupe(u8, file.id);
    errdefer gpa.free(id);
    const model = if (selection) |selected| try gpa.dupe(u8, selected.model) else null;
    errdefer if (model) |name| gpa.free(name);
    const added = history.items.len - complete;
    var used = try models.cloneUsed(gpa, file.used);
    errdefer models.freeUsed(gpa, &used);
    const last_request: ?Request = if (file.last_request) |last|
        .{ .model = try gpa.dupe(u8, last.model), .usage = tokens(last) }
    else
        null;
    return .{
        .last_request = last_request,
        .id = id,
        .history = try history.toOwnedSlice(gpa),
        .added = added,
        .selection = if (selection) |selected| .{ .model = model.?, .level = selected.level } else null,
        .used = used,
        .leaf = file.leaf,
        .valid_len = file.valid_len,
    };
}

/// The type of a record. A record starts with its type, so most lines need
/// no parse to find it.
fn kindOf(arena: Allocator, line: []const u8) ParseError![]const u8 {
    const start = "{\"type\":\"";
    if (std.mem.startsWith(u8, line, start)) {
        if (std.mem.findAnyPos(u8, line, start.len, "\"\\")) |end| {
            if (line[end] == '"') return line[start.len..end];
        }
    }
    return (try parseLine(struct { type: []const u8 }, arena, line)).type;
}

fn parseLine(comptime T: type, arena: Allocator, line: []const u8) ParseError!T {
    return std.json.parseFromSliceLeaky(T, arena, line, .{ .ignore_unknown_fields = true }) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => error.Invalid,
    };
}

/// Appends a copy of `message` that `gpa` owns.
fn appendOwned(gpa: Allocator, history: *std.ArrayList(Message), message: Message) Allocator.Error!void {
    try history.ensureUnusedCapacity(gpa, 1);
    history.appendAssumeCapacity(switch (message) {
        .user => |text| .{ .user = try gpa.dupe(u8, text) },
        .assistant => |assistant| copy: {
            const text = try gpa.dupe(u8, assistant.text);
            errdefer gpa.free(text);
            const thinking = try gpa.dupe(u8, assistant.thinking);
            errdefer gpa.free(thinking);
            const state: ?provider.State = if (assistant.state) |state| try state.dupe(gpa) else null;
            errdefer if (state) |owned| owned.deinit(gpa);
            const calls = try gpa.alloc(provider.ToolCall, assistant.tool_calls.len);
            var done: usize = 0;
            errdefer {
                for (calls[0..done]) |call| call.deinit(gpa);
                gpa.free(calls);
            }
            while (done < calls.len) : (done += 1) {
                calls[done] = try assistant.tool_calls[done].dupe(gpa);
            }
            break :copy .{ .assistant = .{ .text = text, .thinking = thinking, .tool_calls = calls, .state = state } };
        },
        .tool_result => |result| copy: {
            const call_id = try gpa.dupe(u8, result.call_id);
            errdefer gpa.free(call_id);
            const text = try gpa.dupe(u8, result.text);
            errdefer gpa.free(text);
            break :copy .{
                .tool_result = .{
                    .call_id = call_id,
                    .text = text,
                    .images = try provider.dupeImages(gpa, result.images),
                },
            };
        },
        .event => |event| .{ .event = try event.dupe(gpa) },
        .summary => |text| .{ .summary = try gpa.dupe(u8, text) },
    });
}

/// Puts the summary of `record` in the place of all but the last messages of `history`.
fn compact(gpa: Allocator, history: *std.ArrayList(Message), record: Compaction) ParseError!void {
    if (record.kept > history.items.len) return error.Invalid;
    try history.ensureUnusedCapacity(gpa, 1);
    const summary = try gpa.dupe(u8, record.summary);
    const dropped = history.items.len - record.kept;
    for (history.items[0..dropped]) |message| message.deinit(gpa);
    history.replaceRangeAssumeCapacity(0, dropped, &.{.{ .summary = summary }});
}

/// A request with a call that has no result fails. When the conversation ends
/// with calls and not all of their results, adds a result for the other calls.
fn addMissingResults(gpa: Allocator, history: *std.ArrayList(Message)) Allocator.Error!void {
    var last = history.items.len;
    while (last > 0 and history.items[last - 1] == .tool_result) last -= 1;
    if (last == 0 or history.items[last - 1] != .assistant) {
        return;
    }
    const calls = history.items[last - 1].assistant.tool_calls;
    const results = history.items.len - last;
    if (results >= calls.len) {
        return;
    }
    for (calls[results..]) |call| {
        try appendOwned(gpa, history, .{ .tool_result = .{ .call_id = call.id, .text = result_unknown } });
    }
}

/// Writes calls in the form of `Assistant.Call`, without a copy.
const Calls = struct {
    made: []const provider.ToolCall,
    shown: []const ?Assistant.Shown,

    pub fn jsonStringify(self: Calls, json: anytype) !void {
        try json.beginArray();
        for (self.made, 0..) |call, index| {
            const shown = if (index < self.shown.len) self.shown[index] else null;
            try json.write(Assistant.Call{ .id = call.id, .name = call.name, .args = call.args_json, .shown = shown });
        }
        try json.endArray();
    }
};

/// The longest name returned by `safeName`.
pub const max_safe_name = 128;

/// `call_id` as a file name: its first `max_safe_name` bytes, where each
/// byte that is not a letter, a digit, `-` or `_` becomes `_`. Returns
/// `"call"` when `call_id` is empty.
pub fn safeName(buffer: *[max_safe_name]u8, call_id: []const u8) []const u8 {
    if (call_id.len == 0) {
        const fallback = "call";
        @memcpy(buffer[0..fallback.len], fallback);
        return buffer[0..fallback.len];
    }
    const kept = call_id[0..@min(call_id.len, buffer.len)];
    for (kept, buffer[0..kept.len]) |byte, *out| {
        out.* = if (std.ascii.isAlphanumeric(byte) or byte == '-' or byte == '_') byte else '_';
    }
    return buffer[0..kept.len];
}

/// Writes the records of one session, to its file or to memory. One task
/// writes them.
pub const Journal = struct {
    io: Io,
    file: Io.File,
    writer: Io.File.Writer,
    buffer: [4096]u8,
    next_id: u32,
    leaf: ?u32,
    is_open: bool = false,
    /// The records of a journal with no file.
    memory: ?Io.Writer.Allocating = null,
    /// The length of the header in `memory`.
    header_len: usize = 0,
    /// Guards `memory`, which `snapshot` reads from another task.
    lock: Io.Mutex = .init,

    pub const Error = error{WriteFailed};

    /// Makes a journal that keeps its records in memory and writes no
    /// file.
    pub fn createMemory(self: *Journal, gpa: Allocator, io: Io, cwd: []const u8) Error!void {
        self.* = .{
            .io = io,
            .file = undefined,
            .writer = undefined,
            .buffer = undefined,
            .next_id = 0,
            .leaf = null,
            .is_open = true,
            .memory = .init(gpa),
        };
        errdefer self.close();
        try self.write(Header{ .type = "session", .version = version, .id = "", .cwd = cwd, .time = self.now() });
        self.header_len = self.memory.?.written().len;
    }

    /// Forgets the records of a journal with no file and frees their memory.
    pub fn clear(self: *Journal) void {
        const memory = &(self.memory orelse return);
        self.lock.lockUncancelable(self.io);
        defer self.lock.unlock(self.io);
        var fresh: Io.Writer.Allocating = .init(memory.allocator);
        if (fresh.writer.writeAll(memory.written()[0..self.header_len])) {
            memory.deinit();
            memory.* = fresh;
        } else |_| {
            fresh.deinit();
            memory.shrinkRetainingCapacity(self.header_len);
        }
        self.next_id = 0;
        self.leaf = null;
    }

    /// Makes the file of a new session with this id in `dir`. Do not move
    /// the journal after this.
    pub fn create(self: *Journal, io: Io, dir: Io.Dir, id: []const u8, cwd: []const u8) !void {
        var name_buffer: [id_len + extension.len]u8 = undefined;
        const file = try dir.createFile(
            io,
            try fileName(&name_buffer, id),
            .{
                .exclusive = true,
                .read = true,
                .lock = .exclusive,
                .lock_nonblocking = true,
                .permissions = private_file,
            },
        );
        errdefer file.close(io);
        self.start(io, file, 0, null);
        try self.write(Header{ .type = "session", .version = version, .id = id, .cwd = cwd, .time = self.now() });
    }

    /// Makes the file of a subagent's run in `dir`, the directory of the
    /// session `session_id`: `<session id>/agents/<agent id>.jsonl`. Fails
    /// with `error.PathAlreadyExists` when the file exists. Do not move the
    /// journal after this.
    pub fn createAgent(
        self: *Journal,
        io: Io,
        dir: Io.Dir,
        session_id: []const u8,
        agent_id: u32,
        cwd: []const u8,
    ) !void {
        var name_buffer: [id_len + extension.len]u8 = undefined;
        const session = (try fileName(&name_buffer, session_id))[0..id_len];
        const max_agent_id = comptime std.fmt.count("{d}", .{std.math.maxInt(u32)});
        var path_buffer: [id_len + "/agents/".len + max_agent_id + extension.len]u8 = undefined;
        var path: std.ArrayList(u8) = .initBuffer(&path_buffer);
        path.appendSliceAssumeCapacity(session);
        path.appendSliceAssumeCapacity("/agents");
        try dir.createDirPath(io, path.items);
        path.appendAssumeCapacity('/');
        const id_start = path.items.len;
        path.printAssumeCapacity("{d}", .{agent_id});
        const id = path.items[id_start..];
        path.appendSliceAssumeCapacity(extension);
        const file = try dir.createFile(
            io,
            path.items,
            .{ .exclusive = true, .read = true, .permissions = private_file },
        );
        errdefer file.close(io);
        self.start(io, file, 0, null);
        try self.write(Header{ .type = "session", .version = version, .id = id, .cwd = cwd, .time = self.now() });
    }

    /// Resumes the session and holds its exclusive lock until `close`.
    /// Returns `error.WouldBlock` if another writer holds the lock.
    /// Repairs only a last line that was cut. When the file is not valid,
    /// leaves it as it is and sets `damage`. The caller owns the result. Do
    /// not move the open journal.
    pub fn open(self: *Journal, gpa: Allocator, io: Io, dir: Io.Dir, id: []const u8, damage: ?*Damage) !Loaded {
        const span = trace.begin("session.open");
        defer span.end();
        var name_buffer: [id_len + extension.len]u8 = undefined;
        const name = try fileName(&name_buffer, id);
        const file = try dir.openFile(io, name, .{ .mode = .read_write, .lock = .exclusive, .lock_nonblocking = true });
        errdefer file.close(io);
        var buffer: [4096]u8 = undefined;
        var reader = file.reader(io, &buffer);
        const text = try reader.interface.allocRemaining(gpa, .limited(1 << 30));
        defer gpa.free(text);
        const loaded = try parseLines(gpa, text, damage);
        errdefer loaded.deinit(gpa);
        // A line that was cut must not become the start of the next record.
        // A whole file stays as it is, so that reading it is not a use of it.
        if (loaded.valid_len != text.len) {
            try file.setLength(io, loaded.valid_len);
        }
        self.start(io, file, loaded.valid_len, loaded.leaf);
        for (loaded.history[loaded.history.len - loaded.added ..]) |message| {
            try self.toolResult(
                message.tool_result.call_id,
                true,
                result_unknown,
                &.{},
                .{ .text = "interrupted" },
                .{ .text = result_unknown },
            );
        }
        return loaded;
    }

    fn start(self: *Journal, io: Io, file: Io.File, offset: u64, leaf: ?u32) void {
        self.* = .{
            .io = io,
            .file = file,
            .writer = undefined,
            .buffer = undefined,
            .next_id = if (leaf) |id| id + 1 else 0,
            .leaf = leaf,
            .is_open = true,
        };
        self.writer = file.writer(io, &self.buffer);
        self.writer.pos = offset;
    }

    /// The text of the journal as it is now. The caller owns it. Another task
    /// can call this while the task of the journal writes; the text then
    /// ends with the last record that was written whole, or inside the next.
    pub fn snapshot(self: *Journal, gpa: Allocator) ![]u8 {
        if (self.memory) |*memory| {
            self.lock.lockUncancelable(self.io);
            defer self.lock.unlock(self.io);
            return gpa.dupe(u8, memory.written());
        }
        var buffer: [4096]u8 = undefined;
        var reader = self.file.reader(self.io, &buffer);
        return reader.interface.allocRemaining(gpa, .limited(1 << 30));
    }

    pub fn close(self: *Journal) void {
        if (!self.is_open) return;
        self.is_open = false;
        if (self.memory) |*memory| return memory.deinit();
        self.file.close(self.io);
    }

    pub fn event(self: *Journal, source: []const u8, text: []const u8) Error!void {
        return self.record(
            Event{ .id = self.next_id, .parent = self.leaf, .time = self.now(), .source = source, .text = text },
        );
    }

    pub fn user(self: *Journal, text: []const u8) Error!void {
        return self.record(User{ .id = self.next_id, .parent = self.leaf, .time = self.now(), .text = text });
    }

    /// Appends an assistant reply for `model`. `shown` carries per-call UI
    /// display metadata in call order (null or out-of-range means none).
    pub fn assistant(
        self: *Journal,
        model: []const u8,
        reply: provider.Assistant,
        shown: []const ?Assistant.Shown,
    ) Error!void {
        return self.record(.{
            .type = "assistant",
            .id = self.next_id,
            .parent = self.leaf,
            .time = self.now(),
            .model = model,
            .text = reply.text,
            .thinking = reply.thinking,
            .calls = Calls{ .made = reply.tool_calls, .shown = shown },
            .state = reply.state,
        });
    }

    pub fn toolResult(
        self: *Journal,
        call_id: []const u8,
        is_error: bool,
        text: []const u8,
        images: []const tools.Image,
        summary: content.Block,
        expanded: content.Block,
    ) Error!void {
        return self.record(ToolResult{
            .id = self.next_id,
            .parent = self.leaf,
            .time = self.now(),
            .call_id = call_id,
            .is_error = is_error,
            .text = text,
            .images = images,
            .summary = summary,
            .expanded = expanded,
        });
    }

    /// `level` is the level the user asked for.
    pub fn selection(self: *Journal, model: []const u8, level: models.Level) Error!void {
        return self.record(
            Selection{ .id = self.next_id, .parent = self.leaf, .time = self.now(), .model = model, .level = level },
        );
    }

    pub fn compaction(
        self: *Journal,
        summary: []const u8,
        kept: usize,
        tokens_before: u64,
        tokens_after: u64,
        model: []const u8,
    ) Error!void {
        return self.record(Compaction{
            .id = self.next_id,
            .parent = self.leaf,
            .time = self.now(),
            .summary = summary,
            .kept = @intCast(kept),
            .tokens_before = tokens_before,
            .tokens_after = tokens_after,
            .model = model,
        });
    }

    pub fn usage(self: *Journal, model: []const u8, used: provider.Usage) Error!void {
        return self.record(Usage{
            .id = self.next_id,
            .parent = self.leaf,
            .time = self.now(),
            .model = model,
            .input = used.input,
            .output = used.output,
            .cache_read = used.cache_read,
            .cache_write = used.cache_write,
        });
    }

    fn record(self: *Journal, value: anytype) Error!void {
        try self.write(value);
        self.leaf = self.next_id;
        self.next_id += 1;
    }

    fn write(self: *Journal, value: anytype) Error!void {
        const span = trace.begin("session.write");
        defer span.end();
        if (self.memory) |*memory| {
            self.lock.lockUncancelable(self.io);
            defer self.lock.unlock(self.io);
            return writeLine(&memory.writer, value);
        }
        return writeLine(&self.writer.interface, value);
    }

    fn writeLine(out: *Io.Writer, value: anytype) Error!void {
        std.json.Stringify.value(value, .{}, out) catch return error.WriteFailed;
        out.writeByte('\n') catch return error.WriteFailed;
        out.flush() catch return error.WriteFailed;
    }

    fn now(self: *const Journal) i64 {
        return Io.Timestamp.now(self.io, .real).toMilliseconds();
    }
};

fn fileName(buffer: *[id_len + extension.len]u8, id: []const u8) error{InvalidSessionId}![]const u8 {
    if (id.len != id_len) {
        return error.InvalidSessionId;
    }
    for (id) |byte| if (!std.ascii.isAlphanumeric(byte) and byte != '-') {
        return error.InvalidSessionId;
    };
    return std.mem.print(buffer, "{s}" ++ extension, .{id}) catch unreachable;
}

/// A new session id for a session that starts now. Ids sort by their time.
pub fn newId(io: Io) [id_len]u8 {
    var random: [4]u8 = undefined;
    io.random(&random);
    return idAt(Io.Timestamp.now(io, .real).toSeconds(), random);
}

fn idAt(unix_seconds: i64, random: [4]u8) [id_len]u8 {
    const seconds: std.time.epoch.EpochSeconds = .{ .secs = @intCast(@max(unix_seconds, 0)) };
    const year_day = seconds.getEpochDay().calculateYearDay();
    const month_day = year_day.calculateMonthDay();
    const day_seconds = seconds.getDaySeconds();
    var id: [id_len]u8 = undefined;
    _ = std.mem.print(&id, "{d:0>4}{d:0>2}{d:0>2}T{d:0>2}{d:0>2}{d:0>2}-{x}", .{
        year_day.year,
        month_day.month.numeric(),
        @as(u8, month_day.day_index) + 1,
        day_seconds.getHoursIntoDay(),
        day_seconds.getMinutesIntoHour(),
        day_seconds.getSecondsIntoMinute(),
        &random,
    }) catch unreachable;
    return id;
}

/// The directory that holds the session directories of all projects.
pub fn root(arena: Allocator, env: *const std.process.Environ.Map) error{ OutOfMemory, NoHome }![]const u8 {
    if (env.get("XDG_STATE_HOME")) |state| if (state.len > 0) {
        return Io.Dir.path.join(arena, &.{ state, "jig", "sessions" });
    };
    const home = env.get("HOME") orelse return error.NoHome;
    return Io.Dir.path.join(arena, &.{ home, ".local", "state", "jig", "sessions" });
}

/// The name of the session directory of the project at this real path.
pub fn dirName(real_path: []const u8) [16]u8 {
    var digest: [std.crypto.hash.sha2.Sha256.digest_length]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(real_path, &digest, .{});
    return std.fmt.bytesToHex(digest[0..8].*, .lower);
}

/// Opens or creates the session directory for project `cwd` under `root_path`.
/// Equivalent paths to the same directory share one session directory. Caller
/// closes the returned handle.
pub fn openDir(io: Io, root_path: []const u8, cwd: []const u8) !Io.Dir {
    var real_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const real = real_buffer[0..try Io.Dir.cwd().realPathFile(io, cwd, &real_buffer)];
    var path_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const path = try std.mem.print(&path_buffer, "{s}{c}{s}", .{ root_path, Io.Dir.path.sep, dirName(real) });
    _ = try Io.Dir.cwd().createDirPathStatus(io, path, private_dir);
    const dir = try Io.Dir.cwd().openDir(io, path, .{ .iterate = true });
    errdefer dir.close(io);
    // So that a person can find the directory of a project.
    try dir.writeFile(io, .{ .sub_path = "path", .data = real });
    return dir;
}

/// Opens an existing project session directory under `root_path` without
/// creating it. Works even if `cwd` has been deleted, resolving symlinks when
/// present.
pub fn openDirExisting(io: Io, root_path: []const u8, cwd: []const u8) !Io.Dir {
    var path_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const direct = try std.mem.print(&path_buffer, "{s}{c}{s}", .{ root_path, Io.Dir.path.sep, dirName(cwd) });
    if (Io.Dir.cwd().openDir(io, direct, .{ .iterate = true })) |dir| return dir else |err| {
        if (err != error.FileNotFound) return err;
    }
    var real_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const real = real_buffer[0..try Io.Dir.cwd().realPathFile(io, cwd, &real_buffer)];
    const resolved = try std.mem.print(&path_buffer, "{s}{c}{s}", .{ root_path, Io.Dir.path.sep, dirName(real) });
    return Io.Dir.cwd().openDir(io, resolved, .{ .iterate = true });
}

/// Metadata for one saved session returned by `list`.
pub const Summary = struct {
    id: []const u8,
    cwd: []const u8,
    /// Last modification time in Unix milliseconds.
    mtime_ms: i64,
    /// First user prompt, collapsed to a short single line.
    preview: []const u8,
    /// True if an exclusive lock is currently held on the file.
    locked: bool,

    pub fn deinit(self: Summary, gpa: Allocator) void {
        gpa.free(self.id);
        gpa.free(self.cwd);
        gpa.free(self.preview);
    }
};

pub fn freeSummaries(gpa: Allocator, summaries: []const Summary) void {
    for (summaries) |item| item.deinit(gpa);
    gpa.free(summaries);
}

const max_preview_bytes = 120;
const max_preview_line = 64 * 1024;

/// Lists non-empty saved sessions under `root_path`, newest first.
/// When `cwd` is non-null, lists only that project's directory.
/// Returns an empty slice when the target directory does not exist.
pub fn list(gpa: Allocator, io: Io, root_path: []const u8, cwd: ?[]const u8) ![]Summary {
    var results: std.ArrayList(Summary) = .empty;
    errdefer {
        for (results.items) |item| item.deinit(gpa);
        results.deinit(gpa);
    }
    if (cwd) |project| {
        const dir = openDirExisting(io, root_path, project) catch |err| switch (err) {
            error.FileNotFound, error.NotDir => return try results.toOwnedSlice(gpa),
            else => return err,
        };
        defer dir.close(io);
        try scanDir(gpa, io, dir, &results);
    } else {
        const root_dir = Io.Dir.cwd().openDir(io, root_path, .{ .iterate = true }) catch |err| switch (err) {
            error.FileNotFound, error.NotDir => return try results.toOwnedSlice(gpa),
            else => return err,
        };
        defer root_dir.close(io);
        var entries = root_dir.iterate();
        while (try entries.next(io)) |entry| {
            if (entry.kind != .directory) continue;
            const sub = root_dir.openDir(io, entry.name, .{ .iterate = true }) catch continue;
            defer sub.close(io);
            try scanDir(gpa, io, sub, &results);
        }
    }
    std.mem.sort(Summary, results.items, {}, summaryNewer);
    return try results.toOwnedSlice(gpa);
}

fn summaryNewer(_: void, a: Summary, b: Summary) bool {
    if (a.mtime_ms != b.mtime_ms) return a.mtime_ms > b.mtime_ms;
    return std.mem.order(u8, a.id, b.id) == .gt;
}

fn scanDir(gpa: Allocator, io: Io, dir: Io.Dir, results: *std.ArrayList(Summary)) !void {
    var entries = dir.iterate();
    while (try entries.next(io)) |entry| {
        if (entry.name.len != id_len + extension.len or !std.mem.endsWith(u8, entry.name, extension)) {
            continue;
        }
        const summary = (try summarizeFile(gpa, io, dir, entry.name)) orelse continue;
        results.append(gpa, summary) catch |err| {
            summary.deinit(gpa);
            return err;
        };
    }
}

fn summarizeFile(gpa: Allocator, io: Io, dir: Io.Dir, name: []const u8) Allocator.Error!?Summary {
    const stat = dir.statFile(io, name, .{}) catch return null;
    const file = dir.openFile(io, name, .{ .mode = .read_only }) catch return null;
    defer file.close(io);

    var read_buf: [4096]u8 = undefined;
    var reader = file.reader(io, &read_buf);
    var line: Io.Writer.Allocating = .init(gpa);
    defer line.deinit();

    _ = reader.interface.streamDelimiterLimit(&line.writer, '\n', .limited(max_header_len)) catch return null;
    _ = reader.interface.takeByte() catch return null;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const header_line = try arena_state.allocator().dupe(u8, line.written());
    const header = parseLine(Header, arena_state.allocator(), header_line) catch return null;
    checkHeader(header) catch return null;
    if (!std.mem.eql(u8, header.id, name[0..id_len])) return null;

    var has_message = false;
    var preview: []u8 = &.{};
    errdefer gpa.free(preview);

    const max_scan_lines = 100_000;
    for (0..max_scan_lines) |_| {
        line.clearRetainingCapacity();
        const complete = blk: {
            _ = reader.interface.streamDelimiterLimit(
                &line.writer,
                '\n',
                .limited(max_preview_line),
            ) catch |err| switch (err) {
                error.StreamTooLong => break :blk false,
                error.ReadFailed => break,
                error.WriteFailed => return error.OutOfMemory,
            };
            break :blk true;
        };
        if (complete) {
            _ = reader.interface.takeByte() catch break;
        } else {
            _ = reader.interface.discardDelimiterInclusive('\n') catch break;
        }
        const kind = kindPrefix(line.written()) orelse continue;
        if (std.mem.eql(u8, kind, "user")) {
            has_message = true;
            if (complete) {
                var msg_arena: std.heap.ArenaAllocator = .init(gpa);
                defer msg_arena.deinit();
                if (parseLine(struct { text: []const u8 }, msg_arena.allocator(), line.written())) |parsed| {
                    preview = try formatPreview(gpa, parsed.text);
                } else |_| {}
            }
            break;
        }
        if (std.mem.eql(u8, kind, "assistant")) {
            has_message = true;
        }
    }

    if (!has_message) {
        gpa.free(preview);
        return null;
    }

    const id_copy = try gpa.dupe(u8, header.id);
    errdefer gpa.free(id_copy);
    const cwd_copy = try gpa.dupe(u8, header.cwd);
    errdefer gpa.free(cwd_copy);

    return .{
        .id = id_copy,
        .cwd = cwd_copy,
        .mtime_ms = @intCast(@divTrunc(stat.mtime.nanoseconds, std.time.ns_per_ms)),
        .preview = preview,
        .locked = isLocked(io, dir, name),
    };
}

fn kindPrefix(line: []const u8) ?[]const u8 {
    const start = "{\"type\":\"";
    if (!std.mem.startsWith(u8, line, start)) return null;
    const end = std.mem.findAnyPos(u8, line, start.len, "\"\\") orelse return null;
    if (line[end] != '"') return null;
    return line[start.len..end];
}

fn isLocked(io: Io, dir: Io.Dir, name: []const u8) bool {
    const file = dir.openFile(io, name, .{ .lock = .shared, .lock_nonblocking = true }) catch |err| {
        return err == error.WouldBlock;
    };
    file.close(io);
    return false;
}

/// Collapses whitespace runs to single spaces, trims edges, and caps at
/// `max_preview_bytes` on a UTF-8 codepoint boundary.
fn formatPreview(gpa: Allocator, text: []const u8) Allocator.Error![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    var in_space = false;
    var index: usize = 0;
    while (index < text.len) {
        const byte = text[index];
        if (std.ascii.isWhitespace(byte)) {
            if (out.items.len > 0) in_space = true;
            index += 1;
            continue;
        }
        const seq_len: usize = std.unicode.utf8ByteSequenceLength(byte) catch 1;
        const end = @min(index + seq_len, text.len);
        const need = (if (in_space) @as(usize, 1) else 0) + (end - index);
        if (out.items.len + need > max_preview_bytes) break;
        if (in_space) {
            try out.append(gpa, ' ');
            in_space = false;
        }
        try out.appendSlice(gpa, text[index..end]);
        index = end;
    }
    return try out.toOwnedSlice(gpa);
}

/// The id of the session in `dir` that was written to last, or null when
/// `dir` has none. Skips a session with no record.
pub fn lastUsed(gpa: Allocator, io: Io, dir: Io.Dir) !?[id_len]u8 {
    var best: ?[id_len]u8 = null;
    var best_time: i96 = undefined;
    var entries = dir.iterate();
    while (try entries.next(io)) |entry| {
        if (entry.name.len != id_len + extension.len or !std.mem.endsWith(u8, entry.name, extension)) {
            continue;
        }
        const id = entry.name[0..id_len];
        const stat = try dir.statFile(io, entry.name, .{});
        const time = stat.mtime.nanoseconds;
        // Of two sessions with the same time, the one that started later.
        if (best) |previous| {
            if (time < best_time or (time == best_time and std.mem.order(u8, id, &previous) != .gt)) continue;
        }
        if (stat.size <= max_header_len and isEmpty(gpa, io, dir, entry.name)) continue;
        best = id.*;
        best_time = time;
    }
    return best;
}

/// The longest header that `Journal.create` writes: JSON escapes a byte of
/// the cwd as at most 6 bytes.
const max_header_len = ("{\"type\":\"session\",\"version\":4294967295,\"id\":\"\",\"cwd\":\"\"," ++
    "\"time\":-9223372036854775808}\n").len +
    id_len + 6 * std.fs.max_path_bytes;

/// Whether the session file holds only a valid header. A file that is in
/// use, cannot be read, or is not valid is not empty, so that opening it
/// reports the reason.
fn isEmpty(gpa: Allocator, io: Io, dir: Io.Dir, name: []const u8) bool {
    const file = dir.openFile(io, name, .{ .lock = .shared, .lock_nonblocking = true }) catch return false;
    defer file.close(io);
    var buffer: [4096]u8 = undefined;
    var reader = file.reader(io, &buffer);
    const text = reader.interface.allocRemaining(gpa, .limited(max_header_len + 1)) catch return false;
    defer gpa.free(text);
    if (text.len == 0 or text.len > max_header_len or std.mem.findScalar(u8, text, '\n') != text.len - 1) return false;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    checkHeader(parseLine(Header, arena.allocator(), text[0 .. text.len - 1]) catch return false) catch return false;
    return true;
}

const testing = std.testing;
const helpers = @import("testing.zig");

/// Sets when the session file `id` was last written, in seconds since 1970.
fn setModified(io: Io, dir: Io.Dir, id: []const u8, seconds: i64) !void {
    var name_buffer: [id_len + extension.len]u8 = undefined;
    const file = try dir.openFile(io, try fileName(&name_buffer, id), .{ .mode = .read_write });
    defer file.close(io);
    try file.setTimestamps(io, .{ .modify_timestamp = .{ .new = .fromNanoseconds(seconds * std.time.ns_per_s) } });
}

const test_entries = [_]models.Entry{
    .{
        .name = "kimi-k2.6",
        .id = "k",
        .provider = "p",
        .max_output = 0,
        .cost = .{ .input = 0.95, .output = 4.00, .cache_read = 0.16 },
    },
    .{
        .name = "gpt-oss-120b",
        .id = "g",
        .provider = "p",
        .max_output = 0,
        .cost = .{ .input = 0.35, .output = 0.75, .cache_read = 0.35 },
    },
};
const test_id = "20260102T030405-0123abcd";

fn expectHistory(expected: []const Message, actual: []const Message) !void {
    try testing.expectEqualDeep(expected, actual);
}

fn readSession(dir: Io.Dir, gpa: Allocator) ![]u8 {
    return dir.readFileAlloc(testing.io, test_id ++ extension, gpa, .limited(1 << 20));
}

test "a session that was written loads with the same history, selection and totals" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const call = helpers.toolCall("call-1", "read", "{\"path\":\"a\"}");

    var journal: Journal = undefined;
    try journal.create(testing.io, tmp.dir, test_id, "/work");
    try journal.selection("kimi-k2.6", .high);
    try journal.user("read \"a\"\nplease");
    try journal.usage("kimi-k2.6", .{ .input = 1_000_000, .output = 10, .cache_read = 5 });
    try journal.assistant(
        "kimi-k2.6",
        .{
            .text = "ok",
            .thinking = "hm",
            .tool_calls = &.{call},
            .state = .{ .shape = .anthropic_messages, .model = "p/m", .json = "[{\"type\":\"thinking\"}]" },
        },
        &.{},
    );
    try journal.toolResult(
        "call-1",
        false,
        "content",
        &.{.{ .media_type = "image/png", .data = "iVBO" }},
        .{ .text = "1 line" },
        .{ .text = "content", .runs = &.{.{ .start = 0, .len = 7, .style = .{ .bold = true } }} },
    );
    try journal.selection("gpt-oss-120b", .low);
    try journal.usage("gpt-oss-120b", .{ .input = 2_000_000 });
    try journal.usage("gone", .{ .input = 3 });
    try journal.assistant("gpt-oss-120b", .{ .text = "done", .tool_calls = &.{} }, &.{});
    try journal.event("bash", "job 1 ended");
    journal.close();

    var reopened: Journal = undefined;
    const loaded = try reopened.open(testing.allocator, testing.io, tmp.dir, test_id, null);
    defer loaded.deinit(testing.allocator);
    defer reopened.close();

    try testing.expectEqualStrings(test_id, loaded.id);
    try expectHistory(&.{
        .{ .user = "read \"a\"\nplease" },
        .{
            .assistant = .{
                .text = "ok",
                .thinking = "hm",
                .tool_calls = &.{call},
                .state = .{ .shape = .anthropic_messages, .model = "p/m", .json = "[{\"type\":\"thinking\"}]" },
            },
        },
        .{
            .tool_result = .{
                .call_id = "call-1",
                .text = "content",
                .images = &.{.{ .media_type = "image/png", .data = "iVBO" }},
            },
        },
        .{ .assistant = .{ .text = "done", .tool_calls = &.{} } },
        .{ .event = .{ .source = "bash", .text = "job 1 ended" } },
    }, loaded.history);
    try testing.expectEqual(0, loaded.added);
    try testing.expectEqualStrings("gpt-oss-120b", loaded.selection.?.model);
    try testing.expectEqual(models.Level.low, loaded.selection.?.level);
    try testing.expectEqual(3, loaded.used.map.count());
    try testing.expectEqual(
        provider.Usage{ .input = 1_000_000, .output = 10, .cache_read = 5 },
        loaded.used.map.get("kimi-k2.6").?,
    );
    try testing.expectEqual(
        provider.Usage{ .input = 3_000_003, .output = 10, .cache_read = 5 },
        models.totalOf(loaded.used),
    );
    // kimi: 0.95 + 10 * 4.00 / 1M + 5 * 0.16 / 1M. gpt-oss: 2 * 0.35. A model without a price adds none.
    const spent: models.Spent = .of(&test_entries, loaded.used);
    try testing.expectApproxEqAbs(@as(f64, 0.95 + 0.00004 + 0.0000008 + 0.70), spent.usd, 1e-9);
    try testing.expectEqual(1, spent.unpriced);
}

test "reopened session continues appending to one parent chain" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    var journal: Journal = undefined;
    try journal.create(testing.io, tmp.dir, test_id, "/work");
    try journal.user("one");
    try journal.assistant("fake", .{ .text = "first", .tool_calls = &.{} }, &.{});
    journal.close();

    {
        var again: Journal = undefined;
        const loaded = try again.open(testing.allocator, testing.io, tmp.dir, test_id, null);
        defer loaded.deinit(testing.allocator);
        defer again.close();
        try again.user("two");
    }

    const text = try readSession(tmp.dir, testing.allocator);
    defer testing.allocator.free(text);
    const loaded = try parse(testing.allocator, text);
    defer loaded.deinit(testing.allocator);
    try expectHistory(&.{
        .{ .user = "one" },
        .{ .assistant = .{ .text = "first", .tool_calls = &.{} } },
        .{ .user = "two" },
    }, loaded.history);
    try testing.expectEqual(2, loaded.leaf.?);
    try testing.expect(std.mem.find(u8, text, "\"id\":2,\"parent\":1,") != null);
    try testing.expectEqual(null, loaded.selection);
}

test "compaction replaces earlier messages with summary and subsequent ones replace it" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    var journal: Journal = undefined;
    try journal.create(testing.io, tmp.dir, test_id, "/work");
    try journal.user("one");
    try journal.assistant("fake", .{ .text = "first", .tool_calls = &.{} }, &.{});
    try journal.user("two");
    try journal.compaction("about one", 1, 900, 30, "p/m");
    try journal.assistant("fake", .{ .text = "second", .tool_calls = &.{} }, &.{});
    {
        const text = try readSession(tmp.dir, testing.allocator);
        defer testing.allocator.free(text);
        const loaded = try parse(testing.allocator, text);
        defer loaded.deinit(testing.allocator);
        try expectHistory(&.{
            .{ .summary = "about one" },
            .{ .user = "two" },
            .{ .assistant = .{ .text = "second", .tool_calls = &.{} } },
        }, loaded.history);
    }
    try journal.compaction("about all", 0, 400, 10, "p/m");
    journal.close();

    const text = try readSession(tmp.dir, testing.allocator);
    defer testing.allocator.free(text);
    const loaded = try parse(testing.allocator, text);
    defer loaded.deinit(testing.allocator);
    try expectHistory(&.{.{ .summary = "about all" }}, loaded.history);
}

test "a compaction that keeps more messages than the conversation has is not valid" {
    const text =
        \\{"type":"session","version":1,"id":"20260102T030405-0123abcd","cwd":"/","time":0}
        \\{"type":"user","id":0,"parent":null,"time":0,"text":"one"}
    ++ "\n{\"type\":\"compaction\",\"id\":1,\"parent\":0,\"time\":0,\"summary\":\"s\",\"kept\":2," ++
        "\"tokens_before\":1,\"tokens_after\":1,\"model\":\"m\"}\n" ++
        \\
    ;
    try testing.expectError(error.Invalid, parse(testing.allocator, text));
}

test "a new session is private and allows only one writer" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    const cwd = buffer[0..try tmp.dir.realPath(io, &buffer)];
    var root_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const session_root = try std.mem.print(&root_buffer, "{s}/sessions", .{cwd});
    const dir = try openDir(io, session_root, cwd);
    defer dir.close(io);
    var first: Journal = undefined;
    var second: Journal = undefined;
    {
        try first.create(io, dir, test_id, cwd);
        defer first.close();
        try first.user("one");
        if (second.open(testing.allocator, io, dir, test_id, null)) |loaded| {
            defer loaded.deinit(testing.allocator);
            defer second.close();
            return error.SessionOpenedTwice;
        } else |err| try testing.expectEqual(error.WouldBlock, err);
        if (@hasDecl(Permissions, "toMode")) {
            try testing.expectEqual(0o600, (try first.file.stat(io)).permissions.toMode() & 0o777);
            try testing.expectEqual(0o700, (try dir.stat(io)).permissions.toMode() & 0o777);
        }
    }
    const loaded = try second.open(testing.allocator, io, dir, test_id, null);
    defer loaded.deinit(testing.allocator);
    defer second.close();
    try expectHistory(&.{.{ .user = "one" }}, loaded.history);
}

test "a call id becomes a file name of letters, digits, dashes and underscores" {
    var buffer: [max_safe_name]u8 = undefined;
    try testing.expectEqualStrings("toolu_01_a", safeName(&buffer, "toolu/01:a"));
    try testing.expectEqualStrings("call", safeName(&buffer, ""));
}

test "the file of a subagent goes below its session, named after its id" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var journal: Journal = undefined;
    try journal.createAgent(io, tmp.dir, test_id, 12, "/work");
    try journal.user("find x");
    journal.close();

    const text = try tmp.dir.readFileAlloc(io, test_id ++ "/agents/12.jsonl", testing.allocator, .limited(4096));
    defer testing.allocator.free(text);
    try testing.expect(std.mem.find(u8, text, "\"id\":\"12\"") != null);
    try testing.expect(std.mem.find(u8, text, "find x") != null);
    try testing.expectError(error.PathAlreadyExists, journal.createAgent(io, tmp.dir, test_id, 12, "/work"));
}

test "truncated trailing line is ignored on load and next record starts cleanly" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    var journal: Journal = undefined;
    try journal.create(testing.io, tmp.dir, test_id, "/work");
    try journal.user("one");
    try journal.writer.interface.writeAll("{\"type\":\"user\",\"id\":1,\"parent\":0,\"time\":5,\"text\":\"cu");
    try journal.writer.interface.flush();
    journal.close();

    {
        var again: Journal = undefined;
        const loaded = try again.open(testing.allocator, testing.io, tmp.dir, test_id, null);
        defer loaded.deinit(testing.allocator);
        defer again.close();
        try expectHistory(&.{.{ .user = "one" }}, loaded.history);
        try again.user("two");
    }

    const text = try readSession(tmp.dir, testing.allocator);
    defer testing.allocator.free(text);
    const loaded = try parse(testing.allocator, text);
    defer loaded.deinit(testing.allocator);
    try expectHistory(&.{ .{ .user = "one" }, .{ .user = "two" } }, loaded.history);
    try testing.expectEqual(text.len, loaded.valid_len);
}

test "dangling tool calls get synthetic error results persisted on reopen" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const calls = [_]provider.ToolCall{
        helpers.toolCall("call-1", "read", "{}"),
        helpers.toolCall("call-2", "bash", "{}"),
        helpers.toolCall("call-3", "bash", "{}"),
    };
    const expected = [_]Message{
        .{ .user = "go" },
        .{ .assistant = .{ .text = "", .tool_calls = &calls } },
        .{ .tool_result = .{ .call_id = "call-1", .text = "content" } },
        .{ .tool_result = .{ .call_id = "call-2", .text = "result unknown: the core stopped" } },
        .{ .tool_result = .{ .call_id = "call-3", .text = "result unknown: the core stopped" } },
    };

    var journal: Journal = undefined;
    try journal.create(testing.io, tmp.dir, test_id, "/work");
    try journal.user("go");
    try journal.assistant("fake", .{ .text = "", .tool_calls = &calls }, &.{});
    try journal.toolResult("call-1", false, "content", &.{}, .{}, .{});
    journal.close();

    {
        var again: Journal = undefined;
        const loaded = try again.open(testing.allocator, testing.io, tmp.dir, test_id, null);
        defer loaded.deinit(testing.allocator);
        defer again.close();
        try expectHistory(&expected, loaded.history);
        try testing.expectEqual(2, loaded.added);
    }

    const text = try readSession(tmp.dir, testing.allocator);
    defer testing.allocator.free(text);
    const loaded = try parse(testing.allocator, text);
    defer loaded.deinit(testing.allocator);
    try expectHistory(&expected, loaded.history);
    try testing.expectEqual(0, loaded.added);

    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const file = try read(arena_state.allocator(), text);
    const written = file.path[file.path.len - 1].tool_result;
    try testing.expect(written.is_error);
    try testing.expectEqualStrings("interrupted", written.summary.text);
}

test "invalid complete record fails open with line number without altering file" {
    const header = "{\"type\":\"session\",\"version\":1,\"id\":\"" ++ test_id ++ "\",\"cwd\":\"/work\",\"time\":1}\n";
    const user = "{\"type\":\"user\",\"id\":0,\"parent\":null,\"time\":2,\"text\":\"one\"}\n";
    const calls = "{\"type\":\"assistant\",\"id\":1,\"parent\":0,\"time\":3,\"model\":\"fake\",\"text\":\"\"," ++
        "\"calls\":[{\"id\":\"c1\",\"name\":\"bash\",\"args\":\"{}\"},{\"id\":\"c2\",\"name\":\"bash\"," ++
        "\"args\":\"{}\"}]}\n";
    const usage = "{\"type\":\"usage\",\"id\":2,\"parent\":1,\"time\":3,\"model\":\"fake\",\"input\":1,\"output\":1," ++
        "\"cache_read\":0,\"cache_write\":0}\n";
    const cases = [_]struct { usize, []const u8 }{
        .{ 3, header ++ user ++ "not json\n" ++ "{\"type\":\"user\",\"id\":2,\"parent\":1,\"time\":3,\"text\":\"cu" },
        .{ 1, "{\"version\":1,\"id\":\"" ++ test_id ++ "\",\"cwd\":\"/work\",\"time\":1}\n" ++ user },
        .{ 3, header ++ user ++ "{\"type\":\"user\",\"id\":1,\"parent\":0,\"time\":3,\"text\":\"cut\"\n" },
        .{
            3,
            header ++ user ++ "{\"type\":\"tool_result\",\"id\":1,\"parent\":0,\"time\":3,\"call_id\":\"c1\"," ++
                "\"is_error\":false,\"text\":\"\",\"expanded\":{}}\n",
        },
        .{
            5,
            header ++ user ++ calls ++ usage ++ "{\"type\":\"tool_result\",\"id\":3,\"parent\":2,\"time\":3," ++
                "\"call_id\":\"c2\",\"is_error\":false,\"text\":\"\",\"expanded\":{}}\n",
        },
        .{ 6, header ++ user ++ calls ++ usage ++
            "{\"type\":\"tool_result\",\"id\":3,\"parent\":2,\"time\":3,\"call_id\":\"c1\",\"is_error\":false," ++
            "\"text\":\"\",\"expanded\":{}}\n" ++
            "{\"type\":\"tool_result\",\"id\":4,\"parent\":3,\"time\":3,\"call_id\":\"c1\",\"is_error\":false," ++
            "\"text\":\"\",\"expanded\":{}}\n" },
    };
    for (cases) |case| {
        var tmp = testing.tmpDir(.{});
        defer tmp.cleanup();
        try tmp.dir.writeFile(testing.io, .{ .sub_path = test_id ++ extension, .data = case[1] });

        var journal: Journal = undefined;
        var damage: Damage = .{};
        try testing.expectError(error.Invalid, journal.open(testing.allocator, testing.io, tmp.dir, test_id, &damage));
        try testing.expectEqual(case[0], damage.line);
        const after = try readSession(tmp.dir, testing.allocator);
        defer testing.allocator.free(after);
        try testing.expectEqualStrings(case[1], after);
    }
}

test "conversation follows active branch while usage aggregates all branches" {
    const text =
        \\{"type":"session","version":1,"id":"20260102T030405-0123abcd","cwd":"/work","time":1}
        \\{"type":"user","id":0,"parent":null,"time":2,"text":"root"}
        \\{"type":"selection","id":1,"parent":0,"time":2,"model":"fake","level":"off"}
        \\{"type":"usage","id":2,"parent":1,"time":2,"model":"fake","input":5,"output":1,"cache_read":0,"cache_write":0}
        \\{"type":"assistant","id":3,"parent":2,"time":3,"model":"fake","text":"left","later_field":true}
        \\{"id":4,"parent":0,"type":"user","time":4,"text":"branch"}
        \\{"type":"usage","id":5,"parent":4,"time":4,"model":"fake","input":7,"output":2,"cache_read":0,"cache_write":0}
        \\{"type":"assistant","id":6,"parent":5,"time":5,"model":"fake","text":"right"}
        \\
    ;
    const loaded = try parse(testing.allocator, text);
    defer loaded.deinit(testing.allocator);

    try expectHistory(&.{
        .{ .user = "root" },
        .{ .user = "branch" },
        .{ .assistant = .{ .text = "right", .tool_calls = &.{} } },
    }, loaded.history);
    try testing.expectEqual(null, loaded.selection);
    try testing.expectEqual(provider.Usage{ .input = 12, .output = 3 }, models.totalOf(loaded.used));
    try testing.expectEqualStrings("fake", loaded.last_request.?.model);
    try testing.expectEqual(7, loaded.last_request.?.usage.input);
    try testing.expectEqual(6, loaded.leaf.?);
}

test "a file with only a header is an empty session" {
    const text = "{\"type\":\"session\",\"version\":1,\"id\":\"" ++ test_id ++ "\",\"cwd\":\"/work\",\"time\":1}\n";
    const loaded = try parse(testing.allocator, text);
    defer loaded.deinit(testing.allocator);
    try testing.expectEqual(0, loaded.history.len);
    try testing.expectEqual(null, loaded.leaf);
    try testing.expectEqual(0, loaded.used.map.count());
}

test "text that is not a session file of this version is refused" {
    const header = "{\"type\":\"session\",\"version\":1,\"id\":\"" ++ test_id ++ "\",\"cwd\":\"/work\",\"time\":1}\n";
    const cases = [_]struct { ParseError, []const u8 }{
        .{ error.Invalid, "" },
        .{ error.Invalid, header[0 .. header.len - 1] },
        .{ error.Invalid, "{\"type\":\"user\",\"id\":0,\"parent\":null,\"time\":2,\"text\":\"root\"}\n" },
        .{ error.UnsupportedVersion, "{\"type\":\"session\",\"version\":2,\"id\":\"x\",\"cwd\":\"/\",\"time\":1}\n" },
        .{ error.Invalid, header ++ "not json\n" },
        .{ error.Invalid, header ++ "\n" },
        .{ error.Invalid, header ++ "{\"type\":\"summary\",\"id\":0,\"parent\":null,\"time\":2}\n" },
        .{
            error.Invalid,
            header ++ "{\"type\":\"user\",\"id\":1,\"parent\":null,\"time\":2,\"text\":\"skipped an id\"}\n",
        },
        .{ error.Invalid, header ++ "{\"type\":\"user\",\"id\":0,\"parent\":0,\"time\":2,\"text\":\"own parent\"}\n" },
        .{ error.Invalid, header ++ "{\"type\":\"user\",\"id\":0,\"parent\":null,\"time\":2}\n" },
    };
    for (cases) |case| {
        try testing.expectError(case[0], parse(testing.allocator, case[1]));
    }
}

fn parseAndFree(gpa: Allocator, text: []const u8) !void {
    const loaded = try parse(gpa, text);
    loaded.deinit(gpa);
}

test "a state written without its model loads with no model, so no model reads it" {
    const text =
        \\{"type":"session","version":1,"id":"20260102T030405-0123abcd","cwd":"/work","time":1}
        \\{"type":"user","id":0,"parent":null,"time":2,"text":"a"}
    ++ "\n{\"type\":\"assistant\",\"id\":1,\"parent\":0,\"time\":3,\"model\":\"fake\",\"text\":\"b\"," ++
        "\"state\":{\"shape\":\"anthropic_messages\",\"json\":\"[1]\"}}\n" ++
        \\
    ;
    const loaded = try parse(testing.allocator, text);
    defer loaded.deinit(testing.allocator);
    const state = loaded.history[1].assistant.state.?;
    try testing.expectEqualStrings("", state.model);
    try testing.expectEqualStrings("[1]", state.json);
    for (test_entries) |entry| try testing.expect(!entry.isNamed(state.model));
}

test "a failed allocation while a session loads leaks nothing" {
    const text =
        \\{"type":"session","version":1,"id":"20260102T030405-0123abcd","cwd":"/work","time":1}
        \\{"type":"selection","id":0,"parent":null,"time":2,"model":"fake","level":"off"}
        \\{"type":"user","id":1,"parent":0,"time":2,"text":"root"}
    ++ "\n{\"type\":\"assistant\",\"id\":2,\"parent\":1,\"time\":3,\"model\":\"fake\",\"text\":\"a\"," ++
        "\"thinking\":\"t\",\"calls\":[{\"id\":\"c1\",\"name\":\"read\",\"args\":\"{}\"},{\"id\":\"c2\"," ++
        "\"name\":\"read\",\"args\":\"{}\"}]}\n" ++
        "{\"type\":\"tool_result\",\"id\":3,\"parent\":2,\"time\":3,\"call_id\":\"c1\",\"is_error\":false," ++
        "\"text\":\"r\",\"summary\":{\"text\":\"r\",\"runs\":[]},\"expanded\":{\"text\":\"r\",\"runs\":[]}}\n" ++
        \\
    ;
    try testing.checkAllAllocationFailures(testing.allocator, parseAndFree, .{text});
}

test "opening a session holds at most 4 times the file" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const result = try testing.allocator.alloc(u8, 1024);
    defer testing.allocator.free(result);
    @memset(result, 'x');

    var journal: Journal = undefined;
    try journal.create(testing.io, tmp.dir, test_id, "/work");
    for (0..50) |turn| {
        var id_buffer: [16]u8 = undefined;
        const call_id = try std.mem.print(&id_buffer, "call-{d}", .{turn});
        try journal.user("a question about the code");
        try journal.assistant("fake", .{
            .text = "an answer",
            .tool_calls = &.{.{ .id = call_id, .name = "read", .args_json = "{}" }},
        }, &.{});
        try journal.toolResult(call_id, false, result, &.{}, .{ .text = "a result" }, .{ .text = result });
    }
    const written = try journal.snapshot(testing.allocator);
    defer testing.allocator.free(written);
    journal.close();

    var counting = CountingAllocator.init(testing.allocator);
    var reopened: Journal = undefined;
    const loaded = try reopened.open(counting.allocator(), testing.io, tmp.dir, test_id, null);
    const counts = counting.counts();
    loaded.deinit(counting.allocator());
    reopened.close();

    try testing.expectEqual(150, loaded.history.len);
    try testing.expectEqual(counts.allocations, counting.counts().frees);
    try testing.expect(counts.bytes <= written.len * 5);
    try testing.expect(counts.peak <= written.len * 4);
}

test "a session id holds its time and ids sort by time" {
    try testing.expectEqualStrings("20260102T030405-0123abcd", &idAt(1767323045, .{ 0x01, 0x23, 0xab, 0xcd }));
    try testing.expectEqualStrings("19700101T000000-ffffffff", &idAt(0, .{ 0xff, 0xff, 0xff, 0xff }));
    const early = idAt(1767323045, .{ 0xff, 0xff, 0xff, 0xff });
    const late = idAt(1767323046, .{ 0, 0, 0, 0 });
    try testing.expectEqual(.lt, std.mem.order(u8, &early, &late));
}

test "a session id that could name another file is refused" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var journal: Journal = undefined;
    try testing.expectError(
        error.InvalidSessionId,
        journal.create(testing.io, tmp.dir, "../../../../etc/passwd-0123", "/work"),
    );
    try testing.expectError(error.InvalidSessionId, journal.create(testing.io, tmp.dir, "short", "/work"));
}

test "the sessions are below XDG_STATE_HOME, or below the home directory" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var env: std.process.Environ.Map = .init(testing.allocator);
    defer env.deinit();
    try testing.expectError(error.NoHome, root(arena, &env));
    try env.put("HOME", "/home/me");
    try testing.expectEqualStrings("/home/me/.local/state/jig/sessions", try root(arena, &env));
    try env.put("XDG_STATE_HOME", "");
    try testing.expectEqualStrings("/home/me/.local/state/jig/sessions", try root(arena, &env));
    try env.put("XDG_STATE_HOME", "/state");
    try testing.expectEqualStrings("/state/jig/sessions", try root(arena, &env));
}

test "equivalent cwd paths map to same session directory while distinct paths differ" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    const base = buffer[0..try tmp.dir.realPath(io, &buffer)];
    try tmp.dir.createDirPath(io, "project");
    try tmp.dir.createDirPath(io, "other");
    try tmp.dir.symLink(io, "project", "link", .{});
    const sessions = try Io.Dir.path.join(arena, &.{ base, "state" });
    const project = try Io.Dir.path.join(arena, &.{ base, "project" });

    var journal: Journal = undefined;
    {
        const dir = try openDir(io, sessions, project);
        defer dir.close(io);
        try testing.expectEqual(null, try lastUsed(testing.allocator, io, dir));
        // Files written one after the other can have the same time, so each one gets its own.
        for ([_][]const u8{
            "20260102T030405-0123abcd",
            "20260102T030406-00000000",
            "20260101T235959-ffffffff",
        }, 1..) |id, second| {
            try journal.create(io, dir, id, project);
            try journal.user("hi");
            journal.close();
            try setModified(io, dir, id, @intCast(second));
        }
    }
    {
        const dir = try openDir(io, sessions, try Io.Dir.path.join(arena, &.{ base, "link" }));
        defer dir.close(io);
        try testing.expectEqualStrings("20260101T235959-ffffffff", &(try lastUsed(testing.allocator, io, dir)).?);

        // A session that was started earlier and used later is the one to go on with.
        const loaded = try journal.open(testing.allocator, io, dir, "20260102T030405-0123abcd", null);
        loaded.deinit(testing.allocator);
        try journal.user("more");
        journal.close();
        try testing.expectEqualStrings("20260102T030405-0123abcd", &(try lastUsed(testing.allocator, io, dir)).?);
    }
    {
        const dir = try openDir(io, sessions, try Io.Dir.path.join(arena, &.{ base, "other" }));
        defer dir.close(io);
        try testing.expectEqual(null, try lastUsed(testing.allocator, io, dir));

        try journal.create(io, dir, "20260103T000000-00000000", project);
        journal.close();
        try testing.expectEqual(null, try lastUsed(testing.allocator, io, dir));
        try journal.create(io, dir, "20260102T000000-00000000", project);
        try journal.user("hi");
        journal.close();
        try setModified(io, dir, "20260102T000000-00000000", 1);
        try setModified(io, dir, "20260103T000000-00000000", 3);
        try testing.expectEqualStrings("20260102T000000-00000000", &(try lastUsed(testing.allocator, io, dir)).?);
        const empty = try journal.open(testing.allocator, io, dir, "20260103T000000-00000000", null);
        empty.deinit(testing.allocator);
        journal.close();
        try setModified(io, dir, "20260103T000000-00000000", 3);

        // A damaged session is not skipped, so that opening it reports what is wrong.
        const newer = "20260102T120000-00000000";
        const long_cwd: [max_header_len]u8 = @splat('w');
        const long_header = "{\"type\":\"session\",\"version\":1,\"id\":\"" ++ newer ++
            "\",\"cwd\":\"/" ++ long_cwd ++ "\",\"time\":1}\n";
        for ([_][]const u8{
            "{\"type\":\"session\"}\nnot json\n",
            "not json\n",
            "{\"type\":\"session\",\"version\":2,\"id\":\"" ++ newer ++ "\",\"cwd\":\"/w\",\"time\":1}\n",
            "{\"version\":1,\"id\":\"" ++ newer ++ "\",\"cwd\":\"/w\",\"time\":1}\n",
            long_header,
        }) |data| {
            try dir.writeFile(io, .{ .sub_path = newer ++ extension, .data = data });
            try setModified(io, dir, newer, 2);
            try testing.expectEqualStrings(newer, &(try lastUsed(testing.allocator, io, dir)).?);
            try dir.deleteFile(io, newer ++ extension);
        }

        // A header that a journal writes for the longest cwd is still only a header.
        const escaped_cwd: [std.fs.max_path_bytes - 1]u8 = @splat(1);
        try journal.create(io, dir, newer, &escaped_cwd);
        journal.close();
        try setModified(io, dir, newer, 2);
        try testing.expectEqualStrings("20260102T000000-00000000", &(try lastUsed(testing.allocator, io, dir)).?);
        try dir.deleteFile(io, newer ++ extension);

        // A session that another core writes is not skipped, so that opening it reports that.
        for ([_]bool{ false, true }) |has_record| {
            var held: Journal = undefined;
            try held.create(io, dir, newer, project);
            defer dir.deleteFile(io, newer ++ extension) catch {};
            defer held.close();
            if (has_record) try held.user("hi");
            try setModified(io, dir, newer, 2);
            try testing.expectEqualStrings(newer, &(try lastUsed(testing.allocator, io, dir)).?);
        }
    }

    const name = dirName(project);
    try testing.expectEqualStrings(
        project,
        try tmp.dir.readFileAlloc(io, try Io.Dir.path.join(arena, &.{ "state", &name, "path" }), arena, .limited(4096)),
    );
}

test "journal snapshot captures written records including UI display metadata" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    var journal: Journal = undefined;
    try journal.create(testing.io, tmp.dir, test_id, "/work");
    defer journal.close();
    try journal.user("go");
    try journal.usage("fake", .{ .input = 3 });
    try journal.assistant("fake", .{
        .text = "",
        .tool_calls = &.{
            helpers.toolCall("call-1", "read", "{}"),
            helpers.toolCall("call-2", "read", "{}"),
            helpers.toolCall("call-3", "read", "{}"),
        },
    }, &.{
        .{ .view = .{ .name = "Read", .summary = .{ .text = "a file" }, .expanded = .{ .text = "all of it" } } },
        .nothing,
    });
    try journal.toolResult("call-1", true, "no", &.{}, .{ .text = "short" }, .{ .text = "long" });
    try journal.usage("fake", .{ .input = 9, .output = 1 });

    const file = try read(arena, try journal.snapshot(arena));
    try testing.expectEqual(5, file.path.len);
    try testing.expectEqualStrings("go", file.path[0].user.text);
    const calls = file.path[2].assistant.calls;
    try testing.expectEqualStrings("read", calls[0].name);
    try testing.expectEqualStrings("Read", calls[0].shown.?.view.name.?);
    try testing.expectEqualStrings("a file", calls[0].shown.?.view.summary.text);
    try testing.expectEqualStrings("all of it", calls[0].shown.?.view.expanded.text);
    try testing.expectEqual(.nothing, calls[1].shown.?);
    try testing.expectEqual(null, calls[2].shown);
    try testing.expect(file.path[3].tool_result.is_error);
    try testing.expectEqualStrings("short", file.path[3].tool_result.summary.text);
    try testing.expectEqualStrings("long", file.path[3].tool_result.expanded.text);
    try testing.expectEqual(provider.Usage{ .input = 9, .output = 1 }, tokens(file.last_request.?));

    // The journal still writes at its end after a snapshot.
    try journal.user("more");
    const again = try read(arena, try journal.snapshot(arena));
    try testing.expectEqual(6, again.path.len);
}

test "list scans cwd or all project dirs with previews, counts, lock state and sort order" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    const base = buffer[0..try tmp.dir.realPath(io, &buffer)];
    try tmp.dir.createDirPath(io, "alpha");
    try tmp.dir.createDirPath(io, "beta");
    const state = try Io.Dir.path.join(arena, &.{ base, "state" });
    const alpha = try Io.Dir.path.join(arena, &.{ base, "alpha" });
    const beta = try Io.Dir.path.join(arena, &.{ base, "beta" });

    // Missing root returns empty without creating anything.
    const empty = try list(testing.allocator, io, state, alpha);
    defer freeSummaries(testing.allocator, empty);
    try testing.expectEqual(@as(usize, 0), empty.len);

    const alpha_dir = try openDir(io, state, alpha);
    defer alpha_dir.close(io);
    const beta_dir = try openDir(io, state, beta);
    defer beta_dir.close(io);

    var j: Journal = undefined;
    // Older alpha session with multi-line prompt and 3 messages (2 user, 1 assistant).
    const a1 = "20260102T010000-00000001";
    try j.create(io, alpha_dir, a1, alpha);
    try j.user("  first\n\tline   here  ");
    try j.assistant("fake", .{ .text = "ok", .tool_calls = &.{} }, &.{});
    try j.user("second prompt");
    j.close();
    j.close(); // Idempotent close.
    try setModified(io, alpha_dir, a1, 100);

    // Empty alpha session should be skipped.
    const a_empty = "20260102T050000-00000002";
    try j.create(io, alpha_dir, a_empty, alpha);
    j.close();
    try setModified(io, alpha_dir, a_empty, 500);

    // Locked alpha session (newer than a1).
    const a2 = "20260102T020000-00000003";
    var held: Journal = undefined;
    try held.create(io, alpha_dir, a2, alpha);
    defer held.close();
    try held.user("active work");
    try setModified(io, alpha_dir, a2, 200);

    // Beta session (newest overall).
    const b1 = "20260102T030000-00000004";
    try j.create(io, beta_dir, b1, beta);
    try j.user("beta task");
    j.close();
    try setModified(io, beta_dir, b1, 300);

    // Corrupt file should be skipped quietly.
    try alpha_dir.writeFile(io, .{ .sub_path = "20260102T040000-00000005" ++ extension, .data = "not json\n" });

    // Cwd-only listing for alpha: a2 (mtime 200, locked), then a1 (mtime 100, unlocked).
    const alpha_only = try list(testing.allocator, io, state, alpha);
    defer freeSummaries(testing.allocator, alpha_only);
    try testing.expectEqual(@as(usize, 2), alpha_only.len);
    try testing.expectEqualStrings(a2, alpha_only[0].id);
    try testing.expectEqualStrings(alpha, alpha_only[0].cwd);
    try testing.expectEqualStrings("active work", alpha_only[0].preview);
    try testing.expect(alpha_only[0].locked);
    try testing.expectEqual(@as(i64, 200_000), alpha_only[0].mtime_ms);

    try testing.expectEqualStrings(a1, alpha_only[1].id);
    try testing.expectEqualStrings("first line here", alpha_only[1].preview);
    try testing.expect(!alpha_only[1].locked);

    // All-directories listing: b1 (300), a2 (200), a1 (100).
    const all = try list(testing.allocator, io, state, null);
    defer freeSummaries(testing.allocator, all);
    try testing.expectEqual(@as(usize, 3), all.len);
    try testing.expectEqualStrings(b1, all[0].id);
    try testing.expectEqualStrings(beta, all[0].cwd);
    try testing.expectEqualStrings(a2, all[1].id);
    try testing.expectEqualStrings(a1, all[2].id);

    // openDirExisting finds beta's session dir even after beta directory is removed.
    try tmp.dir.deleteDir(io, "beta");
    const found = try openDirExisting(io, state, beta);
    defer found.close(io);
    var reopen: Journal = undefined;
    const loaded = try reopen.open(testing.allocator, io, found, b1, null);
    defer loaded.deinit(testing.allocator);
    defer reopen.close();
    try testing.expectEqualStrings(b1, loaded.id);
}

test "a journal in memory holds its records until it is cleared" {
    var session_file: Journal = undefined;
    try session_file.createMemory(testing.allocator, testing.io, "/work");
    defer session_file.close();
    try session_file.user("hi");
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const file = try read(arena, try session_file.snapshot(arena));
    try testing.expectEqual(1, file.path.len);
    try testing.expectEqualStrings("hi", file.path[0].user.text);

    session_file.clear();
    try testing.expectEqual(0, (try read(arena, try session_file.snapshot(arena))).path.len);
}
