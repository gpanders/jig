//! An append-only JSONL journal that stores one conversation tree, in a
//! session file or in memory. One task writes it.
//!
//! Line 1 is the header. Each subsequent line is a record with an incrementing
//! `id` (from 0) and a `parent` id. The active conversation is the path from
//! the last record back to the root.

const std = @import("std");
const Permissions = Io.File.Permissions;
const Allocator = std.mem.Allocator;
const builtin = @import("builtin");

const CountingAllocator = @import("../base/CountingAllocator.zig");
const JsonFields = @import("../base/JsonFields.zig");
const Locked = @import("../base/locked.zig").Locked;
const deep = @import("../base/owned.zig");
const trace = @import("../base/trace.zig");
const tripwire = @import("../base/tripwire.zig");
const workaround = @import("../base/workaround.zig");
const attachments = @import("../protocol/attachments.zig");
const content = @import("../protocol/content.zig");
const meter = @import("../protocol/meter.zig");
const protocol = @import("../protocol/protocol.zig");
const shared_results = @import("../protocol/result.zig");
const protocol_fixtures = @import("../protocol/testing.zig");
const provider = @import("../providers/provider.zig");
const Message = provider.Message;
const helpers = @import("../testing.zig");
const session_dirs = @import("dirs.zig");
const formatPreview = @import("dirs.zig").formatPreview;

pub const private_file: Permissions = if (@hasDecl(Permissions, "fromMode")) .fromMode(0o600) else .default_file;
pub const private_dir: Permissions = if (@hasDecl(Permissions, "fromMode")) .fromMode(0o700) else .default_dir;
const Io = std.Io;

const Journal = @This();

const write_guard_enabled = builtin.mode == .debug or builtin.mode == .safe;

io: Io,
buffer: [4096]u8 = undefined,
/// Writes to the `open` file. Only the task that appends records uses it.
file_writer: Io.File.Writer = undefined,
/// The lowest header version that the journal is known to have.
known_version: u8 = 1,
next_id: u32,
next_id_atomic: std.atomic.Value(u32) = .init(0),
leaf: ?u32,
last_transcript_id: ?u32 = null,
storage: Locked(Storage) = .init(.closed),
/// Changes when the open file is replaced by another. Guarded by `storage`.
file_generation: u32 = 0,
write_active: if (write_guard_enabled) std.atomic.Value(bool) else void = if (write_guard_enabled) .init(false) else {},

const Storage = union(enum) {
    closed,
    memory: struct {
        writer: Io.Writer.Allocating,
        header_len: usize,
    },
    pending: Pending,
    open: Io.File,
    compressed: struct {
        gpa: Allocator,
        dir: Io.Dir,
        path: []u8,
        file: Io.File,
    },
};

const Pending = struct {
    gpa: Allocator,
    dir: Io.Dir,
    id: [id_len]u8,
    cwd: []u8,
    title: ?[]u8 = null,
    transcription_model: ?[]u8 = null,
    vars: ScopedVars = .initFill(.empty),
    time: i64,

    fn deinit(self: *Pending) void {
        self.gpa.free(self.cwd);
        if (self.title) |t| self.gpa.free(t);
        if (self.transcription_model) |name| self.gpa.free(name);
        deinitScopedVars(self.gpa, &self.vars);
        self.* = undefined;
    }
};

pub const VarMap = std.array_hash_map.String([]u8);

const ScopedVars = std.EnumArray(Var.Scope, VarMap);

fn deinitScopedVars(gpa: Allocator, vars: *ScopedVars) void {
    for (&vars.values) |*map| deinitVarMap(gpa, map);
}

/// Inserts, replaces, or removes (when `value_json` is empty) `name` in `map`.
pub fn putVarEntry(gpa: Allocator, map: *VarMap, name: []const u8, value_json: []const u8) Allocator.Error!void {
    if (value_json.len == 0) {
        if (map.fetchOrderedRemove(name)) |removed| {
            gpa.free(removed.key);
            gpa.free(removed.value);
        }
        return;
    }
    const value_copy = try gpa.dupe(u8, value_json);
    errdefer gpa.free(value_copy);
    const gop = try map.getOrPut(gpa, name);
    if (gop.found_existing) {
        gpa.free(gop.value_ptr.*);
    } else {
        gop.key_ptr.* = gpa.dupe(u8, name) catch |err| {
            map.swapRemoveAt(gop.index);
            return err;
        };
    }
    gop.value_ptr.* = value_copy;
}

pub fn deinitVarMap(gpa: Allocator, map: *VarMap) void {
    var it = map.iterator();
    while (it.next()) |entry| {
        gpa.free(entry.key_ptr.*);
        gpa.free(entry.value_ptr.*);
    }
    map.deinit(gpa);
}

/// Encodes `map` as a JSON object in `gpa`, or returns an empty slice when empty.
pub fn serializeVarMap(gpa: Allocator, map: *const VarMap) Allocator.Error![]u8 {
    if (map.count() == 0) return gpa.alloc(u8, 0);
    var out: Io.Writer.Allocating = .init(gpa);
    errdefer out.deinit();
    var jw: std.json.Stringify = .{ .writer = &out.writer };
    jw.beginObject() catch return error.OutOfMemory;
    var it = map.iterator();
    while (it.next()) |entry| {
        jw.objectField(entry.key_ptr.*) catch return error.OutOfMemory;
        jw.beginWriteRaw() catch return error.OutOfMemory;
        out.writer.writeAll(entry.value_ptr.*) catch return error.OutOfMemory;
        jw.endWriteRaw();
    }
    jw.endObject() catch return error.OutOfMemory;
    return out.toOwnedSlice();
}

/// The newest session file version that this build reads. A header holds the
/// lowest version whose readers accept every record in its file.
pub const version = 2;
/// The version of a new file.
const first_version = 1;
/// The first version with shared results and omitted call summaries and bodies.
const shared_result_version = 2;

/// The length of a session id.
pub const id_len = "20260102T030405-0123abcd".len;

pub const extension = ".jsonl";
/// The extension of a session file that `compressSession` wrote.
pub const compressed_extension = extension ++ ".gz";

/// The text of the result that a call gets when the core stopped before the
/// call had one. The call may have run.
pub const result_unknown = "result unknown: the core stopped";

/// The limits on each period of a child agent's work. Null means unlimited.
pub const WorkLimits = struct {
    steps: ?u32 = null,
    /// Seconds.
    time: ?f64 = null,
    /// USD.
    cost: ?f64 = null,
};

pub const AgentMeta = struct {
    /// Agent id of the caller that started this child agent.
    parent: ?[]const u8 = null,
    /// Name of the agent definition.
    agent: ?[]const u8 = null,
    /// Short task title.
    title: ?[]const u8 = null,
    /// Depth of the child agent in the agent tree.
    depth: ?u32 = null,
    /// The wire id of the call that started the child agent.
    call: ?[]const u8 = null,
    /// The limits that the child agent was started with.
    limits: ?WorkLimits = null,
    /// Whether UIs leave the agent out of their lists of agents.
    hidden: ?bool = null,
};

pub const Header = struct {
    type: []const u8,
    version: u32,
    id: []const u8,
    cwd: []const u8,
    /// Unix milliseconds.
    time: i64,
    parent: ?[]const u8 = null,
    agent: ?[]const u8 = null,
    title: ?[]const u8 = null,
    depth: ?u32 = null,
    call: ?[]const u8 = null,
    limits: ?WorkLimits = null,
    hidden: ?bool = null,
    /// Set in a file that `trim` wrote. A listing reads it in place of the records.
    sealed: ?Sealed = null,
};

/// Summary metadata cached in a trimmed session header for fast listings.
pub const Sealed = struct {
    /// The last title that the file sets. Null when it sets none or clears it.
    title: ?[]const u8 = null,
    /// The first prompt, collapsed to a short single line.
    preview: ?[]const u8 = null,
    /// Latest persisted session vars as a JSON object. Null when none are set.
    vars: ?protocol.Json = null,
    /// Whether the file holds a prompt or a reply.
    has_message: bool = false,
};

pub const PayloadArtifact = struct {
    item: ?u32 = null,
    payload: u32,
    mime: []const u8,
    file: []const u8,
    bytes: u64 = 0,
};

pub const User = struct {
    type: []const u8 = "user",
    id: u32,
    parent: ?u32,
    time: i64,
    text: []const u8,
    /// The sending agent's id. A record with a sender reads as a post from
    /// that agent.
    from: ?[]const u8 = null,
    medium: protocol.PromptMedium = .text,
    /// Length of the typed text at the start of a voice prompt.
    typed: usize = 0,
    occurrences: []const attachments.AttachmentOccurrence = &.{},
    payloads: []const attachments.AttachmentPayload = &.{},
    payload_artifacts: []const PayloadArtifact = &.{},
    images: []const content.Image = &.{},
    artifacts: []const Display.Artifact = &.{},

    pub fn jsonStringify(self: User, json: *std.json.Stringify) Io.Writer.Error!void {
        try json.beginObject();
        inline for (.{ "type", "id", "parent", "time", "text" }) |name| {
            try json.objectField(name);
            try json.write(@field(self, name));
        }
        if (self.from) |from| {
            try json.objectField("from");
            try json.write(from);
        }
        if (self.medium != .text) {
            try json.objectField("medium");
            try json.write(self.medium);
        }
        if (self.typed > 0) {
            try json.objectField("typed");
            try json.write(self.typed);
        }
        if (self.occurrences.len > 0) {
            try json.objectField("occurrences");
            try json.write(self.occurrences);
        }
        if (self.payloads.len > 0) {
            try json.objectField("payloads");
            try json.write(self.payloads);
        }
        if (self.payload_artifacts.len > 0) {
            try json.objectField("payload_artifacts");
            try json.write(self.payload_artifacts);
        }
        if (self.images.len > 0) {
            try json.objectField("images");
            try json.write(self.images);
        }
        if (self.artifacts.len > 0) {
            try json.objectField("artifacts");
            try json.write(self.artifacts);
        }
        try json.endObject();
    }
};

pub const Assistant = struct {
    type: []const u8 = "assistant",
    id: u32,
    parent: ?u32,
    /// When the reply started, in Unix milliseconds.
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
        /// Opaque UI icon name for this tool call, or null when unset.
        icon: ?[]const u8 = null,
        /// Null shows the arguments.
        summary: ?content.Block,
        /// Null uses the default body of the UI.
        body: ?content.Body = &.{},
    };
};

/// How UIs display a tool call.
pub const CallView = struct {
    name: ?[]const u8 = null,
    icon: ?[]const u8 = null,
    summary: content.Block,
    body: content.Body = &.{},
};

/// Derives the view of a call from its stored display. Returns null for a
/// hidden call.
pub fn viewCall(shown: ?Assistant.Shown, args: []const u8) ?CallView {
    const default: content.Block = .{ .text = args };
    return switch (shown orelse return .{ .summary = default }) {
        .nothing => null,
        .view => |view| .{
            .name = view.name,
            .icon = view.icon,
            .summary = view.summary orelse default,
            .body = view.body orelse &.{},
        },
    };
}

pub const ToolResult = struct {
    type: []const u8 = "tool_result",
    id: u32,
    parent: ?u32,
    time: i64,
    call_id: []const u8,
    parent_call_id: ?[]const u8 = null,
    is_error: bool,
    summary: content.Block = .{},
    parts: content.Body,
    artifacts: []const PartArtifact = &.{},
    elapsed_ms: ?u64 = null,
    details: protocol.Json = .{},
    /// Replaces `summary`, `parts`, and `details`. `artifacts` then refers to
    /// the parts of its presentation.
    result: ?shared_results.Result = null,
    /// Content that the tool yielded before `result`. The model receives both.
    /// Set only with `result`.
    yielded: ?shared_results.ResultContent = null,
    /// Images of `yielded` and `result.content` whose bytes are in files.
    content_artifacts: []const ContentArtifact = &.{},

    pub const PartArtifact = struct {
        part: u32,
        mime: []const u8,
        file: []const u8,
        bytes: u64 = 0,
    };

    pub const ContentArtifact = struct {
        /// Position among the items of `yielded` and then `result.content`. A
        /// value that is not a sequence is one item.
        item: u32,
        mime: []const u8,
        file: []const u8,
        bytes: u64 = 0,
    };

    /// The details as JSON text. Empty when the result has none.
    pub fn detailsText(self: *const ToolResult) []const u8 {
        const result = self.result orelse return self.details.text;
        const details = result.details orelse return "";
        return details.written();
    }

    /// `content` is in every record that stores a shared result.
    const StoredContent = struct {
        present: bool = false,
        value: ?shared_results.ResultContent = null,

        pub fn jsonParse(
            arena: Allocator,
            source: anytype,
            options: std.json.ParseOptions,
        ) std.json.ParseError(@TypeOf(source.*))!StoredContent {
            return .{
                .present = true,
                .value = try std.json.innerParse(?shared_results.ResultContent, arena, source, options),
            };
        }
    };

    const Fields = struct {
        type: []const u8 = "tool_result",
        id: u32,
        parent: ?u32,
        time: i64,
        call_id: []const u8,
        parent_call_id: ?[]const u8 = null,
        is_error: bool,
        summary: content.Block = .{},
        parts: ?content.Body = null,
        artifacts: []const PartArtifact = &.{},
        elapsed_ms: ?u64 = null,
        content: StoredContent = .{},
        job: ?u32 = null,
        details: shared_results.Result.Details = .{},
        presentation: ?shared_results.Presentation.Setting = null,
        yielded: ?shared_results.ResultContent = null,
        content_artifacts: []const ContentArtifact = &.{},
    };

    pub fn jsonParse(
        arena: Allocator,
        source: anytype,
        options: std.json.ParseOptions,
    ) std.json.ParseError(@TypeOf(source.*))!ToolResult {
        const fields = try std.json.innerParse(Fields, arena, source, options);
        var record: ToolResult = .{
            .type = fields.type,
            .id = fields.id,
            .parent = fields.parent,
            .time = fields.time,
            .call_id = fields.call_id,
            .parent_call_id = fields.parent_call_id,
            .is_error = fields.is_error,
            .parts = &.{},
            .artifacts = fields.artifacts,
            .elapsed_ms = fields.elapsed_ms,
        };
        if (fields.content.present) {
            record.result = .{
                .content = fields.content.value,
                .job = fields.job,
                .details = fields.details.json,
                .presentation = fields.presentation,
            };
            record.yielded = fields.yielded;
            record.content_artifacts = fields.content_artifacts;
        } else {
            record.summary = fields.summary;
            record.parts = fields.parts orelse return error.MissingField;
            record.details = fields.details.json orelse .{};
        }
        return record;
    }

    pub fn jsonStringify(self: ToolResult, json: *std.json.Stringify) Io.Writer.Error!void {
        try json.beginObject();
        inline for (.{ "type", "id", "parent", "time", "call_id" }) |name| {
            try json.objectField(name);
            try json.write(@field(self, name));
        }
        if (self.parent_call_id) |parent_call_id| {
            try json.objectField("parent_call_id");
            try json.write(parent_call_id);
        }
        try json.objectField("is_error");
        try json.write(self.is_error);
        if (self.result) |result| {
            try json.objectField("content");
            try json.write(result.content);
            if (result.job) |id| {
                try json.objectField("job");
                try json.write(id);
            }
            if (self.yielded) |yielded| {
                try json.objectField("yielded");
                try json.write(yielded);
            }
            if (result.presentation) |presentation| {
                try json.objectField("presentation");
                try json.write(presentation);
            }
            if (self.content_artifacts.len > 0) {
                try json.objectField("content_artifacts");
                try json.write(self.content_artifacts);
            }
        } else inline for (.{ "summary", "parts" }) |name| {
            try json.objectField(name);
            try json.write(@field(self, name));
        }
        if (self.elapsed_ms) |ms| {
            try json.objectField("elapsed_ms");
            try json.write(ms);
        }
        const details = self.detailsText();
        if (details.len > 0) {
            try json.objectField("details");
            try json.write(protocol.Json{ .text = details });
        }
        if (self.artifacts.len > 0) {
            try json.objectField("artifacts");
            try json.write(self.artifacts);
        }
        try json.endObject();
    }
};

pub const Selection = struct {
    type: []const u8 = "selection",
    id: u32,
    parent: ?u32,
    time: i64,
    model: []const u8,
    level: protocol.Level,
};

/// The agent works in `cwd` from here on.
pub const Cwd = struct {
    type: []const u8 = "cwd",
    id: u32,
    parent: ?u32,
    time: i64,
    cwd: []const u8,
};

/// The agent's title from here on. An empty title clears it.
pub const Title = struct {
    type: []const u8 = "title",
    id: u32,
    parent: ?u32,
    time: i64,
    title: []const u8,
};

/// The transcription model that the user chose. Empty for automatic.
pub const TranscriptionModel = struct {
    type: []const u8 = "transcription_model",
    id: u32,
    parent: ?u32,
    time: i64,
    model: []const u8,
};

/// A persisted variable update. Empty `value.text` clears `name`.
pub const Var = struct {
    type: []const u8 = "var",
    id: u32,
    parent: ?u32,
    time: i64,
    scope: Scope = .session,
    name: []const u8,
    value: protocol.Json = .{},

    /// Whether a variable belongs to the session or to the journal's agent.
    pub const Scope = enum { session, agent };
};

/// The core restarted here. When `resume` is true, loading this journal
/// continues the interrupted or paused turn automatically.
pub const Restart = struct {
    type: []const u8 = "restart",
    id: u32,
    parent: ?u32,
    time: i64,
    @"resume": bool = false,
    restart_id: ?u64 = null,
    /// This agent's jobs that the next core resumes from a continue step.
    jobs: []const Job = &.{},

    /// A job in a continue step.
    pub const Job = struct {
        id: u32,
        tool: []const u8,
        label: []const u8 = "",
        call_id: []const u8 = "",
        parent_id: ?[]const u8 = null,
        script: bool = false,
        args_json: ?[]const u8 = null,
        state: []const u8 = "",
        output: []const u8 = "",
    };
};

pub const Usage = struct {
    type: []const u8 = "usage",
    source: enum { unknown, step, auxiliary } = .unknown,
    cost_usd: ?f64 = null,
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

/// One conversation message paired with its journal record id and metadata.
pub const Entry = struct {
    id: u32,
    message: Message,
    time: i64 = 0,
    is_error: bool = false,
    details: []const u8 = "",
};

/// One conversation entry copied for read-only inspection, omitting raw image
/// bytes and provider-internal state.
pub const Snapshot = struct {
    id: u32,
    agent: []const u8 = "",
    time: i64 = 0,
    body: Body,

    pub const Image = struct {
        media_type: []const u8,
        bytes: usize,
    };

    pub const Posted = struct {
        name: []const u8 = "",
        result: ?shared_results.Result = null,
        text: []const u8 = "",
        data: ?[]const u8 = null,
        origin: Post.Origin = .extension,
        from: []const u8 = "",
        visibility: Post.Visibility = .both,
    };

    pub const Body = union(enum) {
        user: provider.Prompt,
        assistant: struct {
            text: []const u8,
            thinking: []const u8,
            calls: []const provider.ToolCall,
        },
        tool_call: struct {
            call_id: []const u8,
            parent_call_id: []const u8,
            name: []const u8,
            args_json: []const u8,
        },
        tool_result: struct {
            call_id: []const u8,
            parent_call_id: ?[]const u8 = null,
            is_error: bool = false,
            text: []const u8,
            details: []const u8 = "",
            images: []const Image,
            result: ?shared_results.Result = null,
        },
        summary: []const u8,
        post: Posted,
    };

    pub fn fromEntry(arena: Allocator, entry: Entry) Allocator.Error!Snapshot {
        var body = try fromMessage(arena, entry.message);
        if (body == .tool_result) {
            body.tool_result.is_error = entry.is_error;
            body.tool_result.details = if (entry.details.len > 0) try arena.dupe(u8, entry.details) else "";
        }
        return .{ .id = entry.id, .time = entry.time, .body = body };
    }

    pub fn fromMessage(arena: Allocator, message: Message) Allocator.Error!Body {
        return switch (message) {
            .user => |prompt| .{ .user = try prompt.dupe(arena) },
            .assistant => |reply| blk: {
                const calls = try arena.alloc(provider.ToolCall, reply.tool_calls.len);
                for (calls, reply.tool_calls) |*dst, src| dst.* = .{
                    .id = try arena.dupe(u8, src.id),
                    .name = try arena.dupe(u8, src.name),
                    .args_json = try arena.dupe(u8, src.args_json),
                };
                break :blk .{ .assistant = .{
                    .text = try arena.dupe(u8, reply.text),
                    .thinking = try arena.dupe(u8, reply.thinking),
                    .calls = calls,
                } };
            },
            .tool_result => |result| blk: {
                const images = try arena.alloc(Image, result.images.len);
                for (images, result.images) |*dst, src| dst.* = .{
                    .media_type = try arena.dupe(u8, src.media_type),
                    .bytes = std.base64.standard.Decoder.calcSizeForSlice(src.data) catch src.data.len,
                };
                break :blk .{ .tool_result = .{
                    .call_id = try arena.dupe(u8, result.call_id),
                    .text = try arena.dupe(u8, result.text),
                    .images = images,
                } };
            },
            .summary => |text| .{ .summary = try arena.dupe(u8, text) },
            .post => |post| .{ .post = .{
                .name = try arena.dupe(u8, post.name),
                .text = try arena.dupe(u8, post.text),
                .result = if (post.content) |value|
                    try (shared_results.Result{ .content = value }).dupe(arena)
                else
                    null,
                .origin = if (post.from.len > 0) .agent else .extension,
                .from = try arena.dupe(u8, post.from),
            } },
        };
    }
};

/// A copy of `snap` whose strings `arena` owns.
pub fn dupeSnapshot(arena: Allocator, snap: Snapshot) Allocator.Error!Snapshot {
    return .{
        .id = snap.id,
        .agent = if (snap.agent.len > 0) try arena.dupe(u8, snap.agent) else "",
        .time = snap.time,
        .body = switch (snap.body) {
            .user => |prompt| .{ .user = try prompt.dupe(arena) },
            .assistant => |reply| blk: {
                const calls = try arena.alloc(provider.ToolCall, reply.calls.len);
                for (calls, reply.calls) |*dst, src| dst.* = .{
                    .id = try arena.dupe(u8, src.id),
                    .name = try arena.dupe(u8, src.name),
                    .args_json = try arena.dupe(u8, src.args_json),
                };
                break :blk .{ .assistant = .{
                    .text = try arena.dupe(u8, reply.text),
                    .thinking = try arena.dupe(u8, reply.thinking),
                    .calls = calls,
                } };
            },
            .tool_call => |call| .{ .tool_call = .{
                .call_id = try arena.dupe(u8, call.call_id),
                .parent_call_id = try arena.dupe(u8, call.parent_call_id),
                .name = try arena.dupe(u8, call.name),
                .args_json = if (call.args_json.len > 0) try arena.dupe(u8, call.args_json) else "",
            } },
            .tool_result => |result| blk: {
                const images = try arena.alloc(Snapshot.Image, result.images.len);
                for (images, result.images) |*dst, src| dst.* = .{
                    .media_type = try arena.dupe(u8, src.media_type),
                    .bytes = src.bytes,
                };
                break :blk .{ .tool_result = .{
                    .call_id = try arena.dupe(u8, result.call_id),
                    .parent_call_id = if (result.parent_call_id) |p| try arena.dupe(u8, p) else null,
                    .is_error = result.is_error,
                    .text = try arena.dupe(u8, result.text),
                    .details = if (result.details.len > 0) try arena.dupe(u8, result.details) else "",
                    .images = images,
                    .result = if (result.result) |value| try value.dupe(arena) else null,
                } };
            },
            .summary => |text| .{ .summary = try arena.dupe(u8, text) },
            .post => |post| .{ .post = .{
                .name = if (post.name.len > 0) try arena.dupe(u8, post.name) else "",
                .text = if (post.text.len > 0) try arena.dupe(u8, post.text) else "",
                .result = if (post.result) |result| try result.dupe(arena) else null,
                .data = if (post.data) |data| try arena.dupe(u8, data) else null,
                .origin = post.origin,
                .from = if (post.from.len > 0) try arena.dupe(u8, post.from) else "",
                .visibility = post.visibility,
            } },
        },
    };
}

/// Frees a snapshot created with `dupeSnapshot` using `gpa`.
pub fn deinitSnapshot(gpa: Allocator, snap: Snapshot) void {
    if (snap.agent.len > 0) gpa.free(snap.agent);
    switch (snap.body) {
        .user => |prompt| prompt.deinit(gpa),
        .assistant => |reply| {
            gpa.free(reply.text);
            gpa.free(reply.thinking);
            for (reply.calls) |call| call.deinit(gpa);
            gpa.free(reply.calls);
        },
        .tool_call => |call| {
            gpa.free(call.call_id);
            gpa.free(call.parent_call_id);
            gpa.free(call.name);
            if (call.args_json.len > 0) gpa.free(call.args_json);
        },
        .tool_result => |result| {
            if (result.result) |value| value.deinit(gpa);
            gpa.free(result.call_id);
            if (result.parent_call_id) |p| gpa.free(p);
            gpa.free(result.text);
            if (result.details.len > 0) gpa.free(result.details);
            for (result.images) |image| gpa.free(image.media_type);
            gpa.free(result.images);
        },
        .summary => |text| gpa.free(text),
        .post => |post| {
            if (post.name.len > 0) gpa.free(post.name);
            if (post.text.len > 0) gpa.free(post.text);
            if (post.data) |data| gpa.free(data);
            if (post.result) |result| result.deinit(gpa);
            if (post.from.len > 0) gpa.free(post.from);
        },
    }
}

/// Conversation entries stored as parallel arrays so `items(.message)` passes
/// directly to providers without copying.
pub const History = std.MultiArrayList(Entry);

pub fn deinitHistory(gpa: Allocator, history: *History) void {
    for (history.items(.message), history.items(.details)) |message, details| {
        message.deinit(gpa);
        if (details.len > 0) gpa.free(details);
    }
    history.deinit(gpa);
}

pub fn deinitHistorySlice(gpa: Allocator, slice: History.Slice) void {
    var owned = slice;
    for (owned.items(.message), owned.items(.details)) |message, details| {
        message.deinit(gpa);
        if (details.len > 0) gpa.free(details);
    }
    owned.deinit(gpa);
}

/// Replaces the oldest `dropped` entries of `history` with `summary`,
/// preserving the ids and metadata of the kept tail entries.
pub fn compactHistory(
    gpa: Allocator,
    history: *History,
    dropped: usize,
    summary: Entry,
) Allocator.Error!void {
    std.debug.assert(dropped <= history.len);
    if (dropped == 0) {
        try history.insert(gpa, 0, summary);
        return;
    }
    const messages = history.items(.message);
    const ids = history.items(.id);
    const times = history.items(.time);
    const errors = history.items(.is_error);
    const details = history.items(.details);
    for (messages[0..dropped], details[0..dropped]) |message, detail| {
        message.deinit(gpa);
        if (detail.len > 0) gpa.free(detail);
    }
    const kept = history.len - dropped;
    if (kept > 0 and dropped > 1) {
        @memmove(messages[1 .. 1 + kept], messages[dropped .. dropped + kept]);
        @memmove(ids[1 .. 1 + kept], ids[dropped .. dropped + kept]);
        @memmove(times[1 .. 1 + kept], times[dropped .. dropped + kept]);
        @memmove(errors[1 .. 1 + kept], errors[dropped .. dropped + kept]);
        @memmove(details[1 .. 1 + kept], details[dropped .. dropped + kept]);
    }
    messages[0] = summary.message;
    ids[0] = summary.id;
    times[0] = summary.time;
    errors[0] = summary.is_error;
    details[0] = summary.details;
    history.len = 1 + kept;
}

pub fn freePost(gpa: Allocator, post: Post) void {
    if (post.name.len > 0) gpa.free(post.name);
    if (post.text.len > 0) gpa.free(post.text);
    if (post.data) |data| gpa.free(data);
    if (post.result) |result| result.deinit(gpa);
    if (post.from.len > 0) gpa.free(post.from);
}

pub fn freePostItems(gpa: Allocator, posts: []const Post) void {
    for (posts) |post| freePost(gpa, post);
}

pub fn freePosts(gpa: Allocator, posts: []const Post) void {
    freePostItems(gpa, posts);
    if (posts.len > 0) gpa.free(posts);
}

/// A copy of `post` whose strings `gpa` owns.
pub fn dupePost(gpa: Allocator, post: Post) Allocator.Error!Post {
    var out = post;
    out.name = if (post.name.len > 0) try gpa.dupe(u8, post.name) else "";
    errdefer if (out.name.len > 0) gpa.free(out.name);
    out.text = if (post.text.len > 0) try gpa.dupe(u8, post.text) else "";
    errdefer if (out.text.len > 0) gpa.free(out.text);
    out.data = if (post.data) |data| try gpa.dupe(u8, data) else null;
    errdefer if (out.data) |data| gpa.free(data);
    out.result = if (post.result) |result| try result.dupe(gpa) else null;
    errdefer if (out.result) |result| result.deinit(gpa);
    out.from = if (post.from.len > 0) try gpa.dupe(u8, post.from) else "";
    return out;
}

/// The post that an event record from an older journal loads as.
pub fn eventPost(record: Event) Post {
    return .{
        .id = record.id,
        .parent = record.parent,
        .time = record.time,
        .name = record.source,
        .text = record.text,
        .visibility = if (record.visible) .both else .agent,
        .origin = .jig,
    };
}

/// Maximum surfaces retained per persistence group in a session.
pub const max_surfaces = 64;

/// Surface state reconstructed from journal `surface` records before artifact hydration.
pub const LoadedSurface = struct {
    id: []const u8,
    agent: []const u8 = "",
    title: []const u8 = "",
    parts: []const Display.Part = &.{},
    data: []const u8 = "",
    data_file: []const u8 = "",
    actions: []const []const u8 = &.{},
    version: u64 = 1,
    updated_ms: i64 = 0,

    pub fn deinit(self: LoadedSurface, gpa: Allocator) void {
        gpa.free(self.id);
        if (self.agent.len > 0) gpa.free(self.agent);
        if (self.title.len > 0) gpa.free(self.title);
        freeDisplayParts(gpa, self.parts);
        if (self.data.len > 0) gpa.free(self.data);
        if (self.data_file.len > 0) gpa.free(self.data_file);
        deep.deinit(gpa, self.actions);
    }
};

pub const Loaded = struct {
    id: []const u8,
    /// The conversation, oldest message first, with each entry's journal id.
    history: History.Slice,
    /// How many messages at the end of `history` are results that the file
    /// does not hold: one for each call that had no result.
    added: usize,
    selection: ?struct { model: []const u8, level: protocol.Level },
    /// The last working directory of the conversation. Null when the file
    /// has none, so the agent works where the session began.
    cwd: ?[]const u8,
    /// The last title recorded in the file. Null when no `title` record was
    /// written; empty slice when cleared.
    title: ?[]const u8 = null,
    /// The transcription model that the user chose last, empty for automatic.
    /// Null when the user chose none.
    transcription_model: ?[]const u8 = null,
    /// Latest persisted session vars encoded as a JSON object, or empty when none.
    vars: []const u8 = "",
    /// Latest persisted vars of the journal's agent, encoded like `vars`.
    agent_vars: []const u8 = "",
    /// Active persistent surfaces folded in creation order.
    surfaces: []const LoadedSurface = &.{},
    /// Posted entries in branch order.
    posts: []const Post = &.{},
    /// The initial working directory recorded in the journal header.
    header_cwd: []const u8 = "",
    /// Child agent metadata from the header, if this is a child agent journal.
    meta: AgentMeta = .{},
    used: meter.Used,
    /// The last request of the file. Null when the file has none.
    last_request: ?Request,
    /// The id of the last record. Null when the file has no record.
    leaf: ?u32,
    /// The newest record timestamp in Unix milliseconds, or 0 when unknown.
    last_time_ms: i64 = 0,
    /// Whether the journal contains any nested tool_call or tool_result records.
    has_nested: bool = false,
    /// Whether the latest restart record asked the next core to resume the turn.
    resume_turn: bool = false,
    restart_id: ?u64 = null,
    /// The jobs that the latest restart record asks the next core to resume.
    restart_jobs: []const Restart.Job = &.{},
    /// How many bytes of the text are whole lines.
    valid_len: usize,

    pub fn jobsForRestart(self: *const Loaded, id: ?u64) []const Restart.Job {
        if (id == null or id != self.restart_id) return &.{};
        return self.restart_jobs;
    }

    pub fn deinit(self: Loaded, gpa: Allocator) void {
        gpa.free(self.id);
        if (self.last_request) |last| gpa.free(last.model);
        deinitHistorySlice(gpa, self.history);
        if (self.selection) |chosen| gpa.free(chosen.model);
        if (self.cwd) |cwd| gpa.free(cwd);
        if (self.title) |t| gpa.free(t);
        if (self.transcription_model) |name| gpa.free(name);
        if (self.vars.len > 0) gpa.free(self.vars);
        if (self.agent_vars.len > 0) gpa.free(self.agent_vars);
        freeLoadedSurfaces(gpa, self.surfaces);
        freePosts(gpa, self.posts);
        if (self.header_cwd.len > 0) gpa.free(self.header_cwd);
        if (self.meta.parent) |p| gpa.free(p);
        if (self.meta.agent) |a| gpa.free(a);
        if (self.meta.title) |t| gpa.free(t);
        if (self.meta.call) |call| gpa.free(call);
        deep.deinit(gpa, self.restart_jobs);
        var used = self.used;
        meter.freeUsed(gpa, &used);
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
    /// Optional MIME-bundled body for UI rendering.
    body: content.Body = &.{},
    /// Whether UIs show this event in the transcript.
    visible: bool = false,
};

/// A posted session entry: presentation text, structured data, or both.
pub const Post = struct {
    type: []const u8 = "post",
    id: u32,
    parent: ?u32,
    time: i64,
    name: []const u8 = "",
    result: ?shared_results.Result = null,
    text: []const u8 = "",
    data: ?[]const u8 = null,
    visibility: Visibility = .both,
    origin: Origin = .extension,
    /// The id of the agent that posted the entry when `origin` is `agent`.
    from: []const u8 = "",

    pub const Visibility = protocol.PostVisibility;

    pub const Origin = protocol.PostOrigin;

    /// Returns whether UIs display the post.
    pub fn modelVisible(self: Post) bool {
        if (self.result) |result| return result.content != null;
        return self.visibility != .user and self.text.len > 0;
    }

    pub fn isShown(self: Post) bool {
        if (self.result) |result| return result.isShown();
        return self.visibility != .agent and self.text.len > 0;
    }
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
    /// Duration of compaction in milliseconds, when recorded.
    elapsed_ms: ?u64 = null,
};

/// A tool call issued outside `assistant.tool_calls`, such as a child call
/// invoked by a parent tool. Stored for replay and analysis without entering
/// the model's history.
pub const ToolCall = struct {
    type: []const u8 = "tool_call",
    id: u32,
    parent: ?u32,
    time: i64,
    call_id: []const u8,
    parent_call_id: ?[]const u8 = null,
    name: []const u8,
    args: []const u8 = "",
    /// Null shows the arguments.
    shown: ?Assistant.Shown = .nothing,

    pub fn jsonStringify(self: ToolCall, json: *std.json.Stringify) Io.Writer.Error!void {
        try json.beginObject();
        inline for (.{ "type", "id", "parent", "time", "call_id" }) |name| {
            try json.objectField(name);
            try json.write(@field(self, name));
        }
        if (self.parent_call_id) |parent_call_id| {
            try json.objectField("parent_call_id");
            try json.write(parent_call_id);
        }
        inline for (.{ "name", "args", "shown" }) |name| {
            try json.objectField(name);
            try json.write(@field(self, name));
        }
        try json.endObject();
    }
};

/// Unrecognized record type kept only to preserve the id/parent chain across
/// older or newer session files.
pub const Unknown = struct {
    id: u32,
    parent: ?u32,
};

/// User-facing visual content displayed inline in the transcript.
/// Stored for UI replay only and omitted from model history.
pub const Display = struct {
    type: []const u8 = "display",
    id: u32,
    parent: ?u32,
    time: i64,
    parts: []const Part = &.{},

    pub const Part = struct {
        title: ?content.Block = null,
        fold: ?content.Part.Fold = null,
        id: ?[]const u8 = null,
        layout: content.Part.Layout = .stack,
        caption: ?[]const u8 = null,
        file: ?content.File = null,
        actions: []const content.Part.Action = &.{},
        bundle: content.Bundle = .{},
        artifacts: []const Artifact = &.{},
        parts: []const Part = &.{},

        pub fn jsonStringify(self: Part, json: *std.json.Stringify) Io.Writer.Error!void {
            try self.stringifyAt(json, 0);
        }

        fn stringifyAt(self: Part, json: *std.json.Stringify, depth: usize) Io.Writer.Error!void {
            try json.beginObject();
            if (self.title) |title| {
                try json.objectField("title");
                try json.write(title);
            }
            if (self.fold) |fold| {
                try json.objectField("fold");
                try json.write(fold);
            }
            if (self.id) |id| {
                try json.objectField("id");
                try json.write(id);
            }
            if (self.layout != .stack) {
                try json.objectField("layout");
                try json.write(self.layout);
            }
            if (self.caption) |caption| {
                try json.objectField("caption");
                try json.write(caption);
            }
            if (self.file) |file| {
                try json.objectField("file");
                try json.write(file);
            }
            if (self.actions.len > 0) {
                try json.objectField("actions");
                try json.write(self.actions);
            }
            if (self.bundle.entries.len > 0) {
                try json.objectField("bundle");
                try json.write(self.bundle);
            }
            if (self.artifacts.len > 0) {
                try json.objectField("artifacts");
                try json.write(self.artifacts);
            }
            if (self.parts.len > 0 and depth + 1 < content.max_depth) {
                try json.objectField("parts");
                try json.beginArray();
                for (self.parts) |child| try child.stringifyAt(json, depth + 1);
                try json.endArray();
            }
            try json.endObject();
        }

        pub fn jsonParse(
            arena: Allocator,
            source: anytype,
            options: std.json.ParseOptions,
        ) std.json.ParseError(@TypeOf(source.*))!Part {
            return parseAt(arena, source, options, 0);
        }

        fn parseAt(
            arena: Allocator,
            source: anytype,
            options: std.json.ParseOptions,
            depth: usize,
        ) std.json.ParseError(@TypeOf(source.*))!Part {
            if (depth >= content.max_depth) return error.UnexpectedToken;
            if (try source.next() != .object_begin) return error.UnexpectedToken;
            const alloc_when: std.json.AllocWhen = options.allocate orelse .alloc_if_needed;
            var out: Part = .{};
            while (true) {
                const key_tok = try source.nextAlloc(arena, alloc_when);
                const key = switch (key_tok) {
                    .object_end => break,
                    .string, .allocated_string => |s| s,
                    else => return error.UnexpectedToken,
                };
                if (std.mem.eql(u8, key, "title")) {
                    out.title = try std.json.innerParse(?content.Block, arena, source, options);
                } else if (std.mem.eql(u8, key, "fold")) {
                    out.fold = try std.json.innerParse(?content.Part.Fold, arena, source, options);
                } else if (std.mem.eql(u8, key, "id")) {
                    out.id = try std.json.innerParse(?[]const u8, arena, source, options);
                } else if (std.mem.eql(u8, key, "layout")) {
                    out.layout = try std.json.innerParse(content.Part.Layout, arena, source, options);
                } else if (std.mem.eql(u8, key, "caption")) {
                    out.caption = try std.json.innerParse(?[]const u8, arena, source, options);
                } else if (std.mem.eql(u8, key, "file")) {
                    out.file = try std.json.innerParse(?content.File, arena, source, options);
                } else if (std.mem.eql(u8, key, "actions")) {
                    out.actions = try std.json.innerParse([]const content.Part.Action, arena, source, options);
                } else if (std.mem.eql(u8, key, "bundle")) {
                    out.bundle = try std.json.innerParse(content.Bundle, arena, source, options);
                } else if (std.mem.eql(u8, key, "artifacts")) {
                    out.artifacts = try std.json.innerParse([]const Artifact, arena, source, options);
                } else if (std.mem.eql(u8, key, "parts")) {
                    if (try source.next() != .array_begin) return error.UnexpectedToken;
                    var children: std.ArrayList(Part) = .empty;
                    while (try source.peekNextTokenType() != .array_end) {
                        try children.append(arena, try parseAt(arena, source, options, depth + 1));
                    }
                    _ = try source.next();
                    out.parts = children.items;
                } else if (options.ignore_unknown_fields) {
                    try source.skipValue();
                } else {
                    return error.UnknownField;
                }
            }
            return out;
        }

        pub fn jsonParseFromValue(
            arena: Allocator,
            value: std.json.Value,
            options: std.json.ParseOptions,
        ) std.json.ParseFromValueError!Part {
            return parseValueAt(arena, value, options, 0);
        }

        fn parseValueAt(
            arena: Allocator,
            value: std.json.Value,
            options: std.json.ParseOptions,
            depth: usize,
        ) std.json.ParseFromValueError!Part {
            if (depth >= content.max_depth) return error.UnexpectedToken;
            if (value != .object) return error.UnexpectedToken;
            var out: Part = .{};
            var it = value.object.iterator();
            while (it.next()) |kv| {
                const key = kv.key_ptr.*;
                const val = kv.value_ptr.*;
                if (std.mem.eql(u8, key, "title")) {
                    out.title = try std.json.innerParseFromValue(?content.Block, arena, val, options);
                } else if (std.mem.eql(u8, key, "fold")) {
                    out.fold = try std.json.innerParseFromValue(?content.Part.Fold, arena, val, options);
                } else if (std.mem.eql(u8, key, "id")) {
                    out.id = try std.json.innerParseFromValue(?[]const u8, arena, val, options);
                } else if (std.mem.eql(u8, key, "layout")) {
                    out.layout = try std.json.innerParseFromValue(content.Part.Layout, arena, val, options);
                } else if (std.mem.eql(u8, key, "caption")) {
                    out.caption = try std.json.innerParseFromValue(?[]const u8, arena, val, options);
                } else if (std.mem.eql(u8, key, "file")) {
                    out.file = try std.json.innerParseFromValue(?content.File, arena, val, options);
                } else if (std.mem.eql(u8, key, "actions")) {
                    out.actions = try std.json.innerParseFromValue([]const content.Part.Action, arena, val, options);
                } else if (std.mem.eql(u8, key, "bundle")) {
                    out.bundle = try std.json.innerParseFromValue(content.Bundle, arena, val, options);
                } else if (std.mem.eql(u8, key, "artifacts")) {
                    out.artifacts = try std.json.innerParseFromValue([]const Artifact, arena, val, options);
                } else if (std.mem.eql(u8, key, "parts")) {
                    if (val != .array) return error.UnexpectedToken;
                    const children = try arena.alloc(Part, val.array.items.len);
                    for (val.array.items, 0..) |item, i| {
                        children[i] = try parseValueAt(arena, item, options, depth + 1);
                    }
                    out.parts = children;
                } else if (!options.ignore_unknown_fields) {
                    return error.UnknownField;
                }
            }
            return out;
        }
    };

    pub const Artifact = struct {
        mime: []const u8,
        file: []const u8,
        bytes: u64 = 0,
        image_size: ?content.ImageSize = null,

        pub fn jsonStringify(self: Artifact, json: *std.json.Stringify) Io.Writer.Error!void {
            try json.beginObject();
            inline for (.{ "mime", "file", "bytes" }) |name| {
                try json.objectField(name);
                try json.write(@field(self, name));
            }
            if (self.image_size) |size| {
                try json.objectField("image_size");
                try json.write(size);
            }
            try json.endObject();
        }
    };
};

/// Persistent named surface update. Stored for session state restoration
/// and omitted from model history and transcript replay.
pub const Surface = struct {
    type: []const u8 = "surface",
    id: u32,
    parent: ?u32,
    surface: []const u8,
    agent: []const u8 = "",
    title: []const u8 = "",
    time: i64,
    parts: []const Display.Part = &.{},
    data: []const u8 = "",
    data_file: []const u8 = "",
    actions: []const []const u8 = &.{},
};

/// Removal of a persisted named surface. Stored for session state restoration
/// and omitted from model history and transcript replay.
pub const SurfaceRemove = struct {
    type: []const u8 = "surface_remove",
    id: u32,
    parent: ?u32,
    surface: []const u8,
    time: i64,
};

pub const Record = union(enum) {
    user: User,
    event: Event,
    assistant: Assistant,
    tool_call: ToolCall,
    tool_result: ToolResult,
    display: Display,
    surface: Surface,
    surface_remove: SurfaceRemove,
    selection: Selection,
    usage: Usage,
    compaction: Compaction,
    cwd: Cwd,
    title: Title,
    @"var": Var,
    transcription_model: TranscriptionModel,
    post: Post,
    restart: Restart,
    unknown: Unknown,
};

/// A session file as its records.
pub const File = struct {
    id: []const u8,
    header_cwd: []const u8 = "",
    meta: AgentMeta = .{},
    /// The records of the conversation, oldest first.
    path: []const Record,
    used: meter.Used,
    /// The usage record that the file got last.
    last_request: ?Usage,
    /// The id of the last record. Null when the file has no record.
    leaf: ?u32,
    /// How many bytes of the text are whole lines.
    valid_len: usize,
};

const Node = struct { parent: ?u32, record: Record };

/// Lightweight metadata for one complete record line in a journal file.
pub const LineRef = struct {
    tag: std.meta.Tag(Record),
    id: u32,
    parent: ?u32,
    line: []const u8,
    /// False for a post that UIs do not display.
    shown: bool = true,
};

/// Lightweight file-offset metadata for one complete record line on disk.
pub const FileLineRef = struct {
    tag: std.meta.Tag(Record),
    id: u32,
    parent: ?u32,
    offset: u64,
    len: u32,
    /// False for a post that UIs do not display.
    shown: bool = true,
};

/// Active branch of a journal file stored as byte offsets without reading payloads.
pub const FileIndex = struct {
    branch: []const FileLineRef,
};

/// Scans an open journal file sequentially with a fixed read buffer into its
/// active branch of record byte offsets. Drops an incomplete trailing line.
pub fn readFileIndex(
    gpa: Allocator,
    arena: Allocator,
    io: Io,
    file: Io.File,
) (ParseError || error{ReadFailed})!FileIndex {
    var buffer: [65536]u8 = undefined;
    var reader = file.reader(io, &buffer);
    var line_scratch: Io.Writer.Allocating = .init(gpa);
    defer line_scratch.deinit();
    var fallback_arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer fallback_arena_state.deinit();

    var nodes: std.ArrayList(FileLineRef) = .empty;
    var has_header = false;
    var linear = true;
    var file_offset: u64 = 0;

    while (true) {
        const next = try readCompleteLine(&reader.interface, &line_scratch);
        const line = switch (next) {
            .line => |l| l,
            .eof_clean, .eof_truncated => break,
        };
        const line_offset = file_offset;
        file_offset += line.len + 1;

        if (!has_header) {
            defer _ = fallback_arena_state.reset(.retain_capacity);
            const head = try parseLine(Header, fallback_arena_state.allocator(), line);
            try checkHeader(head);
            has_header = true;
            continue;
        }
        const meta = scanPrefixMeta(line) orelse blk: {
            defer _ = fallback_arena_state.reset(.retain_capacity);
            break :blk try scanLineMeta(fallback_arena_state.allocator(), line);
        };
        if (meta.id != nodes.items.len) return error.Invalid;
        if (meta.parent) |parent| if (parent >= meta.id) return error.Invalid;
        if (meta.id == 0) {
            if (meta.parent != null) linear = false;
        } else if (meta.parent != meta.id - 1) {
            linear = false;
        }
        const line_len = std.math.cast(u32, line.len) orelse return error.Invalid;
        const shown = (meta.tag != .post and meta.tag != .event) or blk: {
            defer _ = fallback_arena_state.reset(.retain_capacity);
            break :blk try isRecordLineShown(fallback_arena_state.allocator(), meta.tag, line);
        };
        try nodes.append(arena, .{
            .tag = meta.tag,
            .id = meta.id,
            .parent = meta.parent,
            .offset = line_offset,
            .len = line_len,
            .shown = shown,
        });
    }
    if (!has_header) return error.Invalid;
    if (linear or nodes.items.len == 0) return .{ .branch = nodes.items };

    var branch: std.ArrayList(FileLineRef) = .empty;
    var next: ?u32 = @intCast(nodes.items.len - 1);
    while (next) |index| : (next = nodes.items[index].parent) {
        try branch.append(arena, nodes.items[index]);
    }
    std.mem.reverse(FileLineRef, branch.items);
    return .{ .branch = branch.items };
}

/// Active branch of a journal file without full record parsing.
pub const Index = struct {
    branch: []const LineRef,
};

/// Scans a journal file into its active branch of record line slices without
/// parsing record payloads. Drops an incomplete trailing line.
pub fn readIndex(arena: Allocator, text: []const u8) ParseError!Index {
    var scratch_state: std.heap.ArenaAllocator = .init(arena);
    defer scratch_state.deinit();
    var nodes: std.ArrayList(LineRef) = .empty;
    var header: ?Header = null;
    var linear = true;
    var valid_len: usize = 0;
    while (std.mem.findScalarPos(u8, text, valid_len, '\n')) |end| {
        const line = text[valid_len..end];
        valid_len = end + 1;
        if (header == null) {
            header = try parseLine(Header, arena, line);
            try checkHeader(header.?);
            continue;
        }
        const meta = blk: {
            defer _ = scratch_state.reset(.retain_capacity);
            break :blk try scanLineMeta(scratch_state.allocator(), line);
        };
        if (meta.id != nodes.items.len) return error.Invalid;
        if (meta.parent) |parent| if (parent >= meta.id) return error.Invalid;
        if (meta.id == 0) {
            if (meta.parent != null) linear = false;
        } else if (meta.parent != meta.id - 1) {
            linear = false;
        }
        try nodes.append(arena, .{
            .tag = meta.tag,
            .id = meta.id,
            .parent = meta.parent,
            .line = line,
            .shown = (meta.tag != .post and meta.tag != .event) or blk: {
                defer _ = scratch_state.reset(.retain_capacity);
                break :blk try isRecordLineShown(scratch_state.allocator(), meta.tag, line);
            },
        });
    }
    _ = header orelse return error.Invalid;
    if (linear or nodes.items.len == 0) return .{ .branch = nodes.items };

    var branch: std.ArrayList(LineRef) = .empty;
    var next: ?u32 = @intCast(nodes.items.len - 1);
    while (next) |index| : (next = nodes.items[index].parent) {
        try branch.append(arena, nodes.items[index]);
    }
    std.mem.reverse(LineRef, branch.items);
    return .{ .branch = branch.items };
}

/// Writes the session file `file` to `out` with `Header.sealed` set. Every
/// record keeps its id and parent. A reply loses its provider state when the
/// model no longer reads it: the reply is off the active branch, or the last
/// compaction on the branch summarized it. Drops an incomplete trailing line.
pub fn trim(
    gpa: Allocator,
    io: Io,
    file: Io.File,
    out: *Io.Writer,
) (ParseError || error{ ReadFailed, WriteFailed })!void {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var scratch_state: std.heap.ArenaAllocator = .init(gpa);
    defer scratch_state.deinit();
    const scratch = scratch_state.allocator();
    var line_scratch: Io.Writer.Allocating = .init(gpa);
    defer line_scratch.deinit();
    var buffer: [65536]u8 = undefined;

    const TrimNode = struct { tag: std.meta.Tag(Record), parent: ?u32, kept: u32 = 0, read: bool = false };
    var nodes: std.ArrayList(TrimNode) = .empty;
    var header: ?Header = null;
    var sealed: Sealed = .{};
    var var_map: VarMap = .empty;
    defer deinitVarMap(arena, &var_map);
    var reader = file.reader(io, &buffer);
    while (true) {
        defer _ = scratch_state.reset(.retain_capacity);
        const line = switch (try readCompleteLine(&reader.interface, &line_scratch)) {
            .line => |line| line,
            .eof_clean, .eof_truncated => break,
        };
        if (header == null) {
            header = try deep.dupe(arena, try parseLine(Header, scratch, line));
            try checkHeader(header.?);
            continue;
        }

        const meta = scanPrefixMeta(line) orelse try scanLineMeta(scratch, line);
        if (meta.id != nodes.items.len) return error.Invalid;
        if (meta.parent) |parent| if (parent >= meta.id) return error.Invalid;
        var node: TrimNode = .{ .tag = meta.tag, .parent = meta.parent };
        switch (meta.tag) {
            .user => {
                sealed.has_message = true;
                if (sealed.preview == null) {
                    const prompt = try parseLine(struct { text: []const u8 }, scratch, line);
                    const formatted = try formatPreview(arena, prompt.text);
                    if (formatted.len > 0) sealed.preview = formatted;
                }
            },
            .assistant => sealed.has_message = true,
            .title => {
                const record = try parseLine(struct { title: []const u8 }, scratch, line);
                sealed.title = if (record.title.len > 0) try arena.dupe(u8, record.title) else null;
            },
            .@"var" => {
                const record = try parseLine(Var, scratch, line);
                if (record.scope == .session) try putVarEntry(arena, &var_map, record.name, record.value.text);
            },
            .compaction => node.kept = (try parseLine(struct { kept: u32 }, scratch, line)).kept,
            .tool_result => {
                const nested = toolResultHasParentCallId(line) orelse nested: {
                    const result = try parseLine(struct { parent_call_id: ?[]const u8 = null }, scratch, line);
                    break :nested result.parent_call_id != null;
                };
                node.read = !nested;
            },
            .post => {
                const post = try parseLine(Post, scratch, line);
                node.read = post.modelVisible();
                if (node.read) {
                    sealed.has_message = true;
                    if (sealed.preview == null) {
                        const formatted = try formatPreview(arena, post.text);
                        if (formatted.len > 0) sealed.preview = formatted;
                    }
                }
            },
            else => {},
        }
        try nodes.append(arena, node);
    }
    var head = header orelse return error.Invalid;
    const vars_json = try serializeVarMap(arena, &var_map);
    sealed.vars = if (vars_json.len > 0) .{ .text = vars_json } else null;
    head.sealed = sealed;

    const keeps_state = try arena.alloc(bool, nodes.items.len);
    @memset(keeps_state, false);
    var branch: std.ArrayList(u32) = .empty;
    var next: ?u32 = if (nodes.items.len > 0) @intCast(nodes.items.len - 1) else null;
    while (next) |id| : (next = nodes.items[id].parent) try branch.append(arena, id);
    std.mem.reverse(u32, branch.items);
    var live: std.ArrayList(u32) = .empty;
    for (branch.items) |id| {
        const node = nodes.items[id];
        switch (node.tag) {
            .user, .assistant, .event => try live.append(arena, id),
            .tool_result, .post => if (node.read) try live.append(arena, id),
            .compaction => {
                const kept: usize = @min(node.kept, live.items.len);
                const dropped = live.items.len - kept;
                if (dropped == 0) {
                    try live.insert(arena, 0, id);
                } else {
                    if (kept > 0 and dropped > 1) {
                        @memmove(live.items[1 .. 1 + kept], live.items[dropped .. dropped + kept]);
                    }
                    live.items[0] = id;
                    live.items.len = 1 + kept;
                }
            },
            else => {},
        }
    }
    for (live.items) |id| keeps_state[id] = true;

    std.json.Stringify.value(head, .{ .emit_null_optional_fields = false }, out) catch return error.WriteFailed;
    try out.writeByte('\n');
    reader = file.reader(io, &buffer);
    _ = try readCompleteLine(&reader.interface, &line_scratch);
    for (nodes.items, keeps_state) |node, keeps| {
        defer _ = scratch_state.reset(.retain_capacity);
        const line = switch (try readCompleteLine(&reader.interface, &line_scratch)) {
            .line => |line| line,
            .eof_clean, .eof_truncated => return error.Invalid,
        };
        if (node.tag != .assistant or keeps or std.mem.find(u8, line, "\"state\":{") == null) {
            try out.writeAll(line);
        } else {
            var reply = try parseLine(Assistant, scratch, line);
            reply.state = null;
            std.json.Stringify.value(reply, .{}, out) catch return error.WriteFailed;
        }
        try out.writeByte('\n');
    }
}

/// Parses one complete journal record line whose record tag is already known.
pub fn parseRecord(arena: Allocator, tag: std.meta.Tag(Record), line: []const u8) ParseError!Record {
    return switch (tag) {
        inline else => |known| @unionInit(
            Record,
            @tagName(known),
            try parseLine(@FieldType(Record, @tagName(known)), arena, line),
        ),
    };
}

fn parsePost(arena: Allocator, tag: std.meta.Tag(Record), line: []const u8) ParseError!Post {
    if (tag == .event) return eventPost(try parseLine(Event, arena, line));
    return parseLine(Post, arena, line);
}

fn isRecordLineShown(arena: Allocator, tag: std.meta.Tag(Record), line: []const u8) ParseError!bool {
    if (tag == .event) {
        const EventShown = struct { text: []const u8 = "", visible: bool = false };
        const event = try parseLine(EventShown, arena, line);
        return event.visible and event.text.len > 0;
    }
    return (try parseLine(Post, arena, line)).isShown();
}

const LineMeta = struct {
    tag: std.meta.Tag(Record),
    id: u32,
    parent: ?u32,
};

fn recordTag(kind: []const u8) std.meta.Tag(Record) {
    return std.meta.stringToEnum(std.meta.Tag(Record), kind) orelse .unknown;
}

fn scanLineMeta(arena: Allocator, line: []const u8) ParseError!LineMeta {
    if (scanPrefixMeta(line)) |meta| return meta;
    const raw = try parseLine(struct { type: []const u8, id: u32, parent: ?u32 }, arena, line);
    return .{ .tag = recordTag(raw.type), .id = raw.id, .parent = raw.parent };
}

/// Returns null when `line` is cut before one of the fields, or a field needs a full parse.
fn scanPrefixMeta(line: []const u8) ?LineMeta {
    var fields: JsonFields = JsonFields.init(line) catch return null;
    var kind: ?[]const u8 = null;
    var id: ?u32 = null;
    var parent: ??u32 = null;
    while (fields.next() catch return null) |field| {
        switch (std.meta.stringToEnum(std.meta.FieldEnum(LineMeta), field.name) orelse .tag) {
            .tag => if (std.mem.eql(u8, field.name, "type")) {
                kind = plainString(field.value) orelse return null;
            },
            .id => id = std.fmt.parseInt(u32, field.value, 10) catch return null,
            .parent => parent = if (std.mem.eql(u8, field.value, "null"))
                @as(?u32, null)
            else
                std.fmt.parseInt(u32, field.value, 10) catch return null,
        }
        return .{ .tag = recordTag(kind orelse continue), .id = id orelse continue, .parent = parent orelse continue };
    }
    return null;
}

/// Returns the type of the record in `line`, which can be cut after the type.
/// Returns null when `line` has no type or the type has an escape.
pub fn recordType(line: []const u8) ?[]const u8 {
    return stringField(line, "type");
}

/// Returns the string field `name` of the record in `line`, which can be cut
/// after the field. Returns null when `line` has no such field or the string
/// has an escape.
fn stringField(line: []const u8, name: []const u8) ?[]const u8 {
    var fields: JsonFields = JsonFields.init(line) catch return null;
    while (fields.next() catch return null) |field| {
        if (std.mem.eql(u8, field.name, name)) return plainString(field.value);
    }
    return null;
}

fn intField(line: []const u8, name: []const u8) ?i64 {
    var fields: JsonFields = JsonFields.init(line) catch return null;
    while (fields.next() catch return null) |field| {
        if (std.mem.eql(u8, field.name, name)) return std.fmt.parseInt(i64, field.value, 10) catch null;
    }
    return null;
}

/// Returns the content of a JSON string without escapes, or null for another value.
fn plainString(value: []const u8) ?[]const u8 {
    if (value.len < 2 or value[0] != '"' or std.mem.findScalar(u8, value, '\\') != null) return null;
    return value[1 .. value.len - 1];
}

/// Reads the text of a session file. `arena` owns the result. Drops a last
/// line that has no line break, because it was cut.
pub fn read(arena: Allocator, text: []const u8) ParseError!File {
    return readLines(true, arena, text, null, null);
}

/// The message of `record`: a post when an agent sent it, or a prompt.
fn userMessage(arena: Allocator, source: ?ArtifactSource, record: User) Allocator.Error!Message {
    if (record.from) |from| return .{ .post = .{ .from = from, .text = record.text } };
    const hydrated = try hydrateUserAttachmentsArena(arena, source, &record);
    return .{ .user = .{
        .text = record.text,
        .medium = record.medium,
        .typed = record.typed,
        .occurrences = hydrated.occurrences,
        .payloads = hydrated.payloads,
    } };
}

const Projected = struct {
    id: u32,
    message: Message,
    time: i64 = 0,
    is_error: bool = false,
    details: []const u8 = "",
};

fn postMessage(post: Post) ?Projected {
    if (!post.modelVisible()) return null;
    return .{
        .id = post.id,
        .time = post.time,
        .message = .{ .post = .{
            .name = post.name,
            .from = post.from,
            .text = if (post.result) |result| result.modelText() else post.text,
            .content = if (post.result) |result| result.content else null,
        } },
    };
}

fn recordToMessage(
    arena: Allocator,
    record: Record,
    source: ?ArtifactSource,
) Allocator.Error!?Projected {
    return switch (record) {
        .user => |r| .{ .id = r.id, .time = r.time, .message = try userMessage(arena, source, r) },
        .assistant => |r| blk: {
            const calls = try arena.alloc(provider.ToolCall, r.calls.len);
            for (calls, r.calls) |*call, stored| call.* = .{
                .id = stored.id,
                .name = stored.name,
                .args_json = stored.args,
            };
            break :blk .{ .id = r.id, .time = r.time, .message = .{ .assistant = .{
                .text = r.text,
                .thinking = r.thinking,
                .tool_calls = calls,
                .state = r.state,
            } } };
        },
        .tool_result => |r| if (r.parent_call_id != null) null else blk: {
            const model = try projectToolResultForModel(arena, source, &r);
            break :blk .{
                .id = r.id,
                .time = r.time,
                .is_error = r.is_error,
                .details = r.detailsText(),
                .message = .{ .tool_result = .{
                    .call_id = r.call_id,
                    .text = model.text,
                    .images = model.images,
                    .image_offsets = model.image_offsets,
                } },
            };
        },
        .event => |r| postMessage(eventPost(r)),
        .post => |r| postMessage(r),
        .compaction,
        .selection,
        .cwd,
        .title,
        .@"var",
        .transcription_model,
        .usage,
        .tool_call,
        .display,
        .surface,
        .surface_remove,
        .restart,
        .unknown,
        => null,
    };
}

pub fn branchEntries(arena: Allocator, text: []const u8, at: ?u32, context: bool) ParseError![]const Entry {
    return branchEntriesWithArtifacts(arena, text, at, context, null);
}

/// Copies the conversation entries and posted entries on the branch ending at
/// `at` (or the leaf) into `arena`. With `context`, keeps only entries that
/// enter the model context and applies compaction.
pub fn branchSnapshots(
    arena: Allocator,
    text: []const u8,
    at: ?u32,
    context: bool,
    source: ?ArtifactSource,
) ParseError![]const Snapshot {
    const file = try readLines(false, arena, text, null, at);
    var entries: std.ArrayList(Snapshot) = .empty;
    for (try inCallOrder(arena, file.path)) |record| {
        const posted: ?Post = switch (record) {
            .post => |post| post,
            .event => |event| eventPost(event),
            else => null,
        };
        if (posted) |post| {
            const model = post.modelVisible();
            if (context and !model) continue;
            try entries.append(arena, .{ .id = post.id, .time = post.time, .body = .{ .post = .{
                .name = post.name,
                .text = post.text,
                .result = post.result,
                .data = post.data,
                .origin = post.origin,
                .from = post.from,
                .visibility = post.visibility,
            } } });
            continue;
        }
        if (record == .tool_call) {
            if (context) continue;
            const call = record.tool_call;
            try entries.append(arena, .{
                .id = call.id,
                .time = call.time,
                .body = .{ .tool_call = .{
                    .call_id = call.call_id,
                    .parent_call_id = call.parent_call_id orelse "",
                    .name = call.name,
                    .args_json = call.args,
                } },
            });
            continue;
        }
        if (record == .tool_result and record.tool_result.parent_call_id != null) {
            if (context) continue;
            const r = record.tool_result;
            const model = try projectToolResultForModel(arena, source, &r);
            const images = try arena.alloc(Snapshot.Image, model.images.len);
            for (images, model.images) |*dst, src| dst.* = .{
                .media_type = try arena.dupe(u8, src.media_type),
                .bytes = std.base64.standard.Decoder.calcSizeForSlice(src.data) catch src.data.len,
            };
            try entries.append(arena, .{
                .id = r.id,
                .time = r.time,
                .body = .{ .tool_result = .{
                    .call_id = r.call_id,
                    .parent_call_id = r.parent_call_id,
                    .is_error = r.is_error,
                    .text = model.text,
                    .details = r.detailsText(),
                    .result = try hydrateResult(arena, source, &r),
                    .images = images,
                } },
            });
            continue;
        }
        if (try recordToMessage(arena, record, source)) |item| {
            var body = try Snapshot.fromMessage(arena, item.message);
            if (body == .tool_result) {
                body.tool_result.is_error = item.is_error;
                body.tool_result.details = item.details;
                body.tool_result.result = try hydrateResult(arena, source, &record.tool_result);
            }
            try entries.append(arena, .{
                .id = item.id,
                .time = item.time,
                .body = body,
            });
        } else if (record == .compaction) {
            const r = record.compaction;
            const summary: Snapshot = .{ .id = r.id, .time = r.time, .body = .{ .summary = r.summary } };
            if (!context) {
                try entries.append(arena, summary);
                continue;
            }
            if (r.kept > entries.items.len) return error.Invalid;
            const dropped = entries.items.len - r.kept;
            try entries.replaceRange(arena, 0, dropped, &.{summary});
        }
    }
    return entries.items;
}

pub const SnapshotKind = std.meta.Tag(Snapshot.Body);
pub const SnapshotKindSet = std.EnumSet(SnapshotKind);

/// One end of the range of entries that a history query returns.
pub const HistoryBound = union(enum) {
    /// The position among the matching entries, counted from 1. A negative
    /// position counts from the end.
    position: i64,
    /// The id of an entry on the branch, which the filters can exclude. Null
    /// is an id that no entry has.
    id: ?u32,
};

/// Parameters for querying branch snapshots from a journal or history cache.
pub const HistoryQuery = struct {
    at: ?u32 = null,
    context: bool = false,
    kinds: SnapshotKindSet = .full,
    /// Keeps only assistant entries that call this tool, and its results. This
    /// is the internal name, such as `docs__list`.
    tool: ?[]const u8 = null,
    /// Keeps only posts with this name.
    name: ?[]const u8 = null,
    /// Keeps only entries whose searchable fields contain this phrase (ASCII case-insensitive).
    text: ?[]const u8 = null,
    /// Keeps only entries with `time >= since_ms` (Unix milliseconds).
    since_ms: ?i64 = null,
    /// Keeps only entries with `time < until_ms` (Unix milliseconds).
    until_ms: ?i64 = null,
    /// Maximum number of entries returned after `[from, to]` slicing.
    limit: ?usize = null,
    /// Omits posts without model content and removes post details.
    script_visible: bool = false,
    from: ?HistoryBound = null,
    to: ?HistoryBound = null,
};

/// Selects the entries that a query returns, so that a caller copies only those
/// entries. The caller adds the branch's entries in branch order.
pub const HistorySelection = struct {
    arena: Allocator,
    query: HistoryQuery,
    ids: std.ArrayList(u32),
    /// The indexes in `ids` of the entries that match the filters.
    matches: std.ArrayList(u32),
    /// The call ids whose most recent call is to `query.tool`.
    tool_calls: std.StringHashMapUnmanaged(void) = .empty,

    /// The fields of an entry that a query can filter on.
    pub const Fields = union(SnapshotKind) {
        user,
        assistant: []const provider.ToolCall,
        tool_call: struct { call_id: []const u8, name: []const u8 },
        /// The id of the call.
        tool_result: []const u8,
        summary,
        /// The name of the post.
        post: []const u8,
    };

    /// `entry_count` is the most entries that the caller adds.
    pub fn init(arena: Allocator, query: HistoryQuery, entry_count: usize) Allocator.Error!HistorySelection {
        return .{
            .arena = arena,
            .query = query,
            .ids = try .initCapacity(arena, entry_count),
            .matches = try .initCapacity(arena, entry_count),
        };
    }

    /// `fields` can be freed after the call.
    pub fn add(self: *HistorySelection, id: u32, fields: Fields) Allocator.Error!void {
        return self.addFiltered(id, fields, true);
    }

    /// Matches an entry only when both `extra_match` and the query filters pass,
    /// while still updating tool call tracking for later `tool_result` entries.
    pub fn addFiltered(
        self: *HistorySelection,
        id: u32,
        fields: Fields,
        extra_match: bool,
    ) Allocator.Error!void {
        const index: u32 = @intCast(self.ids.items.len);
        self.ids.appendAssumeCapacity(id);
        switch (fields) {
            .assistant => |calls| try self.trackCalls(calls),
            .tool_call => |call| try self.trackSingleCall(call.call_id, call.name),
            else => {},
        }
        if (extra_match and self.isMatch(fields)) self.matches.appendAssumeCapacity(index);
    }

    /// The indexes of the entries to return, in the order they were added.
    pub fn selected(self: *const HistorySelection) []const u32 {
        const first = self.firstMatch() orelse return &.{};
        const last = self.lastMatch() orelse return &.{};
        if (first > last) return &.{};
        const slice = self.matches.items[first .. last + 1];
        return applyHistoryLimit(u32, slice, self.query.from != null, self.query.limit);
    }

    /// How many entries match the filters, inside and outside the range.
    pub fn total(self: *const HistorySelection) usize {
        return self.matches.items.len;
    }

    fn trackCalls(self: *HistorySelection, calls: []const provider.ToolCall) Allocator.Error!void {
        for (calls) |call| try self.trackSingleCall(call.id, call.name);
    }

    fn trackSingleCall(self: *HistorySelection, call_id: []const u8, name: []const u8) Allocator.Error!void {
        const tool = self.query.tool orelse return;
        if (std.mem.eql(u8, name, tool)) {
            try self.tool_calls.put(self.arena, try self.arena.dupe(u8, call_id), {});
        } else {
            _ = self.tool_calls.remove(call_id);
        }
    }

    fn isMatch(self: *const HistorySelection, fields: Fields) bool {
        if (!self.query.kinds.contains(fields)) return false;
        if (self.query.name) |name| {
            if (fields != .post or !std.mem.eql(u8, fields.post, name)) return false;
        }
        const tool = self.query.tool orelse return true;
        return switch (fields) {
            .assistant => |calls| for (calls) |call| {
                if (std.mem.eql(u8, call.name, tool)) break true;
            } else false,
            .tool_call => |call| std.mem.eql(u8, call.name, tool),
            .tool_result => |call_id| self.tool_calls.contains(call_id),
            .user, .summary, .post => false,
        };
    }

    fn firstMatch(self: *const HistorySelection) ?usize {
        const len = self.matches.items.len;
        const bound = self.query.from orelse return 0;
        switch (bound) {
            .position => |position| {
                if (position <= 0) return if (position == 0) 0 else len -| @abs(position);
                return std.math.cast(usize, position - 1);
            },
            .id => |id| {
                const start = self.indexOf(id) orelse return null;
                for (self.matches.items, 0..) |match, index| if (match >= start) return index;
                return null;
            },
        }
    }

    fn lastMatch(self: *const HistorySelection) ?usize {
        const len = self.matches.items.len;
        if (len == 0) return null;
        const bound = self.query.to orelse return len - 1;
        switch (bound) {
            .position => |position| {
                if (position == 0) return null;
                if (position > 0) return @min(std.math.cast(usize, position - 1) orelse len - 1, len - 1);
                return std.math.sub(usize, len, @abs(position)) catch null;
            },
            .id => |id| {
                const end = self.indexOf(id) orelse return null;
                var count = len;
                while (count > 0) : (count -= 1) if (self.matches.items[count - 1] <= end) return count - 1;
                return null;
            },
        }
    }

    fn indexOf(self: *const HistorySelection, id: ?u32) ?usize {
        return std.mem.findScalar(u32, self.ids.items, id orelse return null);
    }
};

/// Result of a snapshot history query.
pub const HistoryPage = struct {
    entries: []const Snapshot,
    total: usize,
};

/// Append-only index of journal lines enabling incremental branch history queries
/// without rereading or reparsing earlier journal bytes.
pub const HistoryIndex = struct {
    source_kind: SourceKind = .none,
    /// The journal's `file_generation` when its file was read.
    generation: u32 = 0,
    synced_bytes: u64 = 0,
    header_checked: bool = false,
    nodes: std.ArrayList(IndexedNode) = .empty,
    /// The reply that `call_hashes` belongs to.
    reply: ?u32 = null,
    /// Hashes of the call ids of `reply`, in order.
    call_hashes: std.ArrayList(u64) = .empty,
    bytes_read: usize = 0,

    const SourceKind = enum { none, open, memory };

    const IndexedNode = struct {
        parent: ?u32,
        offset: u64,
        len: u32,
        time: i64 = 0,
        tag: std.meta.Tag(Record),
        snapshot_kind: ?SnapshotKind,
        model_visible: bool,
        /// False for a post that UIs do not display.
        shown: bool,
        nested: bool = false,
        kept: u32 = 0,
        /// Hash of the id of the call that a result answers.
        call_hash: u64 = 0,
        /// Position of that call in its reply. Set when the reply has more
        /// than one result.
        call: u32 = 0,
    };

    pub fn deinit(self: *HistoryIndex, gpa: Allocator) void {
        self.call_hashes.deinit(gpa);
        self.nodes.deinit(gpa);
        self.* = undefined;
    }

    pub fn clear(self: *HistoryIndex) void {
        self.source_kind = .none;
        self.generation = 0;
        self.synced_bytes = 0;
        self.header_checked = false;
        self.reply = null;
        self.nodes.clearRetainingCapacity();
    }

    pub fn release(self: *HistoryIndex, gpa: Allocator) void {
        self.call_hashes.deinit(gpa);
        self.call_hashes = .empty;
        self.reply = null;
        self.nodes.deinit(gpa);
        self.nodes = .empty;
        self.source_kind = .none;
        self.generation = 0;
        self.synced_bytes = 0;
        self.header_checked = false;
    }
};

/// Whether `time` falls inside `[query.since_ms, query.until_ms)`.
pub fn matchesHistoryTime(time: i64, query: HistoryQuery) bool {
    if (query.since_ms) |since| if (time < since) return false;
    if (query.until_ms) |until| if (time >= until) return false;
    return true;
}

/// Whether `post` is visible to `lua` tool scripts.
pub fn isScriptVisiblePost(post: Snapshot.Posted) bool {
    return if (post.result) |result| result.content != null else post.visibility != .user and post.text.len > 0;
}

/// Strips script-hidden fields from `snap` when `script_visible` is set.
pub fn sanitizeHistorySnapshot(snap: Snapshot, script_visible: bool) Snapshot {
    if (!script_visible) return snap;
    var out = snap;
    if (out.body == .post) {
        out.body.post.data = null;
        if (out.body.post.result) |*result| result.details = null;
    }
    return out;
}

/// Applies `query.limit` to an already sliced range (first `limit` when `has_from`
/// is true, else last `limit`).
fn applyHistoryLimit(comptime T: type, slice: []const T, has_from: bool, maybe_limit: ?usize) []const T {
    const limit = maybe_limit orelse return slice;
    if (limit >= slice.len) return slice;
    return if (has_from) slice[0..limit] else slice[slice.len - limit ..];
}

/// Computes the half-open `[start, end)` range for integer position bounds and `limit`.
pub fn historyPositionRange(
    len: usize,
    query: HistoryQuery,
) struct { start: usize, end: usize } {
    if (len == 0) return .{ .start = 0, .end = 0 };
    const first: usize = if (query.from) |bound| switch (bound) {
        .position => |pos| if (pos <= 0)
            (if (pos == 0) 0 else len -| @abs(pos))
        else
            std.math.cast(usize, pos - 1) orelse return .{ .start = 0, .end = 0 },
        .id => return .{ .start = 0, .end = 0 },
    } else 0;
    const last: usize = if (query.to) |bound| switch (bound) {
        .position => |pos| if (pos == 0)
            return .{ .start = 0, .end = 0 }
        else if (pos > 0)
            @min(std.math.cast(usize, pos - 1) orelse len - 1, len - 1)
        else
            std.math.sub(usize, len, @abs(pos)) catch return .{ .start = 0, .end = 0 },
        .id => return .{ .start = 0, .end = 0 },
    } else len - 1;
    if (first > last or first >= len) return .{ .start = 0, .end = 0 };
    const count = last + 1 - first;
    const limit = query.limit orelse return .{ .start = first, .end = last + 1 };
    if (limit >= count) return .{ .start = first, .end = last + 1 };
    return if (query.from != null)
        .{ .start = first, .end = first + limit }
    else
        .{ .start = last + 1 - limit, .end = last + 1 };
}

fn matchesToolNameText(name: []const u8, needle: []const u8) bool {
    var buf: [256]u8 = undefined;
    const dotted = protocol.dottedToolNameBuf(&buf, name);
    return session_dirs.findIgnoreCase(dotted, needle) != null;
}

/// Whether `snap` contains `needle` (ASCII case-insensitive) in any searchable field.
pub fn matchesHistoryText(snap: Snapshot, needle: []const u8) bool {
    if (needle.len == 0) return true;
    const has = session_dirs.findIgnoreCase;
    return switch (snap.body) {
        .user => |prompt| has(prompt.text, needle) != null,
        .assistant => |reply| blk: {
            if (has(reply.text, needle) != null or has(reply.thinking, needle) != null) break :blk true;
            for (reply.calls) |call| {
                if (matchesToolNameText(call.name, needle) or has(call.args_json, needle) != null) break :blk true;
            }
            break :blk false;
        },
        .tool_call => |call| matchesToolNameText(call.name, needle) or has(call.args_json, needle) != null,
        .tool_result => |result| has(result.text, needle) != null,
        .summary => |text| has(text, needle) != null,
        .post => |post| if (post.result) |result| blk: {
            const value = result.content orelse break :blk false;
            break :blk switch (value) {
                .sequence => |items| for (items) |item| {
                    if (item == .text and has(item.text, needle) != null) break true;
                } else false,
                else => has(result.modelText(), needle) != null,
            };
        } else has(post.text, needle) != null,
    };
}

/// Whether `snap` passes the time, script visibility, and text filters of `query`.
pub fn matchesSnapshotExtras(snap: Snapshot, query: HistoryQuery) bool {
    if (query.script_visible and snap.body == .post and !isScriptVisiblePost(snap.body.post)) return false;
    if (!matchesHistoryTime(snap.time, query)) return false;
    if (query.text) |needle| if (!matchesHistoryText(snap, needle)) return false;
    return true;
}

/// Whether `snap` matches all non-slice filters (`kinds`, `tool`, `name`, `time`, `text`, `script_visible`).
pub fn filterAndSliceSnapshots(
    arena: Allocator,
    branch: []const Snapshot,
    query: HistoryQuery,
) Allocator.Error!HistoryPage {
    var filtered: HistorySelection = try .init(arena, query, branch.len);
    for (branch) |snap| {
        const extra_ok = matchesSnapshotExtras(snap, query);
        try filtered.addFiltered(snap.id, switch (snap.body) {
            .user => .user,
            .assistant => |reply| .{ .assistant = reply.calls },
            .tool_call => |call| .{ .tool_call = .{ .call_id = call.call_id, .name = call.name } },
            .tool_result => |result| .{ .tool_result = result.call_id },
            .summary => .summary,
            .post => |post| .{ .post = post.name },
        }, extra_ok);
    }
    const selected = filtered.selected();
    const entries = try arena.alloc(Snapshot, selected.len);
    for (entries, selected) |*entry, index| entry.* = sanitizeHistorySnapshot(branch[index], query.script_visible);
    return .{ .entries = entries, .total = filtered.total() };
}

fn toolResultHasParentCallId(prefix: []const u8) ?bool {
    const call_id_key = "\"call_id\":\"";
    const key_pos = std.mem.find(u8, prefix, call_id_key) orelse return null;
    var i = key_pos + call_id_key.len;
    while (i < prefix.len) : (i += 1) {
        if (prefix[i] == '\\') {
            i += 1;
            continue;
        }
        if (prefix[i] == '"') {
            const after = prefix[i + 1 ..];
            if (std.mem.startsWith(u8, after, ",\"is_error\":")) return false;
            if (std.mem.startsWith(u8, after, ",\"parent_call_id\":")) return true;
            return null;
        }
    }
    return null;
}

const IndexSource = union(enum) {
    open: struct { io: Io, file: Io.File },
    memory: []const u8,

    fn readSlice(
        self: IndexSource,
        scratch: Allocator,
        index: *HistoryIndex,
        offset: u64,
        len: usize,
    ) ![]const u8 {
        switch (self) {
            .memory => |bytes| {
                const start: usize = @intCast(offset);
                if (start > bytes.len or len > bytes.len - start) return error.Invalid;
                index.bytes_read += len;
                return bytes[start .. start + len];
            },
            .open => |handle| {
                const buf = try scratch.alloc(u8, len);
                const got = try handle.file.readPositionalAll(handle.io, buf, offset);
                index.bytes_read += got;
                if (got != len) return error.Invalid;
                return buf;
            },
        }
    }
};

fn indexJournalLine(
    gpa: Allocator,
    scratch: Allocator,
    src: IndexSource,
    index: *HistoryIndex,
    line_start: u64,
    line_len: usize,
    prefix: []const u8,
) !void {
    if (!index.header_checked) {
        const line = if (line_len <= prefix.len)
            prefix[0..line_len]
        else
            try src.readSlice(scratch, index, line_start, line_len);
        const header = try parseLine(Header, scratch, line);
        try checkHeader(header);
        index.header_checked = true;
        return;
    }

    var full_line: ?[]const u8 = if (line_len <= prefix.len) prefix[0..line_len] else null;
    const meta = if (scanPrefixMeta(prefix)) |fast| fast else blk: {
        const line = full_line orelse try src.readSlice(scratch, index, line_start, line_len);
        full_line = line;
        break :blk try scanLineMeta(scratch, line);
    };
    if (meta.id != index.nodes.items.len) return error.Invalid;
    if (meta.parent) |parent| if (parent >= meta.id) return error.Invalid;
    const len_u32 = std.math.cast(u32, line_len) orelse return error.Invalid;

    var snapshot_kind: ?SnapshotKind = null;
    var model_visible = false;
    var shown = true;
    var nested = false;
    var kept: u32 = 0;
    var time: i64 = 0;
    var call_hash: u64 = 0;

    switch (meta.tag) {
        .assistant => {
            snapshot_kind = .assistant;
            model_visible = true;
            time = intField(prefix, "time") orelse blk: {
                const line = full_line orelse try src.readSlice(scratch, index, line_start, line_len);
                full_line = line;
                break :blk (try parseLine(struct { time: i64 = 0 }, scratch, line)).time;
            };
        },
        .tool_call => {
            snapshot_kind = .tool_call;
            model_visible = false;
            nested = true;
            time = intField(prefix, "time") orelse blk: {
                const line = full_line orelse try src.readSlice(scratch, index, line_start, line_len);
                full_line = line;
                break :blk (try parseLine(struct { time: i64 = 0 }, scratch, line)).time;
            };
        },
        .tool_result => {
            const has_parent = toolResultHasParentCallId(prefix) orelse blk: {
                const line = full_line orelse try src.readSlice(scratch, index, line_start, line_len);
                full_line = line;
                const parsed = try parseLine(struct { parent_call_id: ?[]const u8 = null }, scratch, line);
                break :blk parsed.parent_call_id != null;
            };
            snapshot_kind = .tool_result;
            time = intField(prefix, "time") orelse blk: {
                const line = full_line orelse try src.readSlice(scratch, index, line_start, line_len);
                full_line = line;
                break :blk (try parseLine(struct { time: i64 = 0 }, scratch, line)).time;
            };
            if (!has_parent) {
                model_visible = true;
                const call_id = stringField(prefix, "call_id") orelse blk: {
                    const line = full_line orelse try src.readSlice(scratch, index, line_start, line_len);
                    full_line = line;
                    break :blk (try parseLine(struct { call_id: []const u8 }, scratch, line)).call_id;
                };
                call_hash = std.hash.Wyhash.hash(0, call_id);
            } else {
                model_visible = false;
                nested = true;
            }
        },
        .user => {
            const line = full_line orelse try src.readSlice(scratch, index, line_start, line_len);
            full_line = line;
            const parsed = try parseLine(struct {
                from: ?[]const u8 = null,
                text: []const u8 = "",
                time: i64 = 0,
            }, scratch, line);
            time = parsed.time;
            snapshot_kind = if (parsed.from != null) .post else .user;
            model_visible = parsed.from == null or parsed.text.len > 0;
        },
        .compaction => {
            const line = full_line orelse try src.readSlice(scratch, index, line_start, line_len);
            full_line = line;
            const parsed = try parseLine(struct { kept: u32, time: i64 = 0 }, scratch, line);
            time = parsed.time;
            snapshot_kind = .summary;
            model_visible = true;
            kept = parsed.kept;
        },
        .post => {
            const line = full_line orelse try src.readSlice(scratch, index, line_start, line_len);
            full_line = line;
            const parsed = try parseLine(Post, scratch, line);
            time = parsed.time;
            snapshot_kind = .post;
            model_visible = parsed.modelVisible();
            shown = parsed.isShown();
        },
        .event => {
            const line = full_line orelse try src.readSlice(scratch, index, line_start, line_len);
            full_line = line;
            const parsed = try parseLine(struct {
                text: []const u8 = "",
                visible: bool = false,
                time: i64 = 0,
            }, scratch, line);
            time = parsed.time;
            snapshot_kind = .post;
            model_visible = parsed.text.len > 0;
            shown = parsed.visible and parsed.text.len > 0;
        },
        .selection,
        .cwd,
        .title,
        .@"var",
        .transcription_model,
        .usage,
        .display,
        .surface,
        .surface_remove,
        .restart,
        .unknown,
        => {},
    }

    try index.nodes.append(gpa, .{
        .parent = meta.parent,
        .offset = line_start,
        .len = len_u32,
        .time = time,
        .tag = meta.tag,
        .snapshot_kind = snapshot_kind,
        .model_visible = model_visible,
        .shown = shown,
        .nested = nested,
        .kept = kept,
        .call_hash = call_hash,
    });
    if (snapshot_kind == .tool_result and !nested) try indexCallPosition(gpa, scratch, src, index, meta.id);
}

/// Sets the call position of the result `id`, and of the results before it in
/// the same reply, when `id` is not the reply's first result.
fn indexCallPosition(gpa: Allocator, scratch: Allocator, src: IndexSource, index: *HistoryIndex, id: u32) !void {
    const nodes = index.nodes.items;
    var results: std.ArrayList(u32) = .empty;
    try results.append(scratch, id);
    var next = nodes[id].parent;
    const reply = while (next) |above| : (next = nodes[above].parent) {
        switch (nodes[above].snapshot_kind orelse continue) {
            .assistant => break above,
            .tool_result => if (!nodes[above].nested) try results.append(scratch, above),
            .tool_call, .post => {},
            .user, .summary => return,
        }
    } else return;
    if (results.items.len == 1) return;
    if (index.reply != reply) {
        index.reply = null;
        index.call_hashes.clearRetainingCapacity();
        const Head = struct { calls: []const struct { id: []const u8 } = &.{} };
        const line = try src.readSlice(scratch, index, nodes[reply].offset, nodes[reply].len);
        const head = try parseLine(Head, scratch, line);
        try index.call_hashes.ensureTotalCapacity(gpa, head.calls.len);
        for (head.calls) |call| index.call_hashes.appendAssumeCapacity(std.hash.Wyhash.hash(0, call.id));
        index.reply = reply;
    }
    const hashes = index.call_hashes.items;
    for (results.items) |result| {
        const position = std.mem.findScalar(u64, hashes, nodes[result].call_hash) orelse hashes.len;
        nodes[result].call = @intCast(position);
    }
}

fn syncHistoryIndexFromBytes(
    gpa: Allocator,
    index: *HistoryIndex,
    bytes: []const u8,
) !void {
    if (index.source_kind != .memory or bytes.len < index.synced_bytes) {
        index.clear();
        index.source_kind = .memory;
    }
    var scratch_state: std.heap.ArenaAllocator = .init(gpa);
    defer scratch_state.deinit();

    var pos: usize = @intCast(index.synced_bytes);
    const src: IndexSource = .{ .memory = bytes };
    while (std.mem.findScalarPos(u8, bytes, pos, '\n')) |end| {
        const line = bytes[pos..end];
        if (end + 1 == bytes.len and isCrashDamage(line)) break;
        index.bytes_read += (end + 1) - pos;
        _ = scratch_state.reset(.{ .retain_with_limit = 64 * 1024 });
        try indexJournalLine(gpa, scratch_state.allocator(), src, index, pos, line.len, line);
        pos = end + 1;
        index.synced_bytes = pos;
    }
    if (!index.header_checked) return error.Invalid;
}

fn syncHistoryIndexFromFile(
    gpa: Allocator,
    io: Io,
    file: Io.File,
    generation: u32,
    index: *HistoryIndex,
) !void {
    const span = trace.begin("history.index");
    defer span.end();
    const file_size = (try file.stat(io)).size;
    if (index.source_kind != .open or index.generation != generation or file_size < index.synced_bytes) {
        index.clear();
        index.source_kind = .open;
        index.generation = generation;
    }
    if (file_size == index.synced_bytes) {
        if (!index.header_checked) return error.Invalid;
        return;
    }

    const chunk_bytes = 64 * 1024;
    const chunk = try gpa.alloc(u8, chunk_bytes);
    defer gpa.free(chunk);

    var scratch_state: std.heap.ArenaAllocator = .init(gpa);
    defer scratch_state.deinit();

    var cursor: u64 = index.synced_bytes;
    var line_start: u64 = cursor;
    var prefix_buf: [256]u8 = undefined;
    var prefix_len: usize = 0;
    var line_has_nul = false;
    const src: IndexSource = .{ .open = .{ .io = io, .file = file } };

    while (cursor < file_size) {
        const remaining = file_size - cursor;
        const want: usize = @intCast(@min(remaining, chunk_bytes));
        const got = try file.readPositionalAll(io, chunk[0..want], cursor);
        if (got == 0) break;
        index.bytes_read += got;

        var in_chunk: usize = 0;
        while (in_chunk < got) {
            const rest = chunk[in_chunk..got];
            const nl = std.mem.findScalar(u8, rest, '\n');
            const seg_len = nl orelse rest.len;
            const seg = rest[0..seg_len];
            if (!line_has_nul and std.mem.findScalar(u8, seg, 0) != null) {
                line_has_nul = true;
            }
            if (prefix_len < prefix_buf.len) {
                const take = @min(prefix_buf.len - prefix_len, seg.len);
                @memcpy(prefix_buf[prefix_len..][0..take], seg[0..take]);
                prefix_len += take;
            }
            if (nl) |nl_pos| {
                const line_end = cursor + in_chunk + nl_pos;
                const next_offset = line_end + 1;
                if (next_offset == file_size and line_has_nul) {
                    if (!index.header_checked) return error.Invalid;
                    return;
                }
                const line_len: usize = @intCast(line_end - line_start);
                _ = scratch_state.reset(.{ .retain_with_limit = 64 * 1024 });
                try indexJournalLine(
                    gpa,
                    scratch_state.allocator(),
                    src,
                    index,
                    line_start,
                    line_len,
                    prefix_buf[0..prefix_len],
                );
                index.synced_bytes = next_offset;
                line_start = next_offset;
                prefix_len = 0;
                line_has_nul = false;
                in_chunk += nl_pos + 1;
            } else {
                in_chunk = got;
            }
        }
        cursor += got;
    }
    if (!index.header_checked) return error.Invalid;
}

fn parseSnapshotLine(
    scratch: Allocator,
    arena: Allocator,
    line: []const u8,
    tag: std.meta.Tag(Record),
    source: ?ArtifactSource,
) ParseError!?Snapshot {
    switch (tag) {
        .post => {
            const post = try parseLine(Post, scratch, line);
            const snap: Snapshot = .{ .id = post.id, .time = post.time, .body = .{ .post = .{
                .name = post.name,
                .text = post.text,
                .result = post.result,
                .data = post.data,
                .origin = post.origin,
                .from = post.from,
                .visibility = post.visibility,
            } } };
            return try dupeSnapshot(arena, snap);
        },
        .event => {
            const event = try parseLine(Event, scratch, line);
            const post = eventPost(event);
            const snap: Snapshot = .{ .id = post.id, .time = post.time, .body = .{ .post = .{
                .name = post.name,
                .text = post.text,
                .result = post.result,
                .data = post.data,
                .origin = post.origin,
                .from = post.from,
                .visibility = post.visibility,
            } } };
            return try dupeSnapshot(arena, snap);
        },
        .user => {
            const record = try parseLine(User, scratch, line);
            const item = (try recordToMessage(scratch, .{ .user = record }, source)) orelse return null;
            const snap: Snapshot = .{
                .id = item.id,
                .time = item.time,
                .body = try Snapshot.fromMessage(scratch, item.message),
            };
            return try dupeSnapshot(arena, snap);
        },
        .assistant => {
            const raw = try parseLine(HistoryAssistant, scratch, line);
            const record = try raw.toAssistant(scratch);
            const item = (try recordToMessage(scratch, .{ .assistant = record }, source)) orelse return null;
            const snap: Snapshot = .{
                .id = item.id,
                .time = item.time,
                .body = try Snapshot.fromMessage(scratch, item.message),
            };
            return try dupeSnapshot(arena, snap);
        },
        .tool_call => {
            const raw = try parseLine(HistoryToolCall, scratch, line);
            const snap: Snapshot = .{
                .id = raw.id,
                .time = raw.time,
                .body = .{ .tool_call = .{
                    .call_id = raw.call_id,
                    .parent_call_id = raw.parent_call_id orelse "",
                    .name = raw.name,
                    .args_json = raw.args,
                } },
            };
            return try dupeSnapshot(arena, snap);
        },
        .tool_result => {
            const raw = try HistoryToolResult.parse(scratch, line);
            const model = try projectToolResultForModel(scratch, source, &raw);
            const images = try arena.alloc(Snapshot.Image, model.images.len);
            var made: usize = 0;
            errdefer {
                for (images[0..made]) |image| arena.free(image.media_type);
                arena.free(images);
            }
            for (images, model.images) |*dst, src| {
                dst.* = .{
                    .media_type = try arena.dupe(u8, src.media_type),
                    .bytes = std.base64.standard.Decoder.calcSizeForSlice(src.data) catch src.data.len,
                };
                made += 1;
            }
            return .{
                .id = raw.id,
                .time = raw.time,
                .body = .{ .tool_result = .{
                    .call_id = try arena.dupe(u8, raw.call_id),
                    .parent_call_id = if (raw.parent_call_id) |p| try arena.dupe(u8, p) else null,
                    .is_error = raw.is_error,
                    .text = try arena.dupe(u8, model.text),
                    .details = try arena.dupe(u8, raw.detailsText()),
                    .result = if (try hydrateResult(scratch, source, &raw)) |value|
                        try value.dupe(arena)
                    else
                        null,
                    .images = images,
                } },
            };
        },
        .compaction => {
            const r = try parseLine(Compaction, scratch, line);
            return .{ .id = r.id, .time = r.time, .body = .{ .summary = try arena.dupe(u8, r.summary) } };
        },
        else => return null,
    }
}

/// The ids of the entries on the branch, before the filters of `query`.
fn indexedBranch(scratch: Allocator, nodes: []const HistoryIndex.IndexedNode, query: HistoryQuery) ![]const u32 {
    var next: ?u32 = if (query.at) |target|
        (if (target < nodes.len) target else null)
    else if (nodes.len == 0)
        null
    else
        @intCast(nodes.len - 1);
    var path: std.ArrayList(u32) = .empty;
    while (next) |id| : (next = nodes[id].parent) {
        if (nodes[id].snapshot_kind != null) try path.append(scratch, id);
    }
    std.mem.reverse(u32, path.items);
    try orderIndexedResults(scratch, nodes, path.items);
    if (!query.context) return path.items;

    var visible: std.ArrayList(u32) = .empty;
    for (path.items) |id| {
        const node = nodes[id];
        if (node.tag == .compaction) {
            if (node.kept > visible.items.len) return error.Invalid;
            const dropped = visible.items.len - node.kept;
            try visible.replaceRange(scratch, 0, dropped, &.{id});
        } else if (node.model_visible) {
            try visible.append(scratch, id);
        }
    }
    return visible.items;
}

/// Puts the results of each reply in `path` in the order of its calls. Entries
/// of other kinds keep their places.
fn orderIndexedResults(scratch: Allocator, nodes: []const HistoryIndex.IndexedNode, path: []u32) !void {
    const Results = struct {
        nodes: []const HistoryIndex.IndexedNode,
        path: []u32,
        places: []const usize,

        const Self = @This();

        pub fn lessThan(self: Self, a: usize, b: usize) bool {
            return self.nodes[self.path[self.places[a]]].call < self.nodes[self.path[self.places[b]]].call;
        }

        pub fn swap(self: Self, a: usize, b: usize) void {
            std.mem.swap(u32, &self.path[self.places[a]], &self.path[self.places[b]]);
        }
    };
    var places: std.ArrayList(usize) = .empty;
    for (path, 0..) |id, place| switch (nodes[id].snapshot_kind orelse continue) {
        .tool_result => if (!nodes[id].nested) try places.append(scratch, place),
        .assistant => {
            std.sort.insertionContext(0, places.items.len, Results{
                .nodes = nodes,
                .path = path,
                .places = places.items,
            });
            places.clearRetainingCapacity();
        },
        else => {},
    };
    std.sort.insertionContext(0, places.items.len, Results{ .nodes = nodes, .path = path, .places = places.items });
}

/// The fields that `query` filters on. Reads the record only when the index
/// does not hold a field that the query needs.
fn indexedFields(
    scratch: Allocator,
    src: IndexSource,
    index: *HistoryIndex,
    node: *const HistoryIndex.IndexedNode,
    kind: SnapshotKind,
    query: HistoryQuery,
) !HistorySelection.Fields {
    switch (kind) {
        .user => return .user,
        .summary => return .summary,
        .assistant => {
            if (query.tool == null) return .{ .assistant = &.{} };
            const Head = struct { calls: []const struct { id: []const u8, name: []const u8 } = &.{} };
            const line = try src.readSlice(scratch, index, node.offset, node.len);
            const head = try parseLine(Head, scratch, line);
            const calls = try scratch.alloc(provider.ToolCall, head.calls.len);
            for (calls, head.calls) |*call, stored| call.* = .{
                .id = stored.id,
                .name = stored.name,
                .args_json = "",
            };
            return .{ .assistant = calls };
        },
        .tool_call => {
            if (query.tool == null) return .{ .tool_call = .{ .call_id = "", .name = "" } };
            const line = try src.readSlice(scratch, index, node.offset, node.len);
            const head = try parseLine(struct { call_id: []const u8, name: []const u8 }, scratch, line);
            return .{ .tool_call = .{ .call_id = head.call_id, .name = head.name } };
        },
        .tool_result => {
            if (query.tool == null) return .{ .tool_result = "" };
            const line = try src.readSlice(scratch, index, node.offset, node.len);
            if (stringField(line, "call_id")) |call_id| return .{ .tool_result = call_id };
            const head = try parseLine(struct { call_id: []const u8 }, scratch, line);
            return .{ .tool_result = head.call_id };
        },
        .post => {
            if (query.name == null or node.tag == .user) return .{ .post = "" };
            const line = try src.readSlice(scratch, index, node.offset, node.len);
            return .{ .post = (try parsePost(scratch, node.tag, line)).name };
        },
    }
}

fn queryIndexedSnapshots(
    gpa: Allocator,
    arena: Allocator,
    src: IndexSource,
    index: *HistoryIndex,
    query: HistoryQuery,
    source: ?ArtifactSource,
) !HistoryPage {
    const nodes = index.nodes.items;
    var scratch_state: std.heap.ArenaAllocator = .init(gpa);
    defer scratch_state.deinit();
    const scratch = scratch_state.allocator();
    var line_state: std.heap.ArenaAllocator = .init(gpa);
    defer line_state.deinit();
    const line_scratch = line_state.allocator();

    const branch = try indexedBranch(scratch, nodes, query);
    const has_text = if (query.text) |needle| needle.len > 0 else false;
    const escaped_text: []const u8 = if (has_text) blk: {
        var out: Io.Writer.Allocating = .init(scratch);
        std.json.Stringify.encodeJsonStringChars(query.text orelse "", .{}, &out.writer) catch
            return error.OutOfMemory;
        break :blk out.written();
    } else "";
    const reads_records = query.tool != null or query.name != null or has_text;
    var filtered: HistorySelection = try .init(scratch, query, branch.len);
    for (branch) |id| {
        const node = &nodes[id];
        const kind = node.snapshot_kind orelse unreachable;
        if (reads_records) _ = line_state.reset(.{ .retain_with_limit = 64 * 1024 });
        const time_ok = matchesHistoryTime(node.time, query);
        const visible_ok = !(query.script_visible and kind == .post and !node.model_visible);
        const fields = try indexedFields(line_scratch, src, index, node, kind, query);
        var extra_ok = time_ok and visible_ok;
        if (extra_ok and has_text and filtered.isMatch(fields)) {
            const needle = query.text orelse "";
            const line = try src.readSlice(line_scratch, index, node.offset, node.len);
            const skip_prefilter = kind == .tool_result or
                ((kind == .assistant or kind == .tool_call) and std.mem.findScalar(u8, needle, '.') != null);
            const raw_hit = skip_prefilter or
                session_dirs.findIgnoreCase(line, needle) != null or
                session_dirs.findIgnoreCase(line, escaped_text) != null;
            if (!raw_hit) {
                extra_ok = false;
            } else {
                const snap = try parseSnapshotLine(line_scratch, line_scratch, line, node.tag, source);
                extra_ok = if (snap) |parsed| matchesSnapshotExtras(parsed, query) else false;
            }
        }
        try filtered.addFiltered(id, fields, extra_ok);
    }

    const selected = filtered.selected();
    var entries: std.ArrayList(Snapshot) = try .initCapacity(arena, selected.len);
    for (selected) |position| {
        const node = nodes[filtered.ids.items[position]];
        _ = line_state.reset(.{ .retain_with_limit = 64 * 1024 });
        const line = try src.readSlice(line_scratch, index, node.offset, node.len);
        const parsed = try parseSnapshotLine(line_scratch, arena, line, node.tag, source) orelse continue;
        entries.appendAssumeCapacity(sanitizeHistorySnapshot(parsed, query.script_visible));
    }
    return .{ .entries = entries.items, .total = filtered.total() };
}

pub fn branchEntriesWithArtifacts(
    arena: Allocator,
    text: []const u8,
    at: ?u32,
    context: bool,
    source: ?ArtifactSource,
) ParseError![]const Entry {
    const file = try readLines(false, arena, text, null, at);
    var entries: std.ArrayList(Entry) = .empty;
    for (try inCallOrder(arena, file.path)) |record| {
        if (try recordToMessage(arena, record, source)) |item| {
            try entries.append(arena, .{
                .id = item.id,
                .time = item.time,
                .is_error = item.is_error,
                .details = item.details,
                .message = item.message,
            });
        } else if (record == .compaction) {
            const r = record.compaction;
            const summary: Entry = .{ .id = r.id, .time = r.time, .message = .{ .summary = r.summary } };
            if (!context) {
                try entries.append(arena, summary);
                continue;
            }
            if (r.kept > entries.items.len) return error.Invalid;
            const dropped = entries.items.len - r.kept;
            try entries.replaceRange(arena, 0, dropped, &.{summary});
        }
    }
    return entries.items;
}

const HistoryAssistant = struct {
    id: u32,
    parent: ?u32,
    time: i64 = 0,
    model: []const u8 = "",
    text: []const u8 = "",
    thinking: []const u8 = "",
    calls: []const Call = &.{},
    state: ?provider.State = null,

    const Call = struct {
        id: []const u8,
        name: []const u8,
        args: []const u8,
    };

    fn toAssistant(self: HistoryAssistant, arena: Allocator) Allocator.Error!Assistant {
        const calls = try arena.alloc(Assistant.Call, self.calls.len);
        for (calls, self.calls) |*dst, src| dst.* = .{ .id = src.id, .name = src.name, .args = src.args };
        return .{
            .id = self.id,
            .parent = self.parent,
            .time = self.time,
            .model = self.model,
            .text = self.text,
            .thinking = self.thinking,
            .calls = calls,
            .state = self.state,
        };
    }
};

const HistoryToolCall = struct {
    id: u32,
    parent: ?u32,
    time: i64 = 0,
    call_id: []const u8,
    parent_call_id: ?[]const u8 = null,
    name: []const u8,
    args: []const u8 = "",

    fn toToolCall(self: HistoryToolCall) ToolCall {
        return .{
            .id = self.id,
            .parent = self.parent,
            .time = self.time,
            .call_id = self.call_id,
            .parent_call_id = self.parent_call_id,
            .name = self.name,
            .args = self.args,
        };
    }
};

/// The fields of a tool result that history reads.
const HistoryToolResult = struct {
    id: u32,
    parent: ?u32,
    time: i64 = 0,
    call_id: []const u8,
    parent_call_id: ?[]const u8 = null,
    is_error: bool = false,
    parts: ?content.Body = null,
    artifacts: []const ToolResult.PartArtifact = &.{},
    content: ToolResult.StoredContent = .{},
    job: ?u32 = null,
    presentation: ?shared_results.Presentation.Setting = null,
    details: shared_results.Result.Details = .{},
    yielded: ?shared_results.ResultContent = null,
    content_artifacts: []const ToolResult.ContentArtifact = &.{},

    fn parse(arena: Allocator, line: []const u8) ParseError!ToolResult {
        const self = try parseLine(HistoryToolResult, arena, line);
        const shared = self.content.present;
        return .{
            .id = self.id,
            .parent = self.parent,
            .time = self.time,
            .call_id = self.call_id,
            .parent_call_id = self.parent_call_id,
            .is_error = self.is_error,
            .parts = if (shared) &.{} else self.parts orelse return error.Invalid,
            .artifacts = self.artifacts,
            .details = if (shared) .{} else self.details.json orelse .{},
            .result = if (shared) .{
                .content = self.content.value,
                .details = self.details.json,
                .job = self.job,
                .presentation = self.presentation,
            } else null,
            .yielded = self.yielded,
            .content_artifacts = self.content_artifacts,
        };
    }
};

const HistoryStub = struct {
    id: u32,
    parent: ?u32,
};

/// The fields of a message record that a load needs even when a later
/// compaction drops the message.
const HistoryHead = struct {
    id: u32,
    parent: ?u32,
    time: i64 = 0,
    parent_call_id: ?[]const u8 = null,

    fn parse(arena: Allocator, line: []const u8) ParseError!HistoryHead {
        var object: std.ArrayList(u8) = .empty;
        var fields: JsonFields = try .init(line);
        while (try fields.next()) |field| {
            if (std.meta.stringToEnum(std.meta.FieldEnum(HistoryHead), field.name) == null) continue;
            try object.append(arena, if (object.items.len == 0) '{' else ',');
            try object.appendSlice(arena, field.source);
        }
        if (object.items.len == 0) return error.Invalid;
        try object.append(arena, '}');
        return parseLine(HistoryHead, arena, object.items);
    }
};

/// The session text that a load reads again for the messages it keeps.
const Lines = union(enum) {
    text: []const u8,
    file: struct { io: Io, file: Io.File },

    const Span = struct { offset: u64, len: usize };

    fn read(self: Lines, arena: Allocator, span: Span) (ParseError || error{ReadFailed})![]const u8 {
        switch (self) {
            .text => |text| return text[@intCast(span.offset)..][0..span.len],
            .file => |source| {
                const line = try arena.alloc(u8, span.len);
                const len = source.file.readPositionalAll(source.io, line, span.offset) catch return error.ReadFailed;
                return if (len == line.len) line else error.ReadFailed;
            },
        }
    }
};

/// The message records of a history that are not parsed yet, by record id.
const UnparsedMessages = struct {
    spans: std.array_hash_map.Auto(u32, Lines.Span) = .empty,

    fn deinit(self: *UnparsedMessages, gpa: Allocator) void {
        self.spans.deinit(gpa);
        self.* = undefined;
    }

    /// Appends `placeholder` to `history` for the record at `span`.
    fn append(
        self: *UnparsedMessages,
        gpa: Allocator,
        history: *History,
        id: u32,
        span: Lines.Span,
        placeholder: Message,
    ) Allocator.Error!void {
        try history.ensureUnusedCapacity(gpa, 1);
        try self.spans.putNoClobber(gpa, id, span);
        history.appendAssumeCapacity(.{ .id = id, .message = placeholder });
    }

    /// Replaces each placeholder in `history` with the message of its record.
    fn parseInto(
        self: *const UnparsedMessages,
        gpa: Allocator,
        history: *History,
        lines: Lines,
        source: ?ArtifactSource,
        damage: ?*Damage,
    ) (ParseError || error{ReadFailed})!void {
        var arena_state: std.heap.ArenaAllocator = .init(gpa);
        defer arena_state.deinit();
        for (
            history.items(.id),
            history.items(.message),
            history.items(.time),
            history.items(.is_error),
            history.items(.details),
        ) |id, *message, *time, *is_error, *details| {
            const span = self.spans.get(id) orelse continue;
            defer _ = arena_state.reset(.retain_capacity);
            errdefer if (damage) |found| {
                found.line = lineOf(id);
            };
            const arena = arena_state.allocator();
            const parsed = try parseMessage(gpa, arena, source, message.*, try lines.read(arena, span));
            message.* = parsed.message;
            time.* = parsed.time;
            is_error.* = parsed.is_error;
            details.* = parsed.details;
        }
    }

    const Parsed = struct {
        message: Message,
        time: i64 = 0,
        is_error: bool = false,
        details: []const u8 = "",
    };

    fn parseMessage(
        gpa: Allocator,
        arena: Allocator,
        source: ?ArtifactSource,
        placeholder: Message,
        line: []const u8,
    ) ParseError!Parsed {
        switch (placeholder) {
            .assistant => {
                const raw = try parseLine(HistoryAssistant, arena, line);
                const calls = try arena.alloc(provider.ToolCall, raw.calls.len);
                for (calls, raw.calls) |*dst, src| dst.* = .{ .id = src.id, .name = src.name, .args_json = src.args };
                return .{
                    .time = raw.time,
                    .message = try deep.dupe(gpa, Message{ .assistant = .{
                        .text = raw.text,
                        .thinking = raw.thinking,
                        .tool_calls = calls,
                        .state = raw.state,
                    } }),
                };
            },
            .tool_result => {
                const raw = try HistoryToolResult.parse(arena, line);
                const model = try projectToolResultForModel(arena, source, &raw);
                const details = if (raw.detailsText().len > 0) try gpa.dupe(u8, raw.detailsText()) else "";
                errdefer if (details.len > 0) gpa.free(details);
                return .{
                    .time = raw.time,
                    .is_error = raw.is_error,
                    .details = details,
                    .message = try deep.dupe(gpa, Message{ .tool_result = .{
                        .call_id = raw.call_id,
                        .text = model.text,
                        .images = model.images,
                        .image_offsets = model.image_offsets,
                    } }),
                };
            },
            else => unreachable,
        }
    }
};

fn readLines(
    comptime include_views: bool,
    arena: Allocator,
    text: []const u8,
    damage: ?*Damage,
    at: ?u32,
) ParseError!File {
    var line_number: usize = 0;
    errdefer if (damage) |found| {
        found.line = line_number;
    };
    var nodes: std.ArrayList(Node) = .empty;
    var header: ?Header = null;
    var valid_len: usize = 0;
    while (std.mem.findScalarPos(u8, text, valid_len, '\n')) |end| {
        const line = text[valid_len..end];
        if (end + 1 == text.len and isCrashDamage(line)) break;
        valid_len = end + 1;
        line_number += 1;
        if (header == null) {
            header = try parseLine(Header, arena, line);
            try checkHeader(header.?);
            continue;
        }
        const kind = try kindOf(arena, line);
        const tag = recordTag(kind);
        const node: Node = switch (tag) {
            .assistant => if (!include_views) blk: {
                const raw = try parseLine(HistoryAssistant, arena, line);
                if (raw.id != nodes.items.len) return error.Invalid;
                if (raw.parent) |parent| if (parent >= raw.id) return error.Invalid;
                break :blk .{ .parent = raw.parent, .record = .{ .assistant = try raw.toAssistant(arena) } };
            } else blk: {
                const record = try parseLine(Assistant, arena, line);
                if (record.id != nodes.items.len) return error.Invalid;
                if (record.parent) |parent| if (parent >= record.id) return error.Invalid;
                break :blk .{ .parent = record.parent, .record = .{ .assistant = record } };
            },
            .tool_result => if (!include_views) blk: {
                const raw = try HistoryToolResult.parse(arena, line);
                if (raw.id != nodes.items.len) return error.Invalid;
                if (raw.parent) |parent| if (parent >= raw.id) return error.Invalid;
                break :blk .{ .parent = raw.parent, .record = .{ .tool_result = raw } };
            } else blk: {
                const record = try parseLine(ToolResult, arena, line);
                if (record.id != nodes.items.len) return error.Invalid;
                if (record.parent) |parent| if (parent >= record.id) return error.Invalid;
                break :blk .{ .parent = record.parent, .record = .{ .tool_result = record } };
            },
            .tool_call => if (!include_views) blk: {
                const raw = try parseLine(HistoryToolCall, arena, line);
                if (raw.id != nodes.items.len) return error.Invalid;
                if (raw.parent) |parent| if (parent >= raw.id) return error.Invalid;
                break :blk .{ .parent = raw.parent, .record = .{ .tool_call = raw.toToolCall() } };
            } else blk: {
                const record = try parseLine(ToolCall, arena, line);
                if (record.id != nodes.items.len) return error.Invalid;
                if (record.parent) |parent| if (parent >= record.id) return error.Invalid;
                break :blk .{ .parent = record.parent, .record = .{ .tool_call = record } };
            },
            .display => if (!include_views) blk: {
                const raw = try parseLine(HistoryStub, arena, line);
                if (raw.id != nodes.items.len) return error.Invalid;
                if (raw.parent) |parent| if (parent >= raw.id) return error.Invalid;
                break :blk .{ .parent = raw.parent, .record = .{ .display = .{
                    .id = raw.id,
                    .parent = raw.parent,
                    .time = 0,
                } } };
            } else blk: {
                const record = try parseLine(Display, arena, line);
                if (record.id != nodes.items.len) return error.Invalid;
                if (record.parent) |parent| if (parent >= record.id) return error.Invalid;
                break :blk .{ .parent = record.parent, .record = .{ .display = record } };
            },
            .unknown => blk: {
                const raw = try parseLine(Unknown, arena, line);
                if (raw.id != nodes.items.len) return error.Invalid;
                if (raw.parent) |parent| if (parent >= raw.id) return error.Invalid;
                break :blk .{ .parent = raw.parent, .record = .{ .unknown = raw } };
            },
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

    var used: meter.Used = .{};
    var last_request: ?Usage = null;
    for (nodes.items) |node| switch (node.record) {
        .usage => |record| {
            try meter.addUsed(arena, &used, record.model, tokens(record));
            last_request = record;
        },
        else => {},
    };

    var path: std.ArrayList(Record) = .empty;
    var next: ?u32 = if (at) |target|
        (if (target < nodes.items.len) target else null)
    else if (nodes.items.len == 0)
        null
    else
        @intCast(nodes.items.len - 1);
    while (next) |index| : (next = nodes.items[index].parent) {
        try path.append(arena, nodes.items[index].record);
    }
    std.mem.reverse(Record, path.items);

    return .{
        .id = head.id,
        .header_cwd = head.cwd,
        .meta = .{
            .parent = head.parent,
            .agent = head.agent,
            .title = head.title,
            .depth = head.depth,
            .call = head.call,
            .limits = head.limits,
            .hidden = head.hidden,
        },
        .path = path.items,
        .used = used,
        .last_request = last_request,
        .leaf = if (nodes.items.len == 0) null else @intCast(nodes.items.len - 1),
        .valid_len = valid_len,
    };
}

pub fn checkHeader(header: Header) ParseError!void {
    if (!std.mem.eql(u8, header.type, "session")) {
        return error.Invalid;
    }
    if (header.version < first_version or header.version > version) {
        return error.UnsupportedVersion;
    }
}

/// The line of a record in its file.
fn lineOf(id: u32) usize {
    return @as(usize, id) + 2;
}

/// Checks that each result at the end of the conversation answers a different
/// call of the reply before it.
fn checkLastResults(arena: Allocator, path: []const Record, damage: ?*Damage) ParseError!void {
    var calls: []const Assistant.Call = &.{};
    var first = path.len;
    while (first > 0) : (first -= 1) switch (path[first - 1]) {
        .tool_call,
        .tool_result,
        .display,
        .surface,
        .surface_remove,
        .usage,
        .selection,
        .cwd,
        .title,
        .@"var",
        .transcription_model,
        .post,
        .restart,
        .unknown,
        => {},
        .assistant => |record| {
            calls = record.calls;
            break;
        },
        else => break,
    };
    var answered: std.ArrayList([]const u8) = .empty;
    for (path[first..]) |record| if (record == .tool_result and record.tool_result.parent_call_id == null) {
        const result = record.tool_result;
        if (!awaitsResult(calls, answered.items, result.call_id)) {
            if (damage) |found| found.line = lineOf(result.id);
            return error.Invalid;
        }
        try answered.append(arena, result.call_id);
    };
}

/// Whether `calls` has a call `id` that none of the results in `answered` answers.
fn awaitsResult(calls: anytype, answered: []const []const u8, id: []const u8) bool {
    var open_calls: usize = 0;
    for (calls) |call| open_calls += @intFromBool(std.mem.eql(u8, call.id, id));
    for (answered) |other| open_calls -|= @intFromBool(std.mem.eql(u8, other, id));
    return open_calls > 0;
}

/// The position of the call `id` in `calls`, or their count when it is not there.
fn callPosition(calls: anytype, id: []const u8) usize {
    for (calls, 0..) |call, position| if (std.mem.eql(u8, call.id, id)) return position;
    return calls.len;
}

/// A copy of `path` with the results of each reply in the order of its calls.
/// Records of other kinds keep their places.
fn inCallOrder(arena: Allocator, path: []const Record) Allocator.Error![]const Record {
    const Results = struct {
        records: []Record,
        places: []const usize,
        calls: []const Assistant.Call,

        const Self = @This();

        pub fn lessThan(self: Self, a: usize, b: usize) bool {
            return self.position(a) < self.position(b);
        }

        pub fn swap(self: Self, a: usize, b: usize) void {
            std.mem.swap(Record, &self.records[self.places[a]], &self.records[self.places[b]]);
        }

        fn position(self: Self, index: usize) usize {
            return callPosition(self.calls, self.records[self.places[index]].tool_result.call_id);
        }
    };
    const records = try arena.dupe(Record, path);
    var places: std.ArrayList(usize) = .empty;
    var calls: []const Assistant.Call = &.{};
    for (path, 0..) |record, place| switch (record) {
        .tool_result => |result| if (result.parent_call_id == null) try places.append(arena, place),
        .assistant => |reply| {
            const results: Results = .{ .records = records, .places = places.items, .calls = calls };
            std.sort.insertionContext(0, places.items.len, results);
            places.clearRetainingCapacity();
            calls = reply.calls;
        },
        else => {},
    };
    const results: Results = .{ .records = records, .places = places.items, .calls = calls };
    std.sort.insertionContext(0, places.items.len, results);
    return records;
}

/// Puts the results of each reply in `snapshots` in the order of its calls.
/// Entries of other kinds keep their places.
pub fn orderSnapshots(scratch: Allocator, snapshots: []Snapshot) Allocator.Error!void {
    const Results = struct {
        snapshots: []Snapshot,
        places: []const usize,
        calls: []const provider.ToolCall,

        const Self = @This();

        pub fn lessThan(self: Self, a: usize, b: usize) bool {
            return self.position(a) < self.position(b);
        }

        pub fn swap(self: Self, a: usize, b: usize) void {
            std.mem.swap(Snapshot, &self.snapshots[self.places[a]], &self.snapshots[self.places[b]]);
        }

        fn position(self: Self, index: usize) usize {
            return callPosition(self.calls, self.snapshots[self.places[index]].body.tool_result.call_id);
        }
    };
    var places: std.ArrayList(usize) = .empty;
    defer places.deinit(scratch);
    var calls: []const provider.ToolCall = &.{};
    for (snapshots, 0..) |snap, place| switch (snap.body) {
        .tool_result => |result| if (result.parent_call_id == null) try places.append(scratch, place),
        .assistant => |reply| {
            const results: Results = .{ .snapshots = snapshots, .places = places.items, .calls = calls };
            std.sort.insertionContext(0, places.items.len, results);
            places.clearRetainingCapacity();
            calls = reply.calls;
        },
        else => {},
    };
    const results: Results = .{ .snapshots = snapshots, .places = places.items, .calls = calls };
    std.sort.insertionContext(0, places.items.len, results);
}

/// Puts the results of each reply in `history` in the order of its calls.
fn orderResults(history: *History) void {
    const Results = struct {
        messages: []Message,
        ids: []u32,
        times: []i64,
        errors: []bool,
        details: [][]const u8,
        calls: []const provider.ToolCall,

        const Self = @This();

        pub fn lessThan(self: Self, a: usize, b: usize) bool {
            return callPosition(self.calls, self.messages[a].tool_result.call_id) <
                callPosition(self.calls, self.messages[b].tool_result.call_id);
        }

        pub fn swap(self: Self, a: usize, b: usize) void {
            std.mem.swap(Message, &self.messages[a], &self.messages[b]);
            std.mem.swap(u32, &self.ids[a], &self.ids[b]);
            std.mem.swap(i64, &self.times[a], &self.times[b]);
            std.mem.swap(bool, &self.errors[a], &self.errors[b]);
            std.mem.swap([]const u8, &self.details[a], &self.details[b]);
        }
    };
    const messages = history.items(.message);
    const ids = history.items(.id);
    const times = history.items(.time);
    const errors = history.items(.is_error);
    const details = history.items(.details);
    for (messages, 1..) |message, start| {
        if (message != .assistant) continue;
        var end = start;
        while (end < messages.len and messages[end] == .tool_result) end += 1;
        std.sort.insertionContext(0, end - start, Results{
            .messages = messages[start..end],
            .ids = ids[start..end],
            .times = times[start..end],
            .errors = errors[start..end],
            .details = details[start..end],
            .calls = message.assistant.tool_calls,
        });
    }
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
    return parseLines(gpa, text, null, false);
}

fn parseLines(gpa: Allocator, text: []const u8, damage: ?*Damage, load_meta: bool) ParseError!Loaded {
    var reader: Io.Reader = .fixed(text);
    const lines: Lines = .{ .text = text };
    const result = parseLinearReader(gpa, &reader, lines, damage, load_meta, null) catch |err| switch (err) {
        error.Branched => return parseBranched(gpa, text, damage, load_meta, null),
        error.ReadFailed => unreachable,
        error.Invalid, error.UnsupportedVersion, error.OutOfMemory => |parse_err| return parse_err,
    };
    return result.loaded;
}

const LinearResult = struct {
    loaded: Loaded,
    truncated: bool,
};

const NextLine = union(enum) {
    line: []const u8,
    eof_clean,
    eof_truncated,
};

fn readCompleteLine(
    reader: *Io.Reader,
    scratch: *Io.Writer.Allocating,
) (error{ReadFailed} || Allocator.Error)!NextLine {
    if (reader.takeDelimiterInclusive('\n')) |with_nl| {
        const line = with_nl[0 .. with_nl.len - 1];
        if (!isCrashDamage(line)) return .{ .line = line };
        scratch.clearRetainingCapacity();
        scratch.writer.writeAll(line) catch return error.OutOfMemory;
        return damagedLine(reader, scratch.written());
    } else |err| switch (err) {
        error.EndOfStream => return if (reader.bufferedLen() > 0) .eof_truncated else .eof_clean,
        error.StreamTooLong => {
            scratch.clearRetainingCapacity();
            _ = reader.streamDelimiter(&scratch.writer, '\n') catch |stream_err| switch (stream_err) {
                error.EndOfStream => return .eof_truncated,
                error.WriteFailed => return error.OutOfMemory,
                error.ReadFailed => return error.ReadFailed,
            };
            reader.toss(1);
            return damagedLine(reader, scratch.written());
        },
        error.ReadFailed => return error.ReadFailed,
    }
}

/// Whether a line holds a NUL byte. JSON never does, so such a line was not
/// written whole: a power loss left blocks of zeros in it.
fn isCrashDamage(line: []const u8) bool {
    return std.mem.findScalar(u8, line, 0) != null;
}

/// A damaged line at the end of the file is a record that a power loss cut,
/// so it ends the file like a truncated line. Earlier lines were synced.
fn damagedLine(reader: *Io.Reader, line: []const u8) error{ReadFailed}!NextLine {
    if (!isCrashDamage(line)) return .{ .line = line };
    _ = reader.peekByte() catch |err| switch (err) {
        error.EndOfStream => return .eof_truncated,
        error.ReadFailed => return error.ReadFailed,
    };
    return .{ .line = line };
}

fn replaceOwned(gpa: Allocator, slot: *?[]u8, value: []const u8) Allocator.Error!void {
    if (slot.*) |prev| {
        if (std.mem.eql(u8, prev, value)) return;
        const copy = try gpa.dupe(u8, value);
        gpa.free(prev);
        slot.* = copy;
        return;
    }
    slot.* = try gpa.dupe(u8, value);
}

fn checkLinearOrder(node_count: u32, id: u32, parent: ?u32) (ParseError || error{Branched})!void {
    if (id != node_count) return error.Invalid;
    if (parent) |p| if (p >= id) return error.Invalid;
    if (node_count == 0) {
        if (parent != null) return error.Branched;
    } else if (parent != node_count - 1) {
        return error.Branched;
    }
}

fn parseLinearReader(
    gpa: Allocator,
    reader: *Io.Reader,
    lines: Lines,
    damage: ?*Damage,
    load_meta: bool,
    source: ?ArtifactSource,
) (ParseError || error{ ReadFailed, Branched })!LinearResult {
    var line_scratch: Io.Writer.Allocating = .init(gpa);
    defer line_scratch.deinit();
    var line_arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer line_arena_state.deinit();

    var header_id: ?[]u8 = null;
    errdefer if (header_id) |id| gpa.free(id);
    var header_cwd: []u8 = &.{};
    errdefer if (header_cwd.len > 0) gpa.free(header_cwd);
    var meta: AgentMeta = .{};
    errdefer deep.deinit(gpa, meta);

    var history: History = .empty;
    errdefer deinitHistory(gpa, &history);
    var unparsed: UnparsedMessages = .{};
    defer unparsed.deinit(gpa);
    var chosen_model: ?[]u8 = null;
    errdefer if (chosen_model) |m| gpa.free(m);
    var chosen_level: protocol.Level = .off;
    var moved_cwd: ?[]u8 = null;
    errdefer if (moved_cwd) |c| gpa.free(c);
    var renamed_title: ?[]u8 = null;
    errdefer if (renamed_title) |t| gpa.free(t);
    var transcription_model: ?[]u8 = null;
    errdefer if (transcription_model) |name| gpa.free(name);
    var var_maps: ScopedVars = .initFill(.empty);
    defer deinitScopedVars(gpa, &var_maps);
    var used: meter.Used = .{};
    errdefer meter.freeUsed(gpa, &used);
    var last_request_model: ?[]u8 = null;
    errdefer if (last_request_model) |m| gpa.free(m);
    var last_request_usage: provider.Usage = .{};
    var last_time_ms: i64 = 0;
    var resume_turn = false;
    var has_nested = false;
    var restart_id: ?u64 = null;
    var restart_jobs: []const Restart.Job = &.{};
    errdefer deep.deinit(gpa, restart_jobs);
    var loaded_surfaces: std.ArrayList(LoadedSurface) = .empty;
    errdefer deinitLoadedSurfaces(gpa, &loaded_surfaces);
    var posts: std.ArrayList(Post) = .empty;
    errdefer {
        for (posts.items) |post| freePost(gpa, post);
        posts.deinit(gpa);
    }

    var trailing_assistant: ?usize = null;
    var trailing_start: usize = 0;

    var line_number: usize = 0;
    var node_count: u32 = 0;
    var valid_len: usize = 0;
    var truncated = false;

    while (true) {
        const next = try readCompleteLine(reader, &line_scratch);
        const line = switch (next) {
            .line => |l| l,
            .eof_clean => break,
            .eof_truncated => {
                truncated = true;
                break;
            },
        };
        const span: Lines.Span = .{ .offset = valid_len, .len = line.len };
        valid_len += line.len + 1;
        line_number += 1;
        defer _ = line_arena_state.reset(.retain_capacity);
        const arena = line_arena_state.allocator();

        if (header_id == null) {
            const head = parseLine(Header, arena, line) catch |err| {
                if (damage) |found| found.line = line_number;
                return err;
            };
            checkHeader(head) catch |err| {
                if (damage) |found| found.line = line_number;
                return err;
            };
            header_id = try gpa.dupe(u8, head.id);
            last_time_ms = @max(last_time_ms, head.time);
            if (load_meta and head.cwd.len > 0) header_cwd = try gpa.dupe(u8, head.cwd);
            if (load_meta) {
                meta = try deep.dupe(gpa, AgentMeta{
                    .parent = head.parent,
                    .agent = head.agent,
                    .title = head.title,
                    .depth = head.depth,
                    .call = head.call,
                    .limits = head.limits,
                    .hidden = head.hidden,
                });
            }
            continue;
        }

        const kind = kindOf(arena, line) catch |err| {
            if (damage) |found| found.line = line_number;
            return err;
        };
        const tag = recordTag(kind);

        switch (tag) {
            .user => {
                const record = parseLine(User, arena, line) catch |err| {
                    if (damage) |found| found.line = line_number;
                    return err;
                };
                checkLinearOrder(node_count, record.id, record.parent) catch |err| {
                    if (err != error.Branched) if (damage) |found| {
                        found.line = line_number;
                    };
                    return err;
                };
                const user_msg = try userMessage(arena, source, record);
                try appendOwned(gpa, &history, record.id, record.time, false, "", user_msg);
                last_time_ms = @max(last_time_ms, record.time);
                resume_turn = false;
                restart_id = null;
                deep.deinit(gpa, restart_jobs);
                restart_jobs = &.{};
                trailing_assistant = null;
                trailing_start = history.len;
            },
            .assistant => {
                const head = HistoryHead.parse(arena, line) catch |err| {
                    if (damage) |found| found.line = line_number;
                    return err;
                };
                checkLinearOrder(node_count, head.id, head.parent) catch |err| {
                    if (err != error.Branched) if (damage) |found| {
                        found.line = line_number;
                    };
                    return err;
                };
                const placeholder: Message = .{ .assistant = .{ .text = "", .tool_calls = &.{} } };
                try unparsed.append(gpa, &history, head.id, span, placeholder);
                last_time_ms = @max(last_time_ms, head.time);
                resume_turn = false;
                restart_id = null;
                deep.deinit(gpa, restart_jobs);
                restart_jobs = &.{};
                trailing_assistant = history.len - 1;
                trailing_start = history.len;
            },
            .tool_result => {
                const head = HistoryHead.parse(arena, line) catch |err| {
                    if (damage) |found| found.line = line_number;
                    return err;
                };
                checkLinearOrder(node_count, head.id, head.parent) catch |err| {
                    if (err != error.Branched) if (damage) |found| {
                        found.line = line_number;
                    };
                    return err;
                };
                if (head.parent_call_id == null) {
                    const placeholder: Message = .{ .tool_result = .{ .call_id = "", .text = "" } };
                    try unparsed.append(gpa, &history, head.id, span, placeholder);
                    last_time_ms = @max(last_time_ms, head.time);
                    resume_turn = false;
                    restart_id = null;
                    deep.deinit(gpa, restart_jobs);
                    restart_jobs = &.{};
                } else {
                    has_nested = true;
                }
            },
            .tool_call => {
                has_nested = true;
                const raw = parseLine(HistoryStub, arena, line) catch |err| {
                    if (damage) |found| found.line = line_number;
                    return err;
                };
                checkLinearOrder(node_count, raw.id, raw.parent) catch |err| {
                    if (err != error.Branched) if (damage) |found| {
                        found.line = line_number;
                    };
                    return err;
                };
            },
            .display, .unknown => {
                const raw = parseLine(HistoryStub, arena, line) catch |err| {
                    if (damage) |found| found.line = line_number;
                    return err;
                };
                checkLinearOrder(node_count, raw.id, raw.parent) catch |err| {
                    if (err != error.Branched) if (damage) |found| {
                        found.line = line_number;
                    };
                    return err;
                };
            },
            .surface => {
                const record = parseLine(Surface, arena, line) catch |err| {
                    if (damage) |found| found.line = line_number;
                    return err;
                };
                checkLinearOrder(node_count, record.id, record.parent) catch |err| {
                    if (err != error.Branched) if (damage) |found| {
                        found.line = line_number;
                    };
                    return err;
                };
                try upsertLoadedSurface(gpa, &loaded_surfaces, record);
                last_time_ms = @max(last_time_ms, record.time);
            },
            .surface_remove => {
                const record = parseLine(SurfaceRemove, arena, line) catch |err| {
                    if (damage) |found| found.line = line_number;
                    return err;
                };
                checkLinearOrder(node_count, record.id, record.parent) catch |err| {
                    if (err != error.Branched) if (damage) |found| {
                        found.line = line_number;
                    };
                    return err;
                };
                removeLoadedSurface(gpa, &loaded_surfaces, record.surface);
                last_time_ms = @max(last_time_ms, record.time);
            },
            .compaction => {
                const record = parseLine(Compaction, arena, line) catch |err| {
                    if (damage) |found| found.line = line_number;
                    return err;
                };
                checkLinearOrder(node_count, record.id, record.parent) catch |err| {
                    if (err != error.Branched) if (damage) |found| {
                        found.line = line_number;
                    };
                    return err;
                };
                try compact(gpa, &history, record);
                resume_turn = false;
                restart_id = null;
                deep.deinit(gpa, restart_jobs);
                restart_jobs = &.{};
                trailing_assistant = null;
                trailing_start = history.len;
            },
            .selection => {
                const record = parseLine(Selection, arena, line) catch |err| {
                    if (damage) |found| found.line = line_number;
                    return err;
                };
                checkLinearOrder(node_count, record.id, record.parent) catch |err| {
                    if (err != error.Branched) if (damage) |found| {
                        found.line = line_number;
                    };
                    return err;
                };
                try replaceOwned(gpa, &chosen_model, record.model);
                chosen_level = record.level;
            },
            .usage => {
                const record = parseLine(Usage, arena, line) catch |err| {
                    if (damage) |found| found.line = line_number;
                    return err;
                };
                checkLinearOrder(node_count, record.id, record.parent) catch |err| {
                    if (err != error.Branched) if (damage) |found| {
                        found.line = line_number;
                    };
                    return err;
                };
                const tok = tokens(record);
                try meter.addUsed(gpa, &used, record.model, tok);
                try replaceOwned(gpa, &last_request_model, record.model);
                last_request_usage = tok;
            },
            .cwd => {
                const record = parseLine(Cwd, arena, line) catch |err| {
                    if (damage) |found| found.line = line_number;
                    return err;
                };
                checkLinearOrder(node_count, record.id, record.parent) catch |err| {
                    if (err != error.Branched) if (damage) |found| {
                        found.line = line_number;
                    };
                    return err;
                };
                try replaceOwned(gpa, &moved_cwd, record.cwd);
            },
            .title => {
                const record = parseLine(Title, arena, line) catch |err| {
                    if (damage) |found| found.line = line_number;
                    return err;
                };
                checkLinearOrder(node_count, record.id, record.parent) catch |err| {
                    if (err != error.Branched) if (damage) |found| {
                        found.line = line_number;
                    };
                    return err;
                };
                try replaceOwned(gpa, &renamed_title, record.title);
            },
            .transcription_model => {
                const record = parseLine(TranscriptionModel, arena, line) catch |err| {
                    if (damage) |found| found.line = line_number;
                    return err;
                };
                checkLinearOrder(node_count, record.id, record.parent) catch |err| {
                    if (err != error.Branched) if (damage) |found| {
                        found.line = line_number;
                    };
                    return err;
                };
                try replaceOwned(gpa, &transcription_model, record.model);
            },
            .@"var" => {
                const record = parseLine(Var, arena, line) catch |err| {
                    if (damage) |found| found.line = line_number;
                    return err;
                };
                checkLinearOrder(node_count, record.id, record.parent) catch |err| {
                    if (err != error.Branched) if (damage) |found| {
                        found.line = line_number;
                    };
                    return err;
                };
                try putVarEntry(gpa, var_maps.getPtr(record.scope), record.name, record.value.text);
            },
            .post, .event => {
                const record = parsePost(arena, tag, line) catch |err| {
                    if (damage) |found| found.line = line_number;
                    return err;
                };
                checkLinearOrder(node_count, record.id, record.parent) catch |err| {
                    if (err != error.Branched) if (damage) |found| {
                        found.line = line_number;
                    };
                    return err;
                };
                try posts.ensureUnusedCapacity(gpa, 1);
                posts.appendAssumeCapacity(try dupePost(gpa, record));
                last_time_ms = @max(last_time_ms, record.time);
                if (record.visibility != .user and record.text.len > 0) {
                    const message: Message = .{ .post = .{
                        .name = record.name,
                        .from = record.from,
                        .text = record.text,
                    } };
                    try appendOwned(gpa, &history, record.id, record.time, false, "", message);
                    resume_turn = false;
                    restart_id = null;
                    deep.deinit(gpa, restart_jobs);
                    restart_jobs = &.{};
                    trailing_assistant = null;
                    trailing_start = history.len;
                }
            },
            .restart => {
                const record = parseLine(Restart, arena, line) catch |err| {
                    if (damage) |found| found.line = line_number;
                    return err;
                };
                checkLinearOrder(node_count, record.id, record.parent) catch |err| {
                    if (err != error.Branched) if (damage) |found| {
                        found.line = line_number;
                    };
                    return err;
                };
                resume_turn = record.@"resume";
                restart_id = record.restart_id;
                const jobs = try deep.dupe(gpa, record.jobs);
                deep.deinit(gpa, restart_jobs);
                restart_jobs = jobs;
            },
        }
        node_count += 1;
    }

    const id = header_id orelse {
        if (damage) |found| found.line = line_number + 1;
        return error.Invalid;
    };
    try unparsed.parseInto(gpa, &history, lines, source, damage);
    const messages = history.items(.message);
    const calls: []const provider.ToolCall = if (trailing_assistant) |index|
        messages[index].assistant.tool_calls
    else
        &.{};
    var answered: std.ArrayList([]const u8) = .empty;
    defer answered.deinit(gpa);
    for (messages[trailing_start..], history.items(.id)[trailing_start..]) |message, result_id| {
        const call_id = message.tool_result.call_id;
        if (!awaitsResult(calls, answered.items, call_id)) {
            if (damage) |found| found.line = lineOf(result_id);
            return error.Invalid;
        }
        try answered.append(gpa, call_id);
    }

    const complete = history.len;
    const leaf: ?u32 = if (node_count == 0) null else node_count - 1;
    const next_id: u32 = node_count;
    try addMissingResults(gpa, &history, next_id);
    const added = history.len - complete;
    orderResults(&history);

    const vars_json = try serializeVarMap(gpa, var_maps.getPtrConst(.session));
    errdefer if (vars_json.len > 0) gpa.free(vars_json);
    const agent_vars_json = try serializeVarMap(gpa, var_maps.getPtrConst(.agent));
    errdefer if (agent_vars_json.len > 0) gpa.free(agent_vars_json);
    const surfaces_slice = try loaded_surfaces.toOwnedSlice(gpa);
    errdefer freeLoadedSurfaces(gpa, surfaces_slice);
    const posts_slice = try posts.toOwnedSlice(gpa);

    return .{
        .loaded = .{
            .last_request = if (last_request_model) |m| .{ .model = m, .usage = last_request_usage } else null,
            .id = id,
            .header_cwd = header_cwd,
            .meta = meta,
            .history = history.toOwnedSlice(),
            .added = added,
            .selection = if (chosen_model) |m| .{ .model = m, .level = chosen_level } else null,
            .cwd = moved_cwd,
            .title = renamed_title,
            .transcription_model = transcription_model,
            .vars = vars_json,
            .agent_vars = agent_vars_json,
            .surfaces = surfaces_slice,
            .posts = posts_slice,
            .used = used,
            .leaf = leaf,
            .last_time_ms = last_time_ms,
            .has_nested = has_nested,
            .resume_turn = resume_turn,
            .restart_id = restart_id,
            .restart_jobs = restart_jobs,
            .valid_len = valid_len,
        },
        .truncated = truncated,
    };
}

fn parseBranched(
    gpa: Allocator,
    text: []const u8,
    damage: ?*Damage,
    load_meta: bool,
    source: ?ArtifactSource,
) ParseError!Loaded {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const file = try readLines(false, arena, text, damage, null);
    try checkLastResults(arena, file.path, damage);

    var history: History = .empty;
    errdefer deinitHistory(gpa, &history);
    var chosen: ?Selection = null;
    var moved: ?Cwd = null;
    var renamed: ?Title = null;
    var transcription: ?TranscriptionModel = null;
    var var_maps: ScopedVars = .initFill(.empty);
    defer deinitScopedVars(arena, &var_maps);
    var loaded_surfaces: std.ArrayList(LoadedSurface) = .empty;
    errdefer deinitLoadedSurfaces(gpa, &loaded_surfaces);
    var posts: std.ArrayList(Post) = .empty;
    errdefer {
        for (posts.items) |post| freePost(gpa, post);
        posts.deinit(gpa);
    }
    var resume_turn = false;
    var has_nested = false;
    var restart_id: ?u64 = null;
    var jobs_view: []const Restart.Job = &.{};
    var last_time_ms: i64 = 0;
    for (file.path) |entry| {
        const entry_time: i64 = switch (entry) {
            .user => |r| r.time,
            .assistant => |r| r.time,
            .tool_result => |r| r.time,
            .compaction => |r| r.time,
            .event => |r| r.time,
            .selection => |r| r.time,
            .cwd => |r| r.time,
            .title => |r| r.time,
            .@"var" => |r| r.time,
            .transcription_model => |r| r.time,
            .post => |r| r.time,
            .restart => |r| r.time,
            .usage => |r| r.time,
            .surface => |r| r.time,
            .surface_remove => |r| r.time,
            .tool_call, .display, .unknown => 0,
        };
        last_time_ms = @max(last_time_ms, entry_time);
        switch (entry) {
            .post => |record| {
                try posts.ensureUnusedCapacity(gpa, 1);
                posts.appendAssumeCapacity(try dupePost(gpa, record));
            },
            .event => |record| {
                try posts.ensureUnusedCapacity(gpa, 1);
                posts.appendAssumeCapacity(try dupePost(gpa, eventPost(record)));
            },
            else => {},
        }
        if (entry == .tool_call or (entry == .tool_result and entry.tool_result.parent_call_id != null)) {
            has_nested = true;
        }
        if (try recordToMessage(arena, entry, source)) |item| {
            try appendOwned(gpa, &history, item.id, item.time, item.is_error, item.details, item.message);
            resume_turn = false;
            restart_id = null;
            jobs_view = &.{};
        } else switch (entry) {
            .compaction => |record| {
                try compact(gpa, &history, record);
                resume_turn = false;
                restart_id = null;
                jobs_view = &.{};
            },
            .selection => |record| chosen = record,
            .cwd => |record| moved = record,
            .title => |record| renamed = record,
            .transcription_model => |record| transcription = record,
            .@"var" => |record| {
                try putVarEntry(arena, var_maps.getPtr(record.scope), record.name, record.value.text);
            },
            .surface => |record| try upsertLoadedSurface(gpa, &loaded_surfaces, record),
            .surface_remove => |record| removeLoadedSurface(gpa, &loaded_surfaces, record.surface),
            .restart => |record| {
                resume_turn = record.@"resume";
                restart_id = record.restart_id;
                jobs_view = record.jobs;
            },
            else => {},
        }
    }

    const complete = history.len;
    const next_id: u32 = if (file.leaf) |leaf| leaf + 1 else 0;
    try addMissingResults(gpa, &history, next_id);
    const added = history.len - complete;
    orderResults(&history);

    const id = try gpa.dupe(u8, file.id);
    errdefer gpa.free(id);
    const model = if (chosen) |selected| try gpa.dupe(u8, selected.model) else null;
    errdefer if (model) |name| gpa.free(name);
    const cwd = if (moved) |record| try gpa.dupe(u8, record.cwd) else null;
    errdefer if (cwd) |path| gpa.free(path);
    const title = if (renamed) |record| try gpa.dupe(u8, record.title) else null;
    errdefer if (title) |t| gpa.free(t);
    const transcription_model = if (transcription) |record| try gpa.dupe(u8, record.model) else null;
    errdefer if (transcription_model) |name| gpa.free(name);
    const vars_json = try serializeVarMap(gpa, var_maps.getPtrConst(.session));
    errdefer if (vars_json.len > 0) gpa.free(vars_json);
    const agent_vars_json = try serializeVarMap(gpa, var_maps.getPtrConst(.agent));
    errdefer if (agent_vars_json.len > 0) gpa.free(agent_vars_json);
    var used = try meter.cloneUsed(gpa, file.used);
    errdefer meter.freeUsed(gpa, &used);
    const last_request: ?Request = if (file.last_request) |last|
        .{ .model = try gpa.dupe(u8, last.model), .usage = tokens(last) }
    else
        null;
    errdefer if (last_request) |last| gpa.free(last.model);
    const header_cwd: []const u8 = if (load_meta and file.header_cwd.len > 0)
        try gpa.dupe(u8, file.header_cwd)
    else
        "";
    errdefer if (header_cwd.len > 0) gpa.free(header_cwd);
    const meta: AgentMeta = if (load_meta) try deep.dupe(gpa, file.meta) else .{};
    errdefer deep.deinit(gpa, meta);
    const restart_jobs = try deep.dupe(gpa, jobs_view);
    errdefer deep.deinit(gpa, restart_jobs);
    const surfaces_slice = try loaded_surfaces.toOwnedSlice(gpa);
    errdefer freeLoadedSurfaces(gpa, surfaces_slice);
    const posts_slice = try posts.toOwnedSlice(gpa);
    return .{
        .last_request = last_request,
        .id = id,
        .header_cwd = header_cwd,
        .meta = meta,
        .history = history.toOwnedSlice(),
        .added = added,
        .selection = if (chosen) |selected| .{ .model = model.?, .level = selected.level } else null,
        .cwd = cwd,
        .title = title,
        .transcription_model = transcription_model,
        .vars = vars_json,
        .agent_vars = agent_vars_json,
        .surfaces = surfaces_slice,
        .posts = posts_slice,
        .used = used,
        .leaf = file.leaf,
        .last_time_ms = last_time_ms,
        .has_nested = has_nested,
        .resume_turn = resume_turn,
        .restart_id = restart_id,
        .restart_jobs = restart_jobs,
        .valid_len = file.valid_len,
    };
}

fn kindOf(arena: Allocator, line: []const u8) ParseError![]const u8 {
    return recordType(line) orelse (try parseLine(struct { type: []const u8 }, arena, line)).type;
}

pub fn parseLine(comptime T: type, arena: Allocator, line: []const u8) ParseError!T {
    return std.json.parseFromSliceLeaky(T, arena, line, .{ .ignore_unknown_fields = true }) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => error.Invalid,
    };
}

/// Appends a copy of `message` with `id` and metadata that `gpa` owns.
fn appendOwned(
    gpa: Allocator,
    history: *History,
    id: u32,
    time: i64,
    is_error: bool,
    details: []const u8,
    message: Message,
) Allocator.Error!void {
    try history.ensureUnusedCapacity(gpa, 1);
    const details_copy = if (details.len > 0) try gpa.dupe(u8, details) else "";
    errdefer if (details_copy.len > 0) gpa.free(details_copy);
    history.appendAssumeCapacity(.{
        .id = id,
        .time = time,
        .is_error = is_error,
        .details = details_copy,
        .message = try deep.dupe(gpa, message),
    });
}

/// Puts the summary of `record` in the place of all but the last messages of `history`.
fn compact(gpa: Allocator, history: *History, record: Compaction) ParseError!void {
    if (record.kept > history.len) return error.Invalid;
    const summary = try gpa.dupe(u8, record.summary);
    errdefer gpa.free(summary);
    try compactHistory(gpa, history, history.len - record.kept, .{
        .id = record.id,
        .time = record.time,
        .message = .{ .summary = summary },
    });
}

/// A request with a call that has no result fails. When the conversation ends
/// with calls and not all of their results, adds a result for the other calls.
fn addMissingResults(gpa: Allocator, history: *History, start_id: u32) Allocator.Error!void {
    const messages = history.items(.message);
    var last = messages.len;
    while (last > 0 and messages[last - 1] == .tool_result) last -= 1;
    if (last == 0 or messages[last - 1] != .assistant) {
        return;
    }
    const calls = messages[last - 1].assistant.tool_calls;
    const results = messages.len - last;
    if (results >= calls.len) {
        return;
    }
    var answered: std.ArrayList([]const u8) = try .initCapacity(gpa, results);
    defer answered.deinit(gpa);
    for (messages[last..]) |message| answered.appendAssumeCapacity(message.tool_result.call_id);
    var next_id = start_id;
    for (calls, 1..) |call, count| {
        if (!awaitsResult(calls[0..count], answered.items, call.id)) continue;
        try appendOwned(gpa, history, next_id, 0, false, "", .{
            .tool_result = .{ .call_id = call.id, .text = result_unknown },
        });
        next_id += 1;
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

pub const Error = error{WriteFailed};

/// Makes a journal that keeps its records in memory and writes no
/// file.
pub fn createMemory(self: *Journal, gpa: Allocator, io: Io, cwd: []const u8) Error!void {
    self.* = .{
        .io = io,
        .next_id = 0,
        .leaf = null,
        .last_transcript_id = null,
        .storage = .init(.{ .memory = .{ .writer = .init(gpa), .header_len = 0 } }),
    };
    errdefer self.close();
    try self.write(Header{ .type = "session", .version = first_version, .id = "", .cwd = cwd, .time = self.now() });
    const guard = self.storage.lock(self.io);
    defer guard.unlock(self.io);
    guard.value.memory.header_len = guard.value.memory.writer.written().len;
}

pub fn clear(self: *Journal) void {
    const guard = self.storage.lock(self.io);
    defer guard.unlock(self.io);
    const mem = switch (guard.value.*) {
        .memory => |*m| m,
        else => return,
    };
    var fresh: Io.Writer.Allocating = .init(mem.writer.allocator);
    if (fresh.writer.writeAll(mem.writer.written()[0..mem.header_len])) {
        mem.writer.deinit();
        mem.writer = fresh;
    } else |_| {
        fresh.deinit();
        mem.writer.shrinkRetainingCapacity(mem.header_len);
    }
    self.next_id = 0;
    self.next_id_atomic.store(0, .release);
    self.leaf = null;
    self.last_transcript_id = null;
}

/// Makes the file of a new session with this id in `dir`. Do not move
/// the journal after this.
pub fn create(self: *Journal, io: Io, dir: Io.Dir, id: []const u8, cwd: []const u8) !void {
    var name_buffer: [id_len + extension.len]u8 = undefined;
    const name = try fileName(&name_buffer, id);
    const file = try dir.createFile(
        io,
        name,
        .{
            .exclusive = true,
            .read = true,
            .lock = .exclusive,
            .lock_nonblocking = true,
            .permissions = private_file,
        },
    );
    errdefer {
        file.close(io);
        dir.deleteFile(io, name) catch {};
        self.storage = .init(.closed);
    }
    self.begin(io, file, 0, null);
    try self.write(Header{ .type = "session", .version = first_version, .id = id, .cwd = cwd, .time = self.now() });
    try syncParents(io, dir, name);
}

/// Starts a new session with this id in `dir` without creating its file yet.
/// The file is created on disk when the first record is appended. `dir` must
/// remain open until the journal is closed or materialized. Do not move the
/// journal after this.
pub fn createDeferred(self: *Journal, gpa: Allocator, io: Io, dir: Io.Dir, id: []const u8, cwd: []const u8) !void {
    var name_buffer: [id_len + extension.len]u8 = undefined;
    _ = try fileName(&name_buffer, id);
    const owned_cwd = try gpa.dupe(u8, cwd);
    var id_copy: [id_len]u8 = undefined;
    @memcpy(&id_copy, id);
    self.* = .{
        .io = io,
        .next_id = 0,
        .leaf = null,
        .last_transcript_id = null,
        .storage = .init(.{ .pending = .{
            .gpa = gpa,
            .dir = dir,
            .id = id_copy,
            .cwd = owned_cwd,
            .time = Io.Timestamp.now(io, .real).toMilliseconds(),
        } }),
    };
}

const create_agent_tw = tripwire.Module(enum {
    write_header,
}, Error);

/// Makes the file of a child agent's turn in `dir`, the directory of the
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
    meta: AgentMeta,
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
        .{
            .exclusive = true,
            .read = true,
            .lock = .exclusive,
            .lock_nonblocking = true,
            .permissions = private_file,
        },
    );
    errdefer {
        file.close(io);
        dir.deleteFile(io, path.items) catch {};
        self.storage = .init(.closed);
    }
    self.begin(io, file, 0, null);
    try create_agent_tw.check(.write_header);
    try self.write(Header{
        .type = "session",
        .version = first_version,
        .id = id,
        .cwd = cwd,
        .time = self.now(),
        .parent = meta.parent,
        .agent = meta.agent,
        .title = meta.title,
        .depth = meta.depth,
        .call = meta.call,
        .limits = meta.limits,
        .hidden = meta.hidden,
    });
    try syncParents(io, dir, path.items);
}

/// Opens an existing child agent journal `<session id>/agents/<agent_id>.jsonl`
/// for appending follow-up steps. Do not move the open journal.
pub fn openAgent(
    self: *Journal,
    gpa: Allocator,
    io: Io,
    dir: Io.Dir,
    session_id: []const u8,
    agent_id: u32,
    damage: ?*Damage,
) !Loaded {
    var name_buffer: [id_len + extension.len]u8 = undefined;
    const session = (try fileName(&name_buffer, session_id))[0..id_len];
    const max_agent_id = comptime std.fmt.count("{d}", .{std.math.maxInt(u32)});
    var path_buffer: [id_len + "/agents/".len + max_agent_id + extension.len]u8 = undefined;
    const path = std.mem.print(&path_buffer, "{s}/agents/{d}" ++ extension, .{ session, agent_id }) catch unreachable;
    for (0..2) |attempt| {
        try inflateFile(gpa, io, dir, path);
        return self.openPath(gpa, io, dir, path, session, damage, true) catch |err| {
            if (attempt == 0 and err == error.FileNotFound) continue;
            return err;
        };
    }
    return error.FileNotFound;
}

fn parseAgentFileName(name: []const u8) ?u32 {
    const stem = if (std.mem.endsWith(u8, name, extension))
        name[0 .. name.len - extension.len]
    else if (std.mem.endsWith(u8, name, compressed_extension))
        name[0 .. name.len - compressed_extension.len]
    else
        return null;
    const number = std.fmt.parseInt(u32, stem, 10) catch return null;
    return if (number == 0) null else number;
}

fn parseAgentParentLine(arena: Allocator, raw: []const u8) !?[]const u8 {
    const line = if (raw.len > 0 and raw[raw.len - 1] == '\n') raw[0 .. raw.len - 1] else raw;
    const header = try parseLine(Header, arena, line);
    try checkHeader(header);
    return if (header.parent) |p| try arena.dupe(u8, p) else null;
}

/// Reads the parent agent id from a child agent's journal header without
/// parsing the rest of the file. Returns `error.WouldBlock` while the child
/// agent still holds its exclusive lock.
pub fn readAgentParent(
    arena: Allocator,
    io: Io,
    dir: Io.Dir,
    session_id: []const u8,
    agent_id: u32,
) !?[]const u8 {
    var name_buffer: [id_len + extension.len]u8 = undefined;
    const session = (try fileName(&name_buffer, session_id))[0..id_len];
    const max_agent_id = comptime std.fmt.count("{d}", .{std.math.maxInt(u32)});
    var path_buffer: [id_len + "/agents/".len + max_agent_id + compressed_extension.len]u8 = undefined;
    const path = std.mem.print(&path_buffer, "{s}/agents/{d}" ++ extension, .{ session, agent_id }) catch unreachable;
    const plain: ?Io.File = dir.openFile(
        io,
        path,
        .{ .lock = .shared, .lock_nonblocking = true },
    ) catch |err| switch (err) {
        error.FileNotFound => null,
        else => return err,
    };
    if (plain) |file| {
        defer file.close(io);
        var buffer: [4096]u8 = undefined;
        var reader = file.reader(io, &buffer);
        const raw = reader.interface.takeDelimiterInclusive('\n') catch return error.InvalidHeader;
        return parseAgentParentLine(arena, raw);
    }
    const gz_path = std.mem.print(
        &path_buffer,
        "{s}/agents/{d}" ++ compressed_extension,
        .{ session, agent_id },
    ) catch unreachable;
    const gz_file = try dir.openFile(io, gz_path, .{ .lock = .shared, .lock_nonblocking = true });
    defer gz_file.close(io);
    var read_buffer: [4096]u8 = undefined;
    var file_reader = gz_file.reader(io, &read_buffer);
    const window = try arena.alloc(u8, std.compress.flate.max_window_len);
    var decompress: std.compress.flate.Decompress = .init(&file_reader.interface, .gzip, window);
    var line_out: Io.Writer.Allocating = .init(arena);
    _ = decompress.reader.streamDelimiterLimit(&line_out.writer, '\n', .limited(64 * 1024)) catch
        return error.InvalidHeader;
    if (decompress.reader.seek == decompress.reader.end) return error.InvalidHeader;
    return parseAgentParentLine(arena, line_out.written());
}

/// An open session file.
pub const Saved = struct {
    file: Io.File,
    form: Form,

    pub const Form = enum { plain, gzip };
};

/// Opens the file of agent `number` for reading, where 0 is the root. The
/// caller closes it. Null when the agent has no file. Safe while another task
/// compresses or decompresses the file.
pub fn openSaved(io: Io, dir: Io.Dir, session_id: []const u8, number: u32) !?Saved {
    var name_buffer: [id_len + extension.len]u8 = undefined;
    const name = fileName(&name_buffer, session_id) catch return null;
    var path_buffer: [id_len + 40]u8 = undefined;
    const path = if (number == 0)
        std.mem.print(&path_buffer, "{s}.gz", .{name}) catch unreachable
    else
        std.mem.print(&path_buffer, "{s}/agents/{d}{s}", .{
            name[0..id_len],
            number,
            compressed_extension,
        }) catch unreachable;
    const plain = path[0 .. path.len - ".gz".len];
    for ([_]Saved.Form{ .plain, .gzip, .plain }) |form| {
        const file = dir.openFile(io, if (form == .plain) plain else path, .{}) catch |err| switch (err) {
            error.FileNotFound => continue,
            else => return err,
        };
        return .{ .file = file, .form = form };
    }
    return null;
}

/// Returns sorted child agent numbers saved in `<session_id>/agents/`.
pub fn agentNumbers(gpa: Allocator, io: Io, dir: Io.Dir, session_id: []const u8) Allocator.Error![]u32 {
    var name_buffer: [id_len + extension.len]u8 = undefined;
    const session = (fileName(&name_buffer, session_id) catch return &.{})[0..id_len];
    var path_buffer: [id_len + "/agents".len]u8 = undefined;
    const path = std.mem.print(&path_buffer, "{s}/agents", .{session}) catch return &.{};
    var sub = dir.openDir(io, path, .{ .iterate = true }) catch return &.{};
    defer sub.close(io);
    var numbers: std.ArrayList(u32) = .empty;
    errdefer numbers.deinit(gpa);
    var iter = sub.iterate();
    while (iter.next(io) catch null) |entry| {
        if (entry.kind != .file) continue;
        const number = parseAgentFileName(entry.name) orelse continue;
        try numbers.append(gpa, number);
    }
    std.sort.heap(u32, numbers.items, {}, std.sort.asc(u32));
    var unique: usize = 0;
    for (numbers.items) |n| {
        if (unique > 0 and numbers.items[unique - 1] == n) continue;
        numbers.items[unique] = n;
        unique += 1;
    }
    numbers.shrinkRetainingCapacity(unique);
    return numbers.toOwnedSlice(gpa);
}

const last_number_name = "last";

/// Saves `number` as an agent number that the session used, for an agent
/// without a journal. Replaces the number that was saved before.
pub fn saveAgentNumber(io: Io, dir: Io.Dir, session_id: []const u8, number: u32) !void {
    var name_buffer: [id_len + extension.len]u8 = undefined;
    const session = (try fileName(&name_buffer, session_id))[0..id_len];
    var path_buffer: [id_len + "/agents/".len + last_number_name.len]u8 = undefined;
    const path = try std.mem.print(&path_buffer, "{s}/agents/{s}", .{ session, last_number_name });
    var file = try dir.createFileAtomic(io, path, .{
        .permissions = private_file,
        .make_path = true,
        .replace = true,
    });
    defer file.deinit(io);
    var text_buffer: [16]u8 = undefined;
    const text = std.mem.print(&text_buffer, "{d}", .{number}) catch unreachable;
    try file.file.writeStreamingAll(io, text);
    try file.replace(io);
}

fn savedAgentNumber(io: Io, agents_dir: Io.Dir) u32 {
    var buffer: [16]u8 = undefined;
    const text = agents_dir.readFile(io, last_number_name, &buffer) catch return 0;
    return std.fmt.parseInt(u32, text, 10) catch 0;
}

/// Returns the highest agent number that the session used, or 0 when it has
/// had no child agents.
pub fn maxAgentNumber(io: Io, dir: Io.Dir, session_id: []const u8) u32 {
    var name_buffer: [id_len + extension.len]u8 = undefined;
    const session = (fileName(&name_buffer, session_id) catch return 0)[0..id_len];
    var path_buffer: [id_len + "/agents".len]u8 = undefined;
    const path = std.mem.print(&path_buffer, "{s}/agents", .{session}) catch return 0;
    var sub = dir.openDir(io, path, .{ .iterate = true }) catch return 0;
    defer sub.close(io);
    var highest = savedAgentNumber(io, sub);
    var iter = sub.iterate();
    while (iter.next(io) catch null) |entry| {
        if (entry.kind != .file) continue;
        const number = parseAgentFileName(entry.name) orelse continue;
        if (number > highest) highest = number;
    }
    return highest;
}

/// Highest numeric artifact id stored under `<session_id>/artifacts/` (matching `a<N>.*`).
pub fn maxArtifactNumber(io: Io, dir: Io.Dir, session_id: []const u8) u32 {
    var name_buffer: [id_len + extension.len]u8 = undefined;
    const session = (fileName(&name_buffer, session_id) catch return 0)[0..id_len];
    var path_buffer: [id_len + "/artifacts".len]u8 = undefined;
    const path = std.mem.print(&path_buffer, "{s}/artifacts", .{session}) catch return 0;
    var sub = dir.openDir(io, path, .{ .iterate = true }) catch return 0;
    defer sub.close(io);
    var highest: u32 = 0;
    var iter = sub.iterate();
    while (iter.next(io) catch null) |entry| {
        if (entry.kind != .file) continue;
        if (entry.name.len < 2 or entry.name[0] != 'a') continue;
        const dot = std.mem.findScalar(u8, entry.name, '.') orelse entry.name.len;
        const number = std.fmt.parseInt(u32, entry.name[1..dot], 10) catch continue;
        if (number > highest) highest = number;
    }
    return highest;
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
    // Retry once if a concurrent compressSession finished between inflate and openPath.
    for (0..2) |attempt| {
        try inflateFile(gpa, io, dir, name);
        const loaded = self.openPath(gpa, io, dir, name, name[0..id_len], damage, false) catch |err| {
            if (attempt == 0 and err == error.FileNotFound) continue;
            return err;
        };
        errdefer {
            loaded.deinit(gpa);
            self.close();
        }
        // Inflate child agents and spilled outputs while holding the root session lock.
        try inflateCompanionDirs(gpa, io, dir, name[0..id_len]);
        return loaded;
    }
    return error.FileNotFound;
}

/// Deletes files under `<id>/artifacts/` that are no longer referenced by any
/// `display`, `user`, `tool_result`, or surviving `surface` record in session
/// `id`'s root or child journals. Returns 0 without deleting anything if any
/// journal cannot be read.
pub fn pruneArtifacts(gpa: Allocator, io: Io, dir: Io.Dir, id: []const u8) !usize {
    var name_buffer: [id_len + extension.len]u8 = undefined;
    const name = try fileName(&name_buffer, id);
    const session = name[0..id_len];
    var art_path_buf: [id_len + "/artifacts".len]u8 = undefined;
    const art_path = try std.mem.print(&art_path_buf, "{s}/artifacts", .{session});
    var art_dir = dir.openDir(io, art_path, .{ .iterate = true }) catch |err| switch (err) {
        error.FileNotFound => return 0,
        else => return err,
    };
    defer art_dir.close(io);

    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var referenced: std.StringHashMapUnmanaged(void) = .empty;
    const scanned = collectSessionArtifacts(gpa, arena, io, dir, session, &referenced) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return 0,
    };
    if (!scanned) return 0;

    var stale: std.ArrayList([]u8) = .empty;
    var entries = art_dir.iterate();
    while (try entries.next(io)) |entry| {
        if (entry.kind != .file) continue;
        const base = if (std.mem.endsWith(u8, entry.name, ".gz"))
            entry.name[0 .. entry.name.len - ".gz".len]
        else
            entry.name;
        if (!referenced.contains(base)) try stale.append(arena, try arena.dupe(u8, entry.name));
    }
    var removed: usize = 0;
    for (stale.items) |entry_name| {
        art_dir.deleteFile(io, entry_name) catch |err| switch (err) {
            error.FileNotFound => continue,
            else => return err,
        };
        removed += 1;
    }
    return removed;
}

fn collectSessionArtifacts(
    gpa: Allocator,
    arena: Allocator,
    io: Io,
    dir: Io.Dir,
    session: []const u8,
    referenced: *std.StringHashMapUnmanaged(void),
) !bool {
    var root_buf: [id_len + compressed_extension.len]u8 = undefined;
    const plain = try std.mem.print(&root_buf, "{s}" ++ extension, .{session});
    if (!try collectJournalPathArtifacts(gpa, arena, io, dir, plain, false, referenced)) {
        const gz = try std.mem.print(&root_buf, "{s}" ++ compressed_extension, .{session});
        if (!try collectJournalPathArtifacts(gpa, arena, io, dir, gz, true, referenced)) return false;
    }

    var agents_buf: [id_len + "/agents".len]u8 = undefined;
    const agents_path = try std.mem.print(&agents_buf, "{s}/agents", .{session});
    var sub = dir.openDir(io, agents_path, .{ .iterate = true }) catch |err| switch (err) {
        error.FileNotFound => return true,
        else => return err,
    };
    defer sub.close(io);
    var entries = sub.iterate();
    while (try entries.next(io)) |entry| {
        if (entry.kind != .file) continue;
        if (std.mem.endsWith(u8, entry.name, extension)) {
            if (!try collectJournalPathArtifacts(gpa, arena, io, sub, entry.name, false, referenced)) return false;
        } else if (std.mem.endsWith(u8, entry.name, compressed_extension)) {
            const plain_name = entry.name[0 .. entry.name.len - ".gz".len];
            if (sub.statFile(io, plain_name, .{})) |_| continue else |_| {}
            if (!try collectJournalPathArtifacts(gpa, arena, io, sub, entry.name, true, referenced)) return false;
        }
    }
    return true;
}

fn collectJournalPathArtifacts(
    gpa: Allocator,
    arena: Allocator,
    io: Io,
    dir: Io.Dir,
    path: []const u8,
    compressed: bool,
    referenced: *std.StringHashMapUnmanaged(void),
) !bool {
    const file = dir.openFile(io, path, .{ .mode = .read_only }) catch |err| switch (err) {
        error.FileNotFound => return false,
        else => return err,
    };
    defer file.close(io);
    var read_buffer: [65536]u8 = undefined;
    var file_reader = file.reader(io, &read_buffer);
    if (!compressed) {
        try collectArtifactsFromReader(gpa, arena, &file_reader.interface, referenced);
        return true;
    }
    const window = try gpa.alloc(u8, std.compress.flate.max_window_len);
    defer gpa.free(window);
    var decompress: std.compress.flate.Decompress = .init(&file_reader.interface, .gzip, window);
    try collectArtifactsFromReader(gpa, arena, &decompress.reader, referenced);
    return true;
}

fn readStreamedLine(
    reader: *Io.Reader,
    scratch: *Io.Writer.Allocating,
) (error{ReadFailed} || Allocator.Error)!NextLine {
    scratch.clearRetainingCapacity();
    _ = reader.streamDelimiter(&scratch.writer, '\n') catch |err| switch (err) {
        error.EndOfStream => return if (scratch.written().len > 0) .eof_truncated else .eof_clean,
        error.WriteFailed => return error.OutOfMemory,
        error.ReadFailed => return error.ReadFailed,
    };
    reader.toss(1);
    const line = scratch.written();
    if (!isCrashDamage(line)) return .{ .line = line };
    return damagedLine(reader, line);
}

fn collectArtifactsFromReader(
    gpa: Allocator,
    arena: Allocator,
    reader: *Io.Reader,
    referenced: *std.StringHashMapUnmanaged(void),
) !void {
    var scratch_state: std.heap.ArenaAllocator = .init(gpa);
    defer scratch_state.deinit();
    const scratch = scratch_state.allocator();
    var line_scratch: Io.Writer.Allocating = .init(gpa);
    defer line_scratch.deinit();

    var loaded_surfaces: std.ArrayList(LoadedSurface) = .empty;
    defer deinitLoadedSurfaces(gpa, &loaded_surfaces);
    var saw_header = false;
    while (true) {
        defer _ = scratch_state.reset(.retain_capacity);
        const line = switch (try readStreamedLine(reader, &line_scratch)) {
            .line => |line| line,
            .eof_clean, .eof_truncated => break,
        };
        if (!saw_header) {
            try checkHeader(try parseLine(Header, scratch, line));
            saw_header = true;
            continue;
        }
        const meta = scanPrefixMeta(line) orelse try scanLineMeta(scratch, line);
        switch (meta.tag) {
            .user, .tool_result => if (hasArtifacts(line)) {
                const Ref = struct { file: []const u8 = "" };
                const Refs = struct {
                    artifacts: []const Ref = &.{},
                    payload_artifacts: []const Ref = &.{},
                    content_artifacts: []const Ref = &.{},
                };
                const record = try parseLine(Refs, scratch, line);
                for ([_][]const Ref{
                    record.artifacts,
                    record.payload_artifacts,
                    record.content_artifacts,
                }) |refs| for (refs) |art| {
                    if (art.file.len > 0) try referenced.put(arena, try arena.dupe(u8, art.file), {});
                };
            },
            .display => {
                const record = try parseLine(Display, scratch, line);
                try addDisplayPartArtifacts(arena, record.parts, referenced);
            },
            .surface => {
                const record = try parseLine(Surface, scratch, line);
                try upsertLoadedSurface(gpa, &loaded_surfaces, record);
            },
            .surface_remove => {
                const record = try parseLine(SurfaceRemove, scratch, line);
                removeLoadedSurface(gpa, &loaded_surfaces, record.surface);
            },
            else => {},
        }
    }
    if (!saw_header) return error.Invalid;
    for (loaded_surfaces.items) |item| {
        if (item.data_file.len > 0) try referenced.put(arena, try arena.dupe(u8, item.data_file), {});
        try addDisplayPartArtifacts(arena, item.parts, referenced);
    }
}

/// Whether the `user` or `tool_result` record in `line` can refer to artifact files.
pub fn hasArtifacts(line: []const u8) bool {
    return std.mem.find(u8, line, "artifacts\":[") != null;
}

fn addDisplayPartArtifacts(
    arena: Allocator,
    parts: []const Display.Part,
    referenced: *std.StringHashMapUnmanaged(void),
) Allocator.Error!void {
    return addDisplayPartArtifactsDepth(arena, parts, referenced, 0);
}

fn addDisplayPartArtifactsDepth(
    arena: Allocator,
    parts: []const Display.Part,
    referenced: *std.StringHashMapUnmanaged(void),
    depth: usize,
) Allocator.Error!void {
    if (depth >= content.max_depth) return;
    for (parts) |part| {
        for (part.artifacts) |art| {
            if (art.file.len > 0) try referenced.put(arena, try arena.dupe(u8, art.file), {});
        }
        if (part.parts.len > 0) {
            try addDisplayPartArtifactsDepth(arena, part.parts, referenced, depth + 1);
        }
    }
}

/// Trims and compresses a single closed child agent journal (`<id>/agents/<agent_id>.jsonl`).
pub fn compressAgentFile(gpa: Allocator, io: Io, dir: Io.Dir, id: []const u8, agent_id: u32) !bool {
    var name_buffer: [id_len + extension.len]u8 = undefined;
    const session = (try fileName(&name_buffer, id))[0..id_len];
    const max_agent_id = comptime std.fmt.count("{d}", .{std.math.maxInt(u32)});
    var path_buffer: [id_len + "/agents/".len + max_agent_id + extension.len]u8 = undefined;
    const path = std.mem.print(&path_buffer, "{s}/agents/{d}" ++ extension, .{ session, agent_id }) catch unreachable;
    return compressFile(gpa, io, dir, path, true);
}

/// Compresses compressible `artifacts/*` files for session `id` while keeping
/// live `output/*.txt` paths readable. Call only when the whole session is quiescent.
pub fn compressIdleArtifacts(gpa: Allocator, io: Io, dir: Io.Dir, id: []const u8) !void {
    var name_buffer: [id_len + extension.len]u8 = undefined;
    const session = (try fileName(&name_buffer, id))[0..id_len];
    var path_buffer: [id_len + "/artifacts".len]u8 = undefined;
    try compressArtifactsDir(gpa, io, dir, try std.mem.print(&path_buffer, "{s}/artifacts", .{session}));
}

fn compressSessionCompanions(gpa: Allocator, io: Io, dir: Io.Dir, session: []const u8) !void {
    removeAbandonedFiles(io, dir, session);
    var path_buffer: [id_len + "/artifacts".len]u8 = undefined;
    try compressDir(gpa, io, dir, try std.mem.print(&path_buffer, "{s}/agents", .{session}), extension, true);
    try compressDir(gpa, io, dir, try std.mem.print(&path_buffer, "{s}/output", .{session}), ".txt", false);
    _ = try pruneArtifacts(gpa, io, dir, session);
    try compressArtifactsDir(gpa, io, dir, try std.mem.print(&path_buffer, "{s}/artifacts", .{session}));
}

/// Compresses session `id`'s journal, child agent journals, and spilled outputs
/// for cold storage. Trims each journal and prunes unreferenced artifacts first.
/// Leaves the session unchanged when its journal is in use. `open` inflates the
/// files again.
pub fn compressSession(gpa: Allocator, io: Io, dir: Io.Dir, id: []const u8) !void {
    var name_buffer: [id_len + extension.len]u8 = undefined;
    const name = try fileName(&name_buffer, id);
    const session = name[0..id_len];
    const plain = openLocked(io, dir, name) catch |err| return if (err == error.WouldBlock) {} else err;
    if (plain) |file| {
        defer file.close(io);
        try compressSessionCompanions(gpa, io, dir, session);
        return compressLockedFile(gpa, io, dir, name, file, true);
    }

    var gz_buf: [id_len + compressed_extension.len]u8 = undefined;
    const gz_name = try std.mem.print(&gz_buf, "{s}" ++ compressed_extension, .{session});
    const gz = openLocked(io, dir, gz_name) catch |err| return if (err == error.WouldBlock) {} else err;
    const gz_file = gz orelse return;
    defer gz_file.close(io);
    try compressSessionCompanions(gpa, io, dir, session);
}

/// Opens the file at `path` and locks it. Returns null when there is no file,
/// or when another process replaced it before it was locked.
fn openLocked(io: Io, dir: Io.Dir, path: []const u8) !?Io.File {
    const file = dir.openFile(io, path, .{ .lock = .exclusive, .lock_nonblocking = true }) catch |err| switch (err) {
        error.FileNotFound => return null,
        else => return err,
    };
    errdefer file.close(io);
    const stat = try file.stat(io);
    const path_stat = dir.statFile(io, path, .{}) catch |err| switch (err) {
        error.FileNotFound => null,
        else => return err,
    };
    if (path_stat) |found| if (found.inode == stat.inode) return file;
    file.close(io);
    return null;
}

fn isAlreadyCompressedArtifact(name: []const u8) bool {
    const ext = Io.Dir.path.extension(name);
    return std.ascii.eqlIgnoreCase(ext, ".gz") or
        std.ascii.eqlIgnoreCase(ext, ".png") or
        std.ascii.eqlIgnoreCase(ext, ".jpg") or
        std.ascii.eqlIgnoreCase(ext, ".jpeg") or
        std.ascii.eqlIgnoreCase(ext, ".gif") or
        std.ascii.eqlIgnoreCase(ext, ".webp");
}

fn compressArtifactsDir(gpa: Allocator, io: Io, dir: Io.Dir, path: []const u8) !void {
    var sub = dir.openDir(io, path, .{ .iterate = true }) catch |err| switch (err) {
        error.FileNotFound => return,
        else => return err,
    };
    defer sub.close(io);
    var names: std.ArrayList([]u8) = .empty;
    defer {
        for (names.items) |name| gpa.free(name);
        names.deinit(gpa);
    }
    var entries = sub.iterate();
    while (try entries.next(io)) |entry| {
        if (entry.kind != .file or isAlreadyCompressedArtifact(entry.name)) continue;
        try names.append(gpa, try gpa.dupe(u8, entry.name));
    }
    for (names.items) |name| {
        _ = compressFile(gpa, io, sub, name, false) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => continue,
        };
    }
}

fn collectMatchingNames(
    gpa: Allocator,
    io: Io,
    sub: Io.Dir,
    suffix: []const u8,
) !std.ArrayList([]u8) {
    var names: std.ArrayList([]u8) = .empty;
    errdefer {
        for (names.items) |name| gpa.free(name);
        names.deinit(gpa);
    }
    var entries = sub.iterate();
    while (try entries.next(io)) |entry| {
        if (entry.kind != .file or !std.mem.endsWith(u8, entry.name, suffix)) continue;
        try names.append(gpa, try gpa.dupe(u8, entry.name));
    }
    return names;
}

fn compressDir(gpa: Allocator, io: Io, dir: Io.Dir, path: []const u8, suffix: []const u8, trimmed: bool) !void {
    var sub = dir.openDir(io, path, .{ .iterate = true }) catch |err| switch (err) {
        error.FileNotFound => return,
        else => return err,
    };
    defer sub.close(io);
    var names = try collectMatchingNames(gpa, io, sub, suffix);
    defer {
        for (names.items) |name| gpa.free(name);
        names.deinit(gpa);
    }
    for (names.items) |name| {
        _ = compressFile(gpa, io, sub, name, trimmed) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => continue,
        };
    }
}

/// Replaces `path` with `path` and ".gz". Returns false when another
/// process holds the file.
fn compressFile(gpa: Allocator, io: Io, dir: Io.Dir, path: []const u8, trimmed: bool) !bool {
    const locked = openLocked(io, dir, path) catch |err| return if (err == error.WouldBlock) false else err;
    const file = locked orelse return false;
    defer file.close(io);
    try compressLockedFile(gpa, io, dir, path, file, trimmed);
    return true;
}

fn compressLockedFile(gpa: Allocator, io: Io, dir: Io.Dir, path: []const u8, file: Io.File, trimmed: bool) !void {
    var gz_buffer: [Io.Dir.max_path_bytes]u8 = undefined;
    const gz_path = try std.mem.print(&gz_buffer, "{s}.gz", .{path});
    const gz = try publishConverted(gpa, io, dir, gz_path, file, if (trimmed) .trim_and_gzip else .gzip);
    defer gz.file.close(io);
    try dir.deleteFile(io, path);
}

fn inflateCompanionDirs(gpa: Allocator, io: Io, dir: Io.Dir, id: []const u8) !void {
    var path_buffer: [id_len + "/artifacts".len]u8 = undefined;
    try inflateDir(gpa, io, dir, try std.mem.print(&path_buffer, "{s}/agents", .{id}));
    try inflateDir(gpa, io, dir, try std.mem.print(&path_buffer, "{s}/output", .{id}));
    try inflateDir(gpa, io, dir, try std.mem.print(&path_buffer, "{s}/artifacts", .{id}));
}

fn inflateDir(gpa: Allocator, io: Io, dir: Io.Dir, path: []const u8) !void {
    var sub = dir.openDir(io, path, .{ .iterate = true }) catch |err| switch (err) {
        error.FileNotFound => return,
        else => return err,
    };
    defer sub.close(io);
    var names = try collectMatchingNames(gpa, io, sub, ".gz");
    defer {
        for (names.items) |name| gpa.free(name);
        names.deinit(gpa);
    }
    for (names.items) |name| {
        try inflateFile(gpa, io, sub, name[0 .. name.len - ".gz".len]);
    }
}

/// Replaces `path` and ".gz" with `path`. When both exist, `path` is newer
/// and the compressed file goes.
fn inflateFile(gpa: Allocator, io: Io, dir: Io.Dir, path: []const u8) !void {
    var gz_buffer: [Io.Dir.max_path_bytes]u8 = undefined;
    const gz_path = try std.mem.print(&gz_buffer, "{s}.gz", .{path});
    const gz = try openLocked(io, dir, gz_path) orelse return;
    defer gz.close(io);

    if (dir.openFile(io, path, .{ .lock = .exclusive, .lock_nonblocking = true })) |existing| {
        defer existing.close(io);
        return dir.deleteFile(io, gz_path);
    } else |err| switch (err) {
        error.FileNotFound => {},
        else => return err,
    }

    const plain = try publishConverted(gpa, io, dir, path, gz, .gunzip);
    defer plain.file.close(io);
    try dir.deleteFile(io, gz_path);
}

const Conversion = enum { gzip, trim_and_gzip, gunzip };

const Published = struct {
    file: Io.File,
    len: u64,
};

/// Writes a converted copy of `source` to `path`, replacing any file there.
/// The copy survives a power loss, so the caller can delete `source`. Returns
/// the copy open for reading and writing. It has been locked exclusively since
/// before it was available at `path`.
fn publishConverted(
    gpa: Allocator,
    io: Io,
    dir: Io.Dir,
    path: []const u8,
    source: Io.File,
    conversion: Conversion,
) !Published {
    comptime workaround.recheckAfter(
        "0.17.1",
        "std.Io.File.Atomic cannot read its file, and replace closes the file, which releases its lock",
    );
    const stat = try source.stat(io);
    var staging_buffer: [Io.Dir.max_path_bytes]u8 = undefined;
    const staged = try createLockedStaging(io, dir, path, &staging_buffer);
    errdefer staged.file.close(io);
    const len = len: {
        errdefer dir.deleteFile(io, staged.path) catch {};
        const len = try convert(gpa, io, source, staged.file, conversion);
        try staged.file.setTimestamps(io, .{
            .access_timestamp = .init(stat.atime),
            .modify_timestamp = .{ .new = stat.mtime },
        });
        try staged.file.sync(io);
        try dir.rename(staged.path, dir, path, io);
        break :len len;
    };
    try syncDir(io, dir, Io.Dir.path.dirname(path) orelse ".");
    return .{ .file = staged.file, .len = len };
}

fn convert(gpa: Allocator, io: Io, source: Io.File, target: Io.File, conversion: Conversion) !u64 {
    const buffers = try gpa.alloc(u8, 2 * 65536 + std.compress.flate.max_window_len);
    defer gpa.free(buffers);
    var reader = source.reader(io, buffers[0..65536]);
    var out = target.writer(io, buffers[65536..][0..65536]);
    const window = buffers[2 * 65536 ..];
    switch (conversion) {
        .gzip, .trim_and_gzip => {
            const gzip: Gzip = try .start(gpa, &out.interface, window);
            defer gzip.deinit(gpa);
            if (conversion == .trim_and_gzip) {
                try trim(gpa, io, source, &gzip.compress.writer);
            } else {
                _ = try reader.interface.streamRemaining(&gzip.compress.writer);
            }
            try gzip.compress.finish();
        },
        .gunzip => {
            var decompress: std.compress.flate.Decompress = .init(&reader.interface, .gzip, window);
            _ = try decompress.reader.streamRemaining(&out.interface);
        },
    }
    try out.interface.flush();
    return out.pos;
}

const open_path_tw = tripwire.Module(enum {
    write_missing_result,
}, Error);

fn openPath(
    self: *Journal,
    gpa: Allocator,
    io: Io,
    dir: Io.Dir,
    path: []const u8,
    session_id: []const u8,
    damage: ?*Damage,
    load_meta: bool,
) !Loaded {
    const file = try dir.openFile(io, path, .{ .mode = .read_write, .lock = .exclusive, .lock_nonblocking = true });
    errdefer {
        file.close(io);
        self.storage = .init(.closed);
    }
    // Reject an unlinked inode if compressSession removed the file between open and flock.
    if ((try dir.statFile(io, path, .{})).inode != (try file.stat(io)).inode) return error.FileNotFound;
    var buffer: [65536]u8 = undefined;
    var reader = file.reader(io, &buffer);
    const source: ArtifactSource = .{ .io = io, .dir = dir, .session_id = session_id };
    const lines: Lines = .{ .file = .{ .io = io, .file = file } };
    const loading = parseLinearReader(gpa, &reader.interface, lines, damage, load_meta, source);
    const linear = loading catch |err| switch (err) {
        error.Branched => blk: {
            try reader.seekTo(0);
            const text = try reader.interface.allocRemaining(gpa, .limited(1 << 30));
            defer gpa.free(text);
            const loaded = try parseBranched(gpa, text, damage, load_meta, source);
            break :blk LinearResult{ .loaded = loaded, .truncated = loaded.valid_len != text.len };
        },
        else => |other| return other,
    };
    const loaded = linear.loaded;
    errdefer loaded.deinit(gpa);
    // A line that was cut must not become the start of the next record.
    // A whole file stays as it is, so that reading it is not a use of it.
    if (linear.truncated) {
        try file.setLength(io, loaded.valid_len);
    }
    self.begin(io, file, loaded.valid_len, loaded.leaf);
    const first_added = self.next_id;
    for (loaded.history.items(.message), loaded.history.items(.id)) |message, expected_id| {
        if (expected_id < first_added) continue;
        const unknown_parts = [_]content.Part{.{
            .bundle = .{ .entries = &.{.{ .mime = content.mime_plain, .value = .{ .text = result_unknown } }} },
        }};
        try open_path_tw.check(.write_missing_result);
        const written_id = try self.toolResult(
            message.tool_result.call_id,
            true,
            .{ .text = "interrupted" },
            &unknown_parts,
            self.now(),
        );
        std.debug.assert(written_id == expected_id);
    }
    return loaded;
}

fn begin(self: *Journal, io: Io, file: Io.File, offset: u64, leaf: ?u32) void {
    const next: u32 = if (leaf) |id| id + 1 else 0;
    self.* = .{
        .io = io,
        .next_id = next,
        .next_id_atomic = .init(next),
        .leaf = leaf,
        .last_transcript_id = null,
        .storage = .init(.{ .open = file }),
    };
    self.file_writer = file.writer(io, &self.buffer);
    self.file_writer.pos = offset;
}

/// Decompresses a gzip file into memory without modifying disk.
pub fn readGzipFile(gpa: Allocator, io: Io, file: Io.File) ![]u8 {
    var read_buffer: [65536]u8 = undefined;
    var reader = file.reader(io, &read_buffer);
    const window = try gpa.alloc(u8, std.compress.flate.max_window_len);
    defer gpa.free(window);
    var decompress: std.compress.flate.Decompress = .init(&reader.interface, .gzip, window);
    return decompress.reader.allocRemaining(gpa, .limited(1 << 30));
}

/// The text of the journal as it is now. The caller owns it. Another task
/// can call this while the task of the journal writes; the text then
/// ends with the last record that was written whole, or inside the next.
pub fn snapshot(self: *Journal, gpa: Allocator) ![]u8 {
    const guard = self.storage.lock(self.io);
    defer guard.unlock(self.io);
    switch (guard.value.*) {
        .closed => return gpa.dupe(u8, ""),
        .memory => |*mem| return gpa.dupe(u8, mem.writer.written()),
        .pending => |*pending| {
            var out: Io.Writer.Allocating = .init(gpa);
            errdefer out.deinit();
            try writeLine(&out.writer, Header{
                .type = "session",
                .version = first_version,
                .id = &pending.id,
                .cwd = pending.cwd,
                .time = pending.time,
            });
            var next_id: u32 = 0;
            var leaf: ?u32 = null;
            try writePendingState(pending, pending.time, &next_id, &leaf, &out.writer);
            return out.toOwnedSlice();
        },
        .open => |file| return readFileSnapshot(gpa, self.io, file, 1 << 30),
        .compressed => |comp| return readGzipFile(gpa, self.io, comp.file),
    }
}

/// Queries snapshots on the branch described by `query`, updating `index`
/// incrementally for open file and in-memory journals and reading only the
/// matching lines.
pub fn querySnapshots(
    self: *Journal,
    gpa: Allocator,
    arena: Allocator,
    index: *HistoryIndex,
    query: HistoryQuery,
    source: ?ArtifactSource,
) !HistoryPage {
    const guard = self.storage.lock(self.io);
    defer guard.unlock(self.io);
    switch (guard.value.*) {
        .open => |file| {
            try syncHistoryIndexFromFile(gpa, self.io, file, self.file_generation, index);
            return queryIndexedSnapshots(
                gpa,
                arena,
                .{ .open = .{ .io = self.io, .file = file } },
                index,
                query,
                source,
            );
        },
        .memory => |*mem| {
            const bytes = mem.writer.written();
            try syncHistoryIndexFromBytes(gpa, index, bytes);
            return queryIndexedSnapshots(
                gpa,
                arena,
                .{ .memory = bytes },
                index,
                query,
                source,
            );
        },
        .closed => return .{ .entries = &.{}, .total = 0 },
        .pending, .compressed => {
            var scratch: std.heap.ArenaAllocator = .init(gpa);
            defer scratch.deinit();
            const text = switch (guard.value.*) {
                .compressed => |comp| try readGzipFile(scratch.allocator(), self.io, comp.file),
                .pending => |*pending| blk: {
                    var out: Io.Writer.Allocating = .init(scratch.allocator());
                    try writeLine(&out.writer, Header{
                        .type = "session",
                        .version = first_version,
                        .id = &pending.id,
                        .cwd = pending.cwd,
                        .time = pending.time,
                    });
                    var next_id: u32 = 0;
                    var leaf: ?u32 = null;
                    try writePendingState(pending, pending.time, &next_id, &leaf, &out.writer);
                    break :blk out.written();
                },
                else => unreachable,
            };
            const raw = try branchSnapshots(scratch.allocator(), text, query.at, query.context, source);
            const filtered = try filterAndSliceSnapshots(scratch.allocator(), raw, query);
            const out = try arena.alloc(Snapshot, filtered.entries.len);
            for (out, filtered.entries) |*dst, snap| dst.* = try dupeSnapshot(arena, snap);
            return .{ .entries = out, .total = filtered.total };
        },
    }
}

/// Reads a positional snapshot of `file` up to its current size (capped at `max_bytes`).
/// Safe while another task appends to `file`.
pub fn readFileSnapshot(gpa: Allocator, io: Io, file: Io.File, max_bytes: usize) ![]u8 {
    const stat = try file.stat(io);
    const size = std.math.cast(usize, stat.size) orelse return error.StreamTooLong;
    if (size > max_bytes) return error.StreamTooLong;
    const out = try gpa.alloc(u8, size);
    errdefer gpa.free(out);
    const got = try file.readPositionalAll(io, out, 0);
    if (got == out.len) return out;
    return gpa.realloc(out, got);
}

/// The open backing file of this journal, or null for closed, in-memory, pending,
/// or compressed journals.
pub fn openFile(self: *Journal) ?Io.File {
    const guard = self.storage.lock(self.io);
    defer guard.unlock(self.io);
    return switch (guard.value.*) {
        .open => |file| file,
        else => null,
    };
}

/// An open journal file and the lines of its active branch.
pub const OpenBranch = struct { file: Io.File, lines: []const FileLineRef };

/// The active branch of the open journal file, or null when no plain file is
/// open. Reads only the lines that `index` does not hold yet. The lines are in
/// `arena`. The caller must keep the session pinned against unload, close, and
/// idle compression (for example via `history_readers`) while reading `file`.
pub fn openBranch(self: *Journal, gpa: Allocator, arena: Allocator, index: *HistoryIndex) !?OpenBranch {
    const file, const generation = blk: {
        const guard = self.storage.lock(self.io);
        defer guard.unlock(self.io);
        break :blk switch (guard.value.*) {
            .open => |file| .{ file, self.file_generation },
            else => return null,
        };
    };
    try syncHistoryIndexFromFile(gpa, self.io, file, generation, index);
    const nodes = index.nodes.items;
    if (nodes.len == 0) return .{ .file = file, .lines = &.{} };

    var len: usize = 0;
    var next: ?u32 = @intCast(nodes.len - 1);
    while (next) |id| : (next = nodes[id].parent) len += 1;
    const lines = try arena.alloc(FileLineRef, len);
    next = @intCast(nodes.len - 1);
    while (next) |id| : (next = nodes[id].parent) {
        len -= 1;
        lines[len] = .{
            .tag = nodes[id].tag,
            .id = id,
            .parent = nodes[id].parent,
            .offset = nodes[id].offset,
            .len = nodes[id].len,
            .shown = nodes[id].shown,
        };
    }
    std.debug.assert(len == 0);
    return .{ .file = file, .lines = lines };
}

/// Whether a session file has been created on disk for this journal (plain or compressed).
pub fn hasFile(self: *Journal) bool {
    const guard = self.storage.lock(self.io);
    defer guard.unlock(self.io);
    return guard.value.* == .open or guard.value.* == .compressed;
}

/// Whether this journal currently holds an uncompressed `.jsonl` file on disk.
pub fn isPlainFile(self: *Journal) bool {
    const guard = self.storage.lock(self.io);
    defer guard.unlock(self.io);
    return guard.value.* == .open;
}

/// Whether this journal is waiting to create its file on the first record.
pub fn isPending(self: *Journal) bool {
    const guard = self.storage.lock(self.io);
    defer guard.unlock(self.io);
    return guard.value.* == .pending;
}

const LockedStaging = struct {
    file: Io.File,
    path: []const u8,
};

const staging_infix = ".tmp.";

fn createLockedStaging(io: Io, dir: Io.Dir, base_path: []const u8, buf: []u8) !LockedStaging {
    for (0..16) |_| {
        var bytes: [8]u8 = undefined;
        io.random(&bytes);
        const hex = std.fmt.bytesToHex(bytes, .lower);
        const tmp_path = try std.mem.print(buf, "{s}" ++ staging_infix ++ "{s}", .{ base_path, &hex });
        const file = dir.createFile(io, tmp_path, .{
            .exclusive = true,
            .read = true,
            .lock = .exclusive,
            .lock_nonblocking = true,
            .permissions = private_file,
        }) catch |err| switch (err) {
            error.PathAlreadyExists => continue,
            else => return err,
        };
        return .{ .file = file, .path = tmp_path };
    }
    return error.PathAlreadyExists;
}

/// Deletes temporary files older than one day from `dir` and from the
/// directories of session `id`. Keeps files that another process has locked.
fn removeAbandonedFiles(io: Io, dir: Io.Dir, id: []const u8) void {
    var path_buffer: [id_len + "/agents".len]u8 = undefined;
    const agents = std.mem.print(&path_buffer, "{s}/agents", .{id}) catch unreachable;
    var output_buffer: [id_len + "/output".len]u8 = undefined;
    const output = std.mem.print(&output_buffer, "{s}/output", .{id}) catch unreachable;
    for ([_][]const u8{ ".", id, agents, output }) |path| {
        const sub = dir.openDir(io, path, .{ .iterate = true }) catch continue;
        defer sub.close(io);
        var entries = sub.iterate();
        while (entries.next(io) catch null) |entry| {
            if (!isTemporaryName(entry.name)) continue;
            const stat = sub.statFile(io, entry.name, .{}) catch continue;
            const age = stat.ctime.durationTo(Io.Clock.real.now(io));
            if (age.nanoseconds < std.time.ns_per_day) continue;
            const file = openLocked(io, sub, entry.name) catch continue orelse continue;
            defer file.close(io);
            sub.deleteFile(io, entry.name) catch continue;
        }
    }
}

/// Whether `name` is a temporary name of `createLockedStaging` or
/// `Io.File.Atomic`.
fn isTemporaryName(name: []const u8) bool {
    const start = if (std.mem.findLast(u8, name, staging_infix)) |infix| infix + staging_infix.len else 0;
    if (name.len - start != 16) return false;
    for (name[start..]) |byte| switch (byte) {
        '0'...'9', 'a'...'f' => {},
        else => return false,
    };
    return true;
}

/// Heap-owned gzip compressor that separates `flate.Compress.init` and error-union
/// unwrapping into `noinline` frames so callers stay small and peak stack stays bounded.
const Gzip = struct {
    const Slot = Io.Writer.Error!std.compress.flate.Compress;

    slot: *Slot,
    compress: *std.compress.flate.Compress,

    fn start(gpa: Allocator, out: *Io.Writer, window: []u8) (Allocator.Error || Io.Writer.Error)!Gzip {
        comptime workaround.recheckAfter(
            "0.17.1",
            "std.compress.flate.Compress.init copies ~225 KiB through the stack in debug builds",
        );
        const slot = try gpa.create(Slot);
        errdefer gpa.destroy(slot);
        initSlot(slot, out, window);
        return .{ .slot = slot, .compress = try unwrapSlot(slot) };
    }

    fn deinit(self: Gzip, gpa: Allocator) void {
        gpa.destroy(self.slot);
    }

    noinline fn initSlot(slot: *Slot, out: *Io.Writer, window: []u8) void {
        slot.* = .init(out, window, .gzip, .level_3);
    }

    noinline fn unwrapSlot(slot: *Slot) Io.Writer.Error!*std.compress.flate.Compress {
        return if (slot.*) |*compress| compress else |err| err;
    }
};

/// Trims and gzips an open backing `.jsonl` file into `<path>.gz` in place,
/// transferring the exclusive file lock onto the `.gz` handle without releasing
/// ownership of the session. Returns false when not currently backed by a plain file.
pub fn compressInPlace(self: *Journal, gpa: Allocator, dir: Io.Dir, path: []const u8) !bool {
    if (write_guard_enabled) {
        std.debug.assert(!self.write_active.swap(true, .acq_rel));
    }
    defer if (write_guard_enabled) {
        self.write_active.store(false, .release);
    };
    const open_file = blk: {
        const guard = self.storage.lock(self.io);
        defer guard.unlock(self.io);
        break :blk switch (guard.value.*) {
            .open => |file| file,
            else => return false,
        };
    };
    var gz_buffer: [Io.Dir.max_path_bytes]u8 = undefined;
    const gz_path = try std.mem.print(&gz_buffer, "{s}.gz", .{path});
    const owned_path = try gpa.dupe(u8, path);
    errdefer gpa.free(owned_path);
    const gz = try publishConverted(gpa, self.io, dir, gz_path, open_file, .trim_and_gzip);

    {
        const guard = self.storage.lock(self.io);
        defer guard.unlock(self.io);
        guard.value.* = .{ .compressed = .{
            .gpa = gpa,
            .dir = dir,
            .path = owned_path,
            .file = gz.file,
        } };
        // ziglint-ignore: Z026 -- best-effort old plain file cleanup after locked gz rename
        dir.deleteFile(self.io, path) catch {};
        open_file.close(self.io);
    }
    return true;
}

fn inflateCompressed(self: *Journal) Error!void {
    const comp = blk: {
        const guard = self.storage.lock(self.io);
        defer guard.unlock(self.io);
        break :blk switch (guard.value.*) {
            .compressed => |c| c,
            else => return,
        };
    };
    var gz_buffer: [Io.Dir.max_path_bytes]u8 = undefined;
    const gz_path = std.mem.print(&gz_buffer, "{s}.gz", .{comp.path}) catch return error.WriteFailed;
    const plain = publishConverted(comp.gpa, self.io, comp.dir, comp.path, comp.file, .gunzip) catch
        return error.WriteFailed;

    {
        const guard = self.storage.lock(self.io);
        defer guard.unlock(self.io);
        guard.value.* = .{ .open = plain.file };
        self.file_generation +%= 1;
        self.file_writer = plain.file.writer(self.io, &self.buffer);
        self.file_writer.pos = plain.len;
        // ziglint-ignore: Z026 -- best-effort old gz cleanup after locked plain rename
        comp.dir.deleteFile(self.io, gz_path) catch {};
        comp.file.close(self.io);
    }
    comp.gpa.free(comp.path);
}

pub fn close(self: *Journal) void {
    const guard = self.storage.lock(self.io);
    defer guard.unlock(self.io);
    switch (guard.value.*) {
        .closed => return,
        .memory => |*mem| mem.writer.deinit(),
        .pending => |*pending| pending.deinit(),
        .open => |file| file.close(self.io),
        .compressed => |comp| {
            comp.file.close(self.io);
            comp.gpa.free(comp.path);
        },
    }
    guard.value.* = .closed;
}

/// Appends a user-facing `display` record. `time` is in Unix milliseconds.
pub fn display(self: *Journal, parts: []const Display.Part, time: i64) Error!u32 {
    return self.appendRecord(.display, Display{
        .id = self.next_id,
        .parent = self.leaf,
        .time = time,
        .parts = parts,
    });
}

/// Appends a persistent `surface` update record. `time` is in Unix milliseconds.
pub fn surface(
    self: *Journal,
    surface_id: []const u8,
    agent: []const u8,
    title: []const u8,
    parts: []const Display.Part,
    data: []const u8,
    data_file: []const u8,
    actions: []const []const u8,
    time: i64,
) Error!u32 {
    return self.appendRecord(.surface, Surface{
        .id = self.next_id,
        .parent = self.leaf,
        .surface = surface_id,
        .agent = agent,
        .title = title,
        .time = time,
        .parts = parts,
        .data = data,
        .data_file = data_file,
        .actions = actions,
    });
}

/// Appends a `surface_remove` record for a persisted surface. `time` is in Unix milliseconds.
pub fn surfaceRemove(self: *Journal, surface_id: []const u8, time: i64) Error!u32 {
    return self.appendRecord(.surface_remove, SurfaceRemove{
        .id = self.next_id,
        .parent = self.leaf,
        .surface = surface_id,
        .time = time,
    });
}

/// Returns the filename extension (including leading dot) for an artifact MIME type.
pub fn artifactExt(mime: []const u8) []const u8 {
    if (std.mem.eql(u8, mime, "image/png")) return ".png";
    if (std.mem.eql(u8, mime, "image/jpeg")) return ".jpg";
    if (std.mem.eql(u8, mime, "image/gif")) return ".gif";
    if (std.mem.eql(u8, mime, "image/webp")) return ".webp";
    if (std.mem.eql(u8, mime, content.mime_svg)) return ".svg";
    if (std.mem.eql(u8, mime, content.mime_html)) return ".html";
    if (std.mem.eql(u8, mime, content.mime_markdown)) return ".md";
    if (std.mem.eql(u8, mime, content.mime_mermaid)) return ".mmd";
    if (std.mem.eql(u8, mime, content.mime_plain)) return ".txt";
    if (std.mem.eql(u8, mime, content.mime_diff)) return ".diff";
    if (std.mem.eql(u8, mime, "application/json")) return ".json";
    return ".bin";
}

/// Returns whether an artifact MIME type carries binary bytes that are
/// base64-encoded on the wire.
pub fn isBinaryArtifactMime(mime: []const u8) bool {
    return std.mem.eql(u8, mime, "image/png") or
        std.mem.eql(u8, mime, "image/jpeg") or
        std.mem.eql(u8, mime, "image/gif") or
        std.mem.eql(u8, mime, "image/webp");
}

/// Validates that `name` is a single safe filename inside `<session>/artifacts/`.
pub fn isSafeArtifactName(name: []const u8) bool {
    if (name.len == 0 or name.len > 128) return false;
    if (std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) return false;
    for (name) |c| {
        if (c == '/' or c == '\\' or c == 0) return false;
    }
    return true;
}

/// Writes an artifact payload atomically to `<session_id>/artifacts/<file_name>`.
pub fn writeArtifact(
    io: Io,
    dir: Io.Dir,
    session_id: []const u8,
    file_name: []const u8,
    data: []const u8,
) !void {
    if (!isSafeArtifactName(session_id) or !isSafeArtifactName(file_name)) return error.Invalid;
    var sub_buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const sub_path = try std.mem.print(&sub_buf, "{s}/artifacts", .{session_id});
    try dir.createDirPath(io, sub_path);
    var sub = try dir.openDir(io, sub_path, .{});
    defer sub.close(io);
    var atomic = try sub.createFileAtomic(io, file_name, .{ .permissions = private_file, .replace = true });
    defer atomic.deinit(io);
    var write_buf: [16384]u8 = undefined;
    var writer = atomic.file.writer(io, &write_buf);
    try writer.interface.writeAll(data);
    try writer.interface.flush();
    try atomic.file.sync(io);
    try atomic.replace(io);
    try syncDir(io, sub, ".");
    try syncParents(io, dir, sub_path);
}

/// Reads an artifact payload from `<session_id>/artifacts/<file_name>`, falling
/// back to inflating `<file_name>.gz` when compressed.
pub fn readArtifact(
    gpa: Allocator,
    io: Io,
    dir: Io.Dir,
    session_id: []const u8,
    file_name: []const u8,
    max_bytes: usize,
) ![]u8 {
    if (!isSafeArtifactName(session_id) or !isSafeArtifactName(file_name)) return error.Invalid;
    var sub_buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const sub_path = try std.mem.print(&sub_buf, "{s}/artifacts", .{session_id});
    var sub = try dir.openDir(io, sub_path, .{});
    defer sub.close(io);
    return sub.readFileAlloc(io, file_name, gpa, .limited(max_bytes)) catch |err| switch (err) {
        error.FileNotFound => blk: {
            var gz_buf: [140]u8 = undefined;
            const gz_name = try std.mem.print(&gz_buf, "{s}.gz", .{file_name});
            const gz = try sub.openFile(io, gz_name, .{});
            defer gz.close(io);
            var read_buf: [65536]u8 = undefined;
            var in = gz.reader(io, &read_buf);
            const window = try gpa.alloc(u8, std.compress.flate.max_window_len);
            defer gpa.free(window);
            var decompress: std.compress.flate.Decompress = .init(&in.interface, .gzip, window);
            var out: Io.Writer.Allocating = .init(gpa);
            errdefer out.deinit();
            var chunk: [16384]u8 = undefined;
            while (true) {
                const n = try decompress.reader.readSliceShort(&chunk);
                if (n == 0) break;
                if (out.writer.end + n > max_bytes) return error.StreamTooLong;
                try out.writer.writeAll(chunk[0..n]);
            }
            break :blk try out.toOwnedSlice();
        },
        else => return err,
    };
}

/// Deep-copies `parts` so they can cross task ownership boundaries.
pub fn dupeDisplayParts(gpa: Allocator, parts: []const Display.Part) Allocator.Error![]const Display.Part {
    return deep.dupe(gpa, parts);
}

/// Frees `Display.Part` slices created by `dupeDisplayParts`.
pub fn freeDisplayParts(gpa: Allocator, parts: []const Display.Part) void {
    deep.deinit(gpa, parts);
}

fn freeLoadedSurfaces(gpa: Allocator, list: []const LoadedSurface) void {
    for (list) |item| item.deinit(gpa);
    if (list.len > 0) gpa.free(list);
}

fn deinitLoadedSurfaces(gpa: Allocator, list: *std.ArrayList(LoadedSurface)) void {
    for (list.items) |item| item.deinit(gpa);
    list.deinit(gpa);
}

fn upsertLoadedSurface(
    gpa: Allocator,
    list: *std.ArrayList(LoadedSurface),
    record: Surface,
) Allocator.Error!void {
    if (record.surface.len == 0) return;
    const agent = if (record.agent.len > 0) try gpa.dupe(u8, record.agent) else "";
    errdefer if (agent.len > 0) gpa.free(agent);
    const title = if (record.title.len > 0) try gpa.dupe(u8, record.title) else "";
    errdefer if (title.len > 0) gpa.free(title);
    const parts = try dupeDisplayParts(gpa, record.parts);
    errdefer freeDisplayParts(gpa, parts);
    const data = if (record.data.len > 0) try gpa.dupe(u8, record.data) else "";
    errdefer if (data.len > 0) gpa.free(data);
    const data_file = if (record.data_file.len > 0) try gpa.dupe(u8, record.data_file) else "";
    errdefer if (data_file.len > 0) gpa.free(data_file);
    const actions = try deep.dupe(gpa, record.actions);
    errdefer deep.deinit(gpa, actions);

    for (list.items) |*existing| {
        if (std.mem.eql(u8, existing.id, record.surface)) {
            if (existing.agent.len > 0) gpa.free(existing.agent);
            if (existing.title.len > 0) gpa.free(existing.title);
            freeDisplayParts(gpa, existing.parts);
            if (existing.data.len > 0) gpa.free(existing.data);
            if (existing.data_file.len > 0) gpa.free(existing.data_file);
            deep.deinit(gpa, existing.actions);
            existing.agent = agent;
            existing.title = title;
            existing.parts = parts;
            existing.data = data;
            existing.data_file = data_file;
            existing.actions = actions;
            existing.version += 1;
            existing.updated_ms = record.time;
            return;
        }
    }

    const id = try gpa.dupe(u8, record.surface);
    errdefer gpa.free(id);

    if (list.items.len >= max_surfaces) {
        var oldest: usize = 0;
        for (list.items[1..], 1..) |item, idx| {
            if (item.updated_ms < list.items[oldest].updated_ms) oldest = idx;
        }
        list.items[oldest].deinit(gpa);
        _ = list.orderedRemove(oldest);
    }

    try list.append(gpa, .{
        .id = id,
        .agent = agent,
        .title = title,
        .parts = parts,
        .data = data,
        .data_file = data_file,
        .actions = actions,
        .version = 1,
        .updated_ms = record.time,
    });
}

fn removeLoadedSurface(
    gpa: Allocator,
    list: *std.ArrayList(LoadedSurface),
    surface_id: []const u8,
) void {
    for (list.items, 0..) |item, idx| {
        if (std.mem.eql(u8, item.id, surface_id)) {
            item.deinit(gpa);
            _ = list.orderedRemove(idx);
            return;
        }
    }
}

/// Loads persisted JSON surface data from `data_file` when present, falling back
/// to inline `data`. Returns an empty slice when absent or unreadable.
pub fn hydrateSurfaceData(
    gpa: Allocator,
    io: ?Io,
    dir: ?Io.Dir,
    session_id: []const u8,
    data: []const u8,
    data_file: []const u8,
) Allocator.Error![]const u8 {
    if (data_file.len > 0 and dir != null and io != null) {
        const raw = try readArtifactOrNull(gpa, io.?, dir.?, session_id, data_file, content.max_image_bytes);
        if (raw) |bytes| {
            if (try std.json.validate(gpa, bytes)) return bytes;
            gpa.free(bytes);
        }
    }
    if (data.len > 0 and try std.json.validate(gpa, data)) return gpa.dupe(u8, data);
    return "";
}

/// Hydrates journal `Display.Part` entries into an owned wire `content.Body`,
/// loading all referenced artifact files from disk.
pub fn hydrateDisplayParts(
    gpa: Allocator,
    io: ?Io,
    dir: ?Io.Dir,
    session_id: []const u8,
    parts: []const Display.Part,
) Allocator.Error!content.Body {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const built = try hydrateDisplayPartsDepth(arena, io, dir, session_id, parts, 0);
    return content.dupeBody(gpa, built);
}

fn hydrateDisplayPartsDepth(
    arena: Allocator,
    io: ?Io,
    dir: ?Io.Dir,
    session_id: []const u8,
    parts: []const Display.Part,
    depth: usize,
) Allocator.Error![]const content.Part {
    if (parts.len == 0 or depth >= content.max_depth) return &.{};
    var built_parts: std.ArrayList(content.Part) = .empty;
    for (parts) |part| {
        var entries: std.ArrayList(content.Bundle.Entry) = .empty;
        for (part.bundle.entries) |entry| {
            try entries.append(arena, entry);
        }
        for (part.artifacts) |art| {
            if (dir != null and io != null) {
                const maybe_raw = try readArtifactOrNull(
                    arena,
                    io.?, // lint-ignore: J011 -- guarded by `io != null` check above
                    dir.?, // lint-ignore: J011 -- guarded by `dir != null` check above
                    session_id,
                    art.file,
                    content.max_image_bytes,
                );
                if (maybe_raw) |raw| {
                    if (!isBinaryArtifactMime(art.mime) and
                        (!std.unicode.utf8ValidateSlice(raw) or std.mem.findScalar(u8, raw, 0) != null))
                    {
                        continue;
                    }
                    if (!hasMime(entries.items, art.mime)) {
                        const val: content.Bundle.Value = if (isBinaryArtifactMime(art.mime)) blk: {
                            const enc_len = std.base64.standard.Encoder.calcSize(raw.len);
                            const enc = try arena.alloc(u8, enc_len);
                            _ = std.base64.standard.Encoder.encode(enc, raw);
                            break :blk .{ .text = enc };
                        } else .{ .text = raw };
                        try entries.append(arena, .{ .mime = art.mime, .value = val });
                    }
                }
            }
        }
        if (part.caption) |caption| {
            if (caption.len > 0 and !hasMime(entries.items, content.mime_plain)) {
                try entries.append(arena, .{ .mime = content.mime_plain, .value = .{ .text = caption } });
            }
        }
        const children = if (part.parts.len > 0)
            try hydrateDisplayPartsDepth(arena, io, dir, session_id, part.parts, depth + 1)
        else
            &.{};
        if (entries.items.len == 0 and
            (part.title orelse content.Block{}).text.len == 0 and
            part.actions.len == 0 and
            children.len == 0)
        {
            continue;
        }
        try built_parts.append(arena, .{
            .title = part.title,
            .fold = part.fold,
            .id = part.id,
            .layout = part.layout,
            .file = part.file,
            .actions = part.actions,
            .bundle = .{ .entries = entries.items },
            .parts = children,
        });
    }
    return built_parts.items;
}

fn readArtifactOrNull(
    gpa: Allocator,
    io: Io,
    dir: Io.Dir,
    session_id: []const u8,
    file_name: []const u8,
    max_bytes: usize,
) Allocator.Error!?[]u8 {
    return readArtifact(gpa, io, dir, session_id, file_name, max_bytes) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => null,
    };
}

fn hasMime(entries: []const content.Bundle.Entry, mime: []const u8) bool {
    for (entries) |entry| if (std.mem.eql(u8, entry.mime, mime)) return true;
    return false;
}

pub const ArtifactSource = struct {
    io: Io,
    dir: Io.Dir,
    session_id: []const u8,
};

fn hydrateUserImagesArena(
    arena: Allocator,
    source: ?ArtifactSource,
    inline_images: []const content.Image,
    artifacts: []const Display.Artifact,
) Allocator.Error![]const content.Image {
    if (artifacts.len == 0) return inline_images;
    const src = source orelse return inline_images;
    var out: std.ArrayList(content.Image) = .empty;
    for (inline_images) |img| try out.append(arena, img);
    for (artifacts) |art| {
        const raw = (try readArtifactOrNull(
            arena,
            src.io,
            src.dir,
            src.session_id,
            art.file,
            content.max_image_bytes,
        )) orelse continue;
        const b64_len = std.base64.standard.Encoder.calcSize(raw.len);
        const b64 = try arena.alloc(u8, b64_len);
        _ = std.base64.standard.Encoder.encode(b64, raw);
        try out.append(arena, .{ .media_type = art.mime, .data = b64 });
    }
    return out.items;
}

fn countBodyParts(parts: content.Body, depth: usize) u32 {
    if (depth >= content.max_depth) return 0;
    var count: u32 = 0;
    for (parts) |part| {
        count +|= 1;
        if (part.parts.len > 0) count +|= countBodyParts(part.parts, depth + 1);
    }
    return count;
}

/// The text and images of `record` that the model receives.
pub fn projectToolResultForModel(
    arena: Allocator,
    source: ?ArtifactSource,
    record: *const ToolResult,
) Allocator.Error!content.ModelView {
    if (try sharedItems(arena, source, record)) |items| {
        var text: std.ArrayList(u8) = .empty;
        var images: std.ArrayList(content.Image) = .empty;
        var offsets: std.ArrayList(usize) = .empty;
        for (items) |item| switch (item) {
            .text => |part| try text.appendSlice(arena, part),
            .image => |image| {
                try images.append(arena, image);
                try offsets.append(arena, text.items.len);
            },
        };
        return .{ .text = text.items, .images = images.items, .image_offsets = offsets.items };
    }
    const parts = record.parts;
    const artifacts = record.artifacts;
    if (artifacts.len == 0) return content.projectForModel(arena, parts);
    var text_out: std.ArrayList(u8) = .empty;
    var images: std.ArrayList(content.Image) = .empty;
    var next_index: u32 = 0;
    try projectToolResultParts(arena, source, parts, artifacts, &next_index, &text_out, &images, 0);
    return .{
        .text = try text_out.toOwnedSlice(arena),
        .images = try images.toOwnedSlice(arena),
    };
}

/// The text and images that the shared result of `record` contains, in order.
/// Leaves out images without data. Returns null for a record without a shared
/// result.
pub fn sharedItems(
    arena: Allocator,
    source: ?ArtifactSource,
    record: *const ToolResult,
) Allocator.Error!?[]const shared_results.ResultContent.Item {
    const result = record.result orelse return null;
    var accumulator: shared_results.Accumulator = .{ .arena = arena };
    var first: usize = 0;
    for ([_]?shared_results.ResultContent{ record.yielded, result.content }) |maybe| {
        const value = maybe orelse continue;
        const hydrated = try hydrateContent(arena, source, value, first, record.content_artifacts);
        first += itemCount(value);
        switch (hydrated) {
            .text, .json => try accumulator.append(hydrated),
            .image => |image| if (image.data.len > 0) try accumulator.append(hydrated),
            .sequence => |items| for (items) |item| switch (item) {
                .text => |text| try accumulator.append(.{ .text = text }),
                .image => |image| if (image.data.len > 0) try accumulator.append(.{ .image = image }),
            },
        }
    }
    try accumulator.appendJob(result.job);
    return try accumulator.finish();
}

fn itemCount(value: shared_results.ResultContent) usize {
    return if (value == .sequence) value.sequence.len else 1;
}

/// The shared result of `record` with its images read from their files, or
/// null for a record without one. An image has no data when its file is
/// missing.
pub fn hydrateResult(
    arena: Allocator,
    source: ?ArtifactSource,
    record: *const ToolResult,
) Allocator.Error!?shared_results.Result {
    var result = record.result orelse return null;
    if (result.content) |value| {
        const first = if (record.yielded) |yielded| itemCount(yielded) else 0;
        result.content = try hydrateContent(arena, source, value, first, record.content_artifacts);
    }
    if (result.presentation) |*setting| switch (setting.*) {
        .hidden => {},
        .shown => |*shown| if (shown.body) |body| {
            var next_index: u32 = 0;
            shown.body = try hydrateToolResultPartsDepth(
                arena,
                if (source) |src| src.io else null,
                if (source) |src| src.dir else null,
                if (source) |src| src.session_id else "",
                body,
                record.artifacts,
                &next_index,
                0,
            );
        },
    };
    return result;
}

/// The summary and body that UIs display for a result.
pub const ResultView = struct {
    summary: content.Block = .{},
    body: content.Body = &.{},
};

/// Derives the view of the shared result of `record`, or returns null for a
/// record without one. An omitted body shows the yielded and final content. A hidden
/// presentation has an empty view.
pub fn viewResult(
    arena: Allocator,
    source: ?ArtifactSource,
    record: *const ToolResult,
) Allocator.Error!?ResultView {
    const result = (try hydrateResult(arena, source, record)) orelse return null;
    const shown: shared_results.Presentation = if (result.presentation) |setting| switch (setting) {
        .hidden => return .{},
        .shown => |shown| shown,
    } else .{};
    return .{
        .summary = shown.summary orelse .{},
        .body = if (shown.body) |body|
            try content.uiBody(arena, body)
        else
            try itemsBody(arena, try sharedItems(arena, source, record) orelse &.{}),
    };
}

fn itemsBody(arena: Allocator, items: []const shared_results.ResultContent.Item) Allocator.Error!content.Body {
    const parts = try arena.alloc(content.Part, items.len);
    for (parts, items) |*part, item| part.* = switch (item) {
        .text => |text| try content.plainPart(arena, text),
        .image => |image| try content.imagePart(arena, image.media_type, image.data, null),
    };
    return parts;
}

/// Reads the images of `value` from their files. `first` is the position of
/// the first item of `value` among the items that `artifacts` refer to.
fn hydrateContent(
    arena: Allocator,
    source: ?ArtifactSource,
    value: shared_results.ResultContent,
    first: usize,
    artifacts: []const ToolResult.ContentArtifact,
) Allocator.Error!shared_results.ResultContent {
    const src = source orelse return value;
    switch (value) {
        .text, .json => return value,
        .image => |image| {
            for (artifacts) |*artifact| {
                if (artifact.item == first) return .{ .image = try hydrateContentImage(arena, src, image, artifact) };
            }
            return value;
        },
        .sequence => |stored| {
            const items = try arena.dupe(shared_results.ResultContent.Item, stored);
            for (artifacts) |*artifact| {
                if (artifact.item < first or artifact.item - first >= items.len) continue;
                const item = &items[artifact.item - first];
                if (item.* != .image) continue;
                item.image = try hydrateContentImage(arena, src, item.image, artifact);
            }
            return .{ .sequence = items };
        },
    }
}

fn hydrateContentImage(
    arena: Allocator,
    source: ArtifactSource,
    image: content.Image,
    artifact: *const ToolResult.ContentArtifact,
) Allocator.Error!content.Image {
    const raw = (try readArtifactOrNull(
        arena,
        source.io,
        source.dir,
        source.session_id,
        artifact.file,
        content.max_image_bytes,
    )) orelse return image;
    const data = try arena.alloc(u8, std.base64.standard.Encoder.calcSize(raw.len));
    _ = std.base64.standard.Encoder.encode(data, raw);
    return .{ .media_type = artifact.mime, .data = data };
}

fn projectToolResultParts(
    arena: Allocator,
    source: ?ArtifactSource,
    parts: content.Body,
    artifacts: []const ToolResult.PartArtifact,
    next_index: *u32,
    text_out: *std.ArrayList(u8),
    images: *std.ArrayList(content.Image),
    depth: usize,
) Allocator.Error!void {
    if (depth >= content.max_depth) return;
    for (parts) |part| {
        const index = next_index.*;
        next_index.* +|= 1;
        if (!part.audience.model()) {
            if (part.parts.len > 0) next_index.* +|= countBodyParts(part.parts, depth + 1);
            continue;
        }
        const part_art: ?ToolResult.PartArtifact = for (artifacts) |art| {
            if (art.part == index) break art;
        } else null;
        var leaf = part;
        leaf.parts = &.{};
        const single = try content.projectForModel(arena, (&leaf)[0..1]);
        if (single.images.len > 0) {
            try images.appendSlice(arena, single.images);
        } else if (part_art) |art| {
            if (source) |src| {
                if (try readArtifactOrNull(
                    arena,
                    src.io,
                    src.dir,
                    src.session_id,
                    art.file,
                    content.max_image_bytes,
                )) |raw| {
                    const b64 = try arena.alloc(u8, std.base64.standard.Encoder.calcSize(raw.len));
                    _ = std.base64.standard.Encoder.encode(b64, raw);
                    try images.append(arena, .{ .media_type = art.mime, .data = b64 });
                }
            }
        } else {
            try text_out.appendSlice(arena, single.text);
        }
        if (part.parts.len > 0) {
            try projectToolResultParts(arena, source, part.parts, artifacts, next_index, text_out, images, depth + 1);
        }
    }
}

const HydratedAttachments = struct {
    occurrences: []const attachments.AttachmentOccurrence = &.{},
    payloads: []const attachments.AttachmentPayload = &.{},
};

fn hydrateUserAttachmentsArena(
    arena: Allocator,
    source: ?ArtifactSource,
    record: *const User,
) Allocator.Error!HydratedAttachments {
    if (record.occurrences.len == 0 and record.payloads.len == 0) {
        const images = try hydrateUserImagesArena(arena, source, record.images, record.artifacts);
        const built = try attachments.fromImages(arena, images);
        return .{ .occurrences = built.occurrences, .payloads = built.payloads };
    }
    if (record.payload_artifacts.len == 0 or source == null) {
        return .{ .occurrences = record.occurrences, .payloads = record.payloads };
    }
    const src = source orelse return .{ .occurrences = record.occurrences, .payloads = record.payloads };
    const payloads = try arena.dupe(attachments.AttachmentPayload, record.payloads);
    for (record.payload_artifacts) |art| {
        if (art.payload >= payloads.len) continue;
        const raw = (try readArtifactOrNull(
            arena,
            src.io,
            src.dir,
            src.session_id,
            art.file,
            content.max_image_bytes,
        )) orelse continue;
        const b64 = try arena.alloc(u8, std.base64.standard.Encoder.calcSize(raw.len));
        _ = std.base64.standard.Encoder.encode(b64, raw);
        switch (payloads[art.payload]) {
            .image => |*img| {
                img.media_type = art.mime;
                img.data = b64;
            },
            .reference => |*ref| switch (ref.content) {
                .image => |*img| {
                    img.media_type = art.mime;
                    img.data = b64;
                },
                .sequence => |items| {
                    const index = art.item orelse continue;
                    if (index >= items.len or items[index] != .image) continue;
                    const copy = try arena.dupe(shared_results.ResultContent.Item, items);
                    copy[index] = .{ .image = .{ .media_type = art.mime, .data = b64 } };
                    ref.content.sequence = copy;
                },
                .text, .json => {},
            },
            .paste => {},
        }
    }
    return .{ .occurrences = record.occurrences, .payloads = payloads };
}

/// Hydrates prompt occurrences and payloads on a `User` record into `gpa`.
/// Reads both new attachment payloads and legacy `images`/`artifacts` fields.
pub fn hydrateUserAttachments(
    gpa: Allocator,
    io: ?Io,
    dir: ?Io.Dir,
    session_id: []const u8,
    record: *const User,
) Allocator.Error!struct {
    occurrences: []const attachments.AttachmentOccurrence,
    payloads: []const attachments.AttachmentPayload,
} {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const source: ?ArtifactSource = if (io) |i|
        if (dir) |d| .{ .io = i, .dir = d, .session_id = session_id } else null
    else
        null;
    const hydrated = try hydrateUserAttachmentsArena(arena_state.allocator(), source, record);
    const occurrences = try attachments.dupeOccurrences(gpa, hydrated.occurrences);
    errdefer attachments.deinitOccurrences(gpa, occurrences);
    return .{
        .occurrences = occurrences,
        .payloads = try attachments.dupePayloads(gpa, hydrated.payloads),
    };
}

/// Hydrates image artifacts on a `User` record into owned base64 `content.Image`s.
pub fn hydrateUserImages(
    gpa: Allocator,
    io: ?Io,
    dir: ?Io.Dir,
    session_id: []const u8,
    record: *const User,
) Allocator.Error![]const content.Image {
    if (record.artifacts.len == 0 or io == null or dir == null) {
        return provider.dupeImages(gpa, record.images);
    }
    var out: std.ArrayList(content.Image) = .empty;
    errdefer {
        for (out.items) |img| {
            gpa.free(img.media_type);
            gpa.free(img.data);
        }
        out.deinit(gpa);
    }
    for (record.images) |img| {
        const media_type = try gpa.dupe(u8, img.media_type);
        errdefer gpa.free(media_type);
        const data = try gpa.dupe(u8, img.data);
        errdefer gpa.free(data);
        try out.append(gpa, .{ .media_type = media_type, .data = data });
    }
    for (record.artifacts) |art| {
        const raw = (try readArtifactOrNull(
            gpa,
            io.?, // lint-ignore: J011 -- guarded by `io == null` check above
            dir.?, // lint-ignore: J011 -- guarded by `dir == null` check above
            session_id,
            art.file,
            content.max_image_bytes,
        )) orelse continue;
        defer gpa.free(raw);
        const media_type = try gpa.dupe(u8, art.mime);
        errdefer gpa.free(media_type);
        const b64 = try gpa.alloc(u8, std.base64.standard.Encoder.calcSize(raw.len));
        errdefer gpa.free(b64);
        _ = std.base64.standard.Encoder.encode(b64, raw);
        try out.append(gpa, .{ .media_type = media_type, .data = b64 });
    }
    return out.toOwnedSlice(gpa);
}

/// Hydrates image artifacts on a `ToolResult` record into a UI-ready body slice.
pub fn hydrateToolResultParts(
    gpa: Allocator,
    io: ?Io,
    dir: ?Io.Dir,
    session_id: []const u8,
    record: *const ToolResult,
) Allocator.Error![]content.Part {
    var next_index: u32 = 0;
    return hydrateToolResultPartsDepth(gpa, io, dir, session_id, record.parts, record.artifacts, &next_index, 0);
}

fn hydrateToolResultPartsDepth(
    gpa: Allocator,
    io: ?Io,
    dir: ?Io.Dir,
    session_id: []const u8,
    source_parts: content.Body,
    artifacts: []const ToolResult.PartArtifact,
    next_index: *u32,
    depth: usize,
) Allocator.Error![]content.Part {
    if (source_parts.len == 0 or depth >= content.max_depth) return &.{};
    var parts: std.ArrayList(content.Part) = .empty;
    errdefer {
        for (parts.items) |p| deep.deinit(gpa, p);
        parts.deinit(gpa);
    }
    for (source_parts) |part| {
        const index = next_index.*;
        next_index.* +|= 1;
        if (!part.audience.ui()) {
            if (part.parts.len > 0) next_index.* +|= countBodyParts(part.parts, depth + 1);
            continue;
        }
        var entries: std.ArrayList(content.Bundle.Entry) = .empty;
        errdefer {
            for (entries.items) |e| {
                gpa.free(e.mime);
                e.value.deinit(gpa);
            }
            entries.deinit(gpa);
        }
        for (part.bundle.entries) |entry| {
            const mime = try gpa.dupe(u8, entry.mime);
            errdefer gpa.free(mime);
            const value = try entry.value.dupe(gpa);
            errdefer value.deinit(gpa);
            try entries.append(gpa, .{ .mime = mime, .value = value });
        }
        if (io != null and dir != null) {
            for (artifacts) |art| {
                if (art.part != index) continue;
                const raw = (try readArtifactOrNull(
                    gpa,
                    io.?, // lint-ignore: J011 -- guarded by `io != null` check above
                    dir.?, // lint-ignore: J011 -- guarded by `dir != null` check above
                    session_id,
                    art.file,
                    content.max_image_bytes,
                )) orelse continue;
                defer gpa.free(raw);
                const mime = try gpa.dupe(u8, art.mime);
                errdefer gpa.free(mime);
                const b64 = try gpa.alloc(u8, std.base64.standard.Encoder.calcSize(raw.len));
                errdefer gpa.free(b64);
                _ = std.base64.standard.Encoder.encode(b64, raw);
                try entries.append(gpa, .{ .mime = mime, .value = .{ .text = b64 } });
            }
        }
        const children = if (part.parts.len > 0)
            try hydrateToolResultPartsDepth(gpa, io, dir, session_id, part.parts, artifacts, next_index, depth + 1)
        else
            &.{};
        errdefer content.deinitBody(gpa, children);
        if (entries.items.len == 0 and part.heading() == null and part.actions.len == 0 and children.len == 0) {
            content.deinitBody(gpa, children);
            for (entries.items) |e| {
                gpa.free(e.mime);
                e.value.deinit(gpa);
            }
            entries.deinit(gpa);
            continue;
        }
        try parts.ensureUnusedCapacity(gpa, 1);
        var head = part;
        head.audience = .both;
        head.bundle = .{};
        head.parts = &.{};
        var owned = try head.dupe(gpa);
        errdefer owned.deinit(gpa);
        owned.bundle = .{ .entries = try entries.toOwnedSlice(gpa) };
        owned.parts = children;
        parts.appendAssumeCapacity(owned);
    }
    return parts.toOwnedSlice(gpa);
}

/// `time` is in Unix milliseconds.
pub fn user(self: *Journal, prompt: provider.Prompt, time: i64) Error!u32 {
    return self.userWithArtifacts(prompt, &.{}, time);
}

/// Appends a `user` prompt whose legacy images may be externalized to `<session>/artifacts/`.
pub fn userWithArtifacts(
    self: *Journal,
    prompt: provider.Prompt,
    artifacts: []const Display.Artifact,
    time: i64,
) Error!u32 {
    return self.appendRecord(.user, User{
        .id = self.next_id,
        .parent = self.leaf,
        .time = time,
        .text = prompt.text,
        .medium = prompt.medium,
        .typed = prompt.typed,
        .occurrences = if (artifacts.len > 0) &.{} else prompt.occurrences,
        .payloads = if (artifacts.len > 0) &.{} else prompt.payloads,
        .artifacts = artifacts,
    });
}

/// Appends a `user` prompt whose image payloads may be externalized to `<session>/artifacts/`.
pub fn userWithPayloadArtifacts(
    self: *Journal,
    prompt: provider.Prompt,
    payloads_on_disk: []const attachments.AttachmentPayload,
    payload_artifacts: []const PayloadArtifact,
    time: i64,
) Error!u32 {
    return self.appendRecord(.user, User{
        .id = self.next_id,
        .parent = self.leaf,
        .time = time,
        .text = prompt.text,
        .medium = prompt.medium,
        .typed = prompt.typed,
        .occurrences = prompt.occurrences,
        .payloads = if (payload_artifacts.len > 0) payloads_on_disk else prompt.payloads,
        .payload_artifacts = payload_artifacts,
    });
}

/// Appends an assistant reply for `model`. `shown` carries per-call UI
/// display metadata in call order (null or out-of-range means none).
/// `time` is in Unix milliseconds.
pub fn assistant(
    self: *Journal,
    model: []const u8,
    reply: provider.Assistant,
    shown: []const ?Assistant.Shown,
    time: i64,
) Error!u32 {
    return self.appendRecord(.assistant, .{
        .type = "assistant",
        .id = self.next_id,
        .parent = self.leaf,
        .time = time,
        .model = model,
        .text = reply.text,
        .thinking = reply.thinking,
        .calls = Calls{ .made = reply.tool_calls, .shown = shown },
        .state = reply.state,
    });
}

/// Records a tool result. `parts` holds what the model reads and what a UI
/// shows, as `content.splitForModel` builds it. `time` is in Unix milliseconds.
pub fn toolResult(
    self: *Journal,
    call_id: []const u8,
    is_error: bool,
    summary: content.Block,
    parts: content.Body,
    time: i64,
) Error!u32 {
    return self.toolResultWithArtifacts(call_id, is_error, summary, parts, &.{}, time, null, "");
}

pub const ToolCallInput = struct {
    call_id: []const u8,
    parent_call_id: ?[]const u8 = null,
    name: []const u8,
    args: []const u8 = "",
    shown: ?Assistant.Shown = .nothing,
    time: i64,
};

pub fn toolCallRecord(self: *Journal, entry: *const ToolCallInput) Error!u32 {
    return self.appendRecord(.tool_call, ToolCall{
        .id = self.next_id,
        .parent = self.leaf,
        .time = entry.time,
        .call_id = entry.call_id,
        .parent_call_id = entry.parent_call_id,
        .name = entry.name,
        .args = entry.args,
        .shown = entry.shown,
    });
}

pub const ToolResultInput = struct {
    call_id: []const u8,
    parent_call_id: ?[]const u8 = null,
    is_error: bool,
    summary: content.Block = .{},
    parts: content.Body = &.{},
    artifacts: []const ToolResult.PartArtifact = &.{},
    time: i64,
    elapsed_ms: ?u64 = null,
    details: []const u8 = "",
    /// Replaces `summary`, `parts`, and `details`.
    result: ?shared_results.Result = null,
    /// Content that the tool yielded before `result`.
    yielded: ?shared_results.ResultContent = null,
    content_artifacts: []const ToolResult.ContentArtifact = &.{},
};

pub fn toolResultRecord(self: *Journal, entry: *const ToolResultInput) Error!u32 {
    return self.appendRecord(.tool_result, ToolResult{
        .id = self.next_id,
        .parent = self.leaf,
        .time = entry.time,
        .call_id = entry.call_id,
        .parent_call_id = entry.parent_call_id,
        .is_error = entry.is_error,
        .summary = entry.summary,
        .parts = entry.parts,
        .artifacts = entry.artifacts,
        .elapsed_ms = entry.elapsed_ms,
        .details = .{ .text = entry.details },
        .result = entry.result,
        .yielded = entry.yielded,
        .content_artifacts = entry.content_artifacts,
    });
}

/// Records a tool result whose binary image entries may be externalized to
/// `<session>/artifacts/`. `time` is in Unix milliseconds.
pub fn toolResultWithArtifacts(
    self: *Journal,
    call_id: []const u8,
    is_error: bool,
    summary: content.Block,
    parts: content.Body,
    artifacts: []const ToolResult.PartArtifact,
    time: i64,
    elapsed_ms: ?u64,
    details: []const u8,
) Error!u32 {
    return self.toolResultRecord(&.{
        .call_id = call_id,
        .is_error = is_error,
        .summary = summary,
        .parts = parts,
        .artifacts = artifacts,
        .time = time,
        .elapsed_ms = elapsed_ms,
        .details = details,
    });
}

pub fn selection(self: *Journal, model: []const u8, level: protocol.Level) Error!void {
    _ = try self.appendRecord(
        .selection,
        Selection{ .id = self.next_id, .parent = self.leaf, .time = self.now(), .model = model, .level = level },
    );
}

/// Records that the agent works in `cwd` from here on. Before the first
/// record of a journal whose file waits for it, it changes the header
/// instead, so that an empty session still has no file.
pub fn changeDir(self: *Journal, cwd: []const u8) Error!void {
    {
        const guard = self.storage.lock(self.io);
        defer guard.unlock(self.io);
        if (guard.value.* == .pending) {
            const pending = &guard.value.pending;
            const owned = pending.gpa.dupe(u8, cwd) catch return error.WriteFailed;
            pending.gpa.free(pending.cwd);
            pending.cwd = owned;
            return;
        }
    }
    _ = try self.appendRecord(.cwd, Cwd{ .id = self.next_id, .parent = self.leaf, .time = self.now(), .cwd = cwd });
}

/// Records the agent's title. An empty string clears it. Before the first
/// record of a deferred journal, stores the title without creating the file.
pub fn setTitle(self: *Journal, text: []const u8) Error!void {
    {
        const guard = self.storage.lock(self.io);
        defer guard.unlock(self.io);
        if (guard.value.* == .pending) {
            const pending = &guard.value.pending;
            const owned: ?[]u8 = if (text.len > 0)
                (pending.gpa.dupe(u8, text) catch return error.WriteFailed)
            else
                null;
            if (pending.title) |old| pending.gpa.free(old);
            pending.title = owned;
            return;
        }
    }
    _ = try self.appendRecord(
        .title,
        Title{ .id = self.next_id, .parent = self.leaf, .time = self.now(), .title = text },
    );
}

/// Records the transcription model that the user chose. An empty name records
/// automatic selection. A deferred journal stores it without creating the file.
pub fn setTranscriptionModel(self: *Journal, model: []const u8) Error!void {
    {
        const guard = self.storage.lock(self.io);
        defer guard.unlock(self.io);
        if (guard.value.* == .pending) {
            const pending = &guard.value.pending;
            replaceOwned(pending.gpa, &pending.transcription_model, model) catch return error.WriteFailed;
            return;
        }
    }
    _ = try self.appendRecord(.transcription_model, TranscriptionModel{
        .id = self.next_id,
        .parent = self.leaf,
        .time = self.now(),
        .model = model,
    });
}

/// Records a persisted variable update in `scope`, or clears `name` when `value_json` is null.
pub fn setVar(self: *Journal, scope: Var.Scope, name: []const u8, value_json: ?[]const u8) Error!void {
    {
        const guard = self.storage.lock(self.io);
        defer guard.unlock(self.io);
        if (guard.value.* == .pending) {
            const pending = &guard.value.pending;
            putVarEntry(pending.gpa, pending.vars.getPtr(scope), name, value_json orelse "") catch
                return error.WriteFailed;
            return;
        }
    }
    _ = try self.appendRecord(.@"var", Var{
        .id = self.next_id,
        .parent = self.leaf,
        .time = self.now(),
        .scope = scope,
        .name = name,
        .value = .{ .text = value_json orelse "" },
    });
}

pub fn compaction(
    self: *Journal,
    summary: []const u8,
    kept: usize,
    tokens_before: u64,
    tokens_after: u64,
    model: []const u8,
    elapsed_ms: ?u64,
) Error!u32 {
    return self.appendRecord(.compaction, Compaction{
        .id = self.next_id,
        .parent = self.leaf,
        .time = self.now(),
        .summary = summary,
        .kept = @intCast(kept),
        .tokens_before = tokens_before,
        .tokens_after = tokens_after,
        .model = model,
        .elapsed_ms = elapsed_ms,
    });
}

pub fn appendPost(self: *Journal, entry: Post, time: i64) Error!u32 {
    return self.appendRecord(.post, Post{
        .id = self.next_id,
        .parent = self.leaf,
        .time = time,
        .name = entry.name,
        .text = entry.text,
        .data = entry.data,
        .result = entry.result,
        .visibility = entry.visibility,
        .origin = entry.origin,
        .from = entry.from,
    });
}

pub fn usage(self: *Journal, model: []const u8, used: provider.Usage) Error!void {
    return self.writeUsage(model, used, false, null);
}

pub fn writeUsage(
    self: *Journal,
    model: []const u8,
    used: provider.Usage,
    step: bool,
    usd: ?f64,
) Error!void {
    return self.appendUsage(model, used, if (step) .step else .auxiliary, usd, self.now());
}

/// Records the usage of a request outside a step that ended at `time`.
pub fn auxiliaryUsage(self: *Journal, model: []const u8, used: provider.Usage, usd: ?f64, time: i64) Error!void {
    return self.appendUsage(model, used, .auxiliary, usd, time);
}

fn appendUsage(
    self: *Journal,
    model: []const u8,
    used: provider.Usage,
    source: @FieldType(Usage, "source"),
    usd: ?f64,
    time: i64,
) Error!void {
    _ = try self.appendRecord(.usage, Usage{
        .source = source,
        .cost_usd = usd,
        .id = self.next_id,
        .parent = self.leaf,
        .time = time,
        .model = model,
        .input = used.input,
        .output = used.output,
        .cache_read = used.cache_read,
        .cache_write = used.cache_write,
    });
}

pub fn restart(
    self: *Journal,
    resume_turn: bool,
    restart_id: ?u64,
    jobs: []const Restart.Job,
) Error!void {
    _ = try self.appendRecord(.restart, Restart{
        .id = self.next_id,
        .parent = self.leaf,
        .time = self.now(),
        .@"resume" = resume_turn,
        .restart_id = restart_id,
        .jobs = jobs,
    });
}

/// Whether records with `tag` belong to the transcript.
pub fn isTranscriptTag(tag: std.meta.Tag(Record)) bool {
    return switch (tag) {
        .user, .assistant, .tool_call, .tool_result, .event, .post, .display, .compaction => true,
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

fn isShownTranscriptRecord(comptime tag: std.meta.Tag(Record), value: anytype) bool {
    if (comptime !isTranscriptTag(tag)) return false;
    return switch (tag) {
        .post => value.isShown(),
        .event => eventPost(value).isShown(),
        .tool_call => if (value.shown) |shown| shown != .nothing else true,
        else => true,
    };
}

/// Returns the next record id published by the journal writer. Safe from any task.
pub fn publishedNextId(self: *const Journal) u32 {
    return self.next_id_atomic.load(.acquire);
}

fn appendRecord(self: *Journal, comptime tag: std.meta.Tag(Record), value: anytype) Error!u32 {
    if (write_guard_enabled) {
        std.debug.assert(!self.write_active.swap(true, .acq_rel));
    }
    defer if (write_guard_enabled) {
        self.write_active.store(false, .release);
    };
    const state = blk: {
        const guard = self.storage.lock(self.io);
        defer guard.unlock(self.io);
        break :blk std.meta.activeTag(guard.value.*);
    };
    if (state == .pending) try self.materialize();
    if (state == .compressed) try self.inflateCompressed();
    if (tag == .tool_result) std.debug.assert(value.yielded == null or value.result != null);
    const newer = switch (tag) {
        .tool_result => value.result != null,
        .tool_call => value.shown == null or omitsDisplay(value.shown),
        .assistant => for (value.calls.shown) |shown| {
            if (omitsDisplay(shown)) break true;
        } else false,
        else => false,
    };
    if (newer) try self.requireVersion(shared_result_version);
    var record = value;
    record.id = self.next_id;
    record.parent = self.leaf;
    try self.write(record);
    const id = self.next_id;
    self.leaf = id;
    self.next_id += 1;
    self.next_id_atomic.store(self.next_id, .release);
    if (isShownTranscriptRecord(tag, value)) {
        self.last_transcript_id = id;
    }
    return id;
}

/// Whether only version 2 readers accept `shown`.
fn omitsDisplay(shown: ?Assistant.Shown) bool {
    return switch (shown orelse return false) {
        .nothing => false,
        .view => |view| view.summary == null or view.body == null,
    };
}

/// Raises the version in the header to at least `needed` and syncs it, so that
/// a build that cannot read the next record refuses the whole file.
fn requireVersion(self: *Journal, needed: u8) Error!void {
    comptime std.debug.assert(version <= 9);
    if (self.known_version >= needed) return;
    const prefix = "{\"type\":\"session\",\"version\":";
    const guard = self.storage.lock(self.io);
    defer guard.unlock(self.io);
    var start: [prefix.len + 2]u8 = undefined;
    switch (guard.value.*) {
        .memory => |*mem| {
            const written = mem.writer.written();
            if (written.len < start.len) return error.WriteFailed;
            @memcpy(&start, written[0..start.len]);
        },
        .open => |file| {
            const len = file.readPositionalAll(self.io, &start, 0) catch return error.WriteFailed;
            if (len < start.len) return error.WriteFailed;
        },
        .closed, .pending, .compressed => return error.WriteFailed,
    }
    if (!std.mem.startsWith(u8, &start, prefix) or start[prefix.len + 1] != ',') return error.WriteFailed;
    const found = std.fmt.charToDigit(start[prefix.len], 10) catch return error.WriteFailed;
    const digit = [1]u8{'0' + @max(found, needed)};
    switch (guard.value.*) {
        .memory => |*mem| mem.writer.written()[prefix.len] = digit[0],
        .open => |file| {
            if (found < needed) {
                file.writePositionalAll(self.io, &digit, prefix.len) catch return error.WriteFailed;
            }
            file.sync(self.io) catch return error.WriteFailed;
        },
        .closed, .pending, .compressed => return error.WriteFailed,
    }
    self.known_version = @max(found, needed);
}

fn materialize(self: *Journal) Error!void {
    return self.materializeWith(writePendingHeader);
}

fn writePendingHeader(self: *Journal, pending: *const Pending, out: *Io.Writer) Error!void {
    try writeLine(out, Header{
        .type = "session",
        .version = first_version,
        .id = &pending.id,
        .cwd = pending.cwd,
        .time = pending.time,
    });
    try writePendingState(pending, self.now(), &self.next_id, &self.leaf, out);
    self.next_id_atomic.store(self.next_id, .release);
}

fn writePendingState(pending: *const Pending, time: i64, next_id: *u32, leaf: *?u32, out: *Io.Writer) Error!void {
    if (pending.title) |t| {
        try writeLine(out, Title{ .id = next_id.*, .parent = leaf.*, .time = time, .title = t });
        leaf.* = next_id.*;
        next_id.* += 1;
    }
    if (pending.transcription_model) |model| {
        try writeLine(out, TranscriptionModel{ .id = next_id.*, .parent = leaf.*, .time = time, .model = model });
        leaf.* = next_id.*;
        next_id.* += 1;
    }
    for (std.enums.values(Var.Scope)) |scope| {
        var it = pending.vars.getPtrConst(scope).iterator();
        while (it.next()) |entry| {
            try writeLine(out, Var{
                .id = next_id.*,
                .parent = leaf.*,
                .time = time,
                .scope = scope,
                .name = entry.key_ptr.*,
                .value = .{ .text = entry.value_ptr.* },
            });
            leaf.* = next_id.*;
            next_id.* += 1;
        }
    }
}

fn materializeWith(
    self: *Journal,
    comptime write_header: fn (*Journal, *const Pending, *Io.Writer) Error!void,
) Error!void {
    const target = blk: {
        const guard = self.storage.lock(self.io);
        defer guard.unlock(self.io);
        break :blk switch (guard.value.*) {
            .pending => |p| .{ .dir = p.dir, .id = p.id },
            else => return,
        };
    };
    var name_buffer: [id_len + extension.len]u8 = undefined;
    const name = fileName(&name_buffer, &target.id) catch return error.WriteFailed;
    const file = target.dir.createFile(
        self.io,
        name,
        .{
            .exclusive = true,
            .read = true,
            .lock = .exclusive,
            .lock_nonblocking = true,
            .permissions = private_file,
        },
    ) catch return error.WriteFailed;
    errdefer {
        file.close(self.io);
        target.dir.deleteFile(self.io, name) catch {};
    }
    var pending = blk: {
        const guard = self.storage.lock(self.io);
        defer guard.unlock(self.io);
        var pending = guard.value.pending;
        var writer = file.writer(self.io, &self.buffer);
        writer.pos = 0;
        try write_header(self, &pending, &writer.interface);
        file.sync(self.io) catch return error.WriteFailed;
        syncParents(self.io, target.dir, name) catch return error.WriteFailed;
        const pos = writer.pos;
        guard.value.* = .{ .open = file };
        self.file_writer = file.writer(self.io, &self.buffer);
        self.file_writer.pos = pos;
        break :blk pending;
    };
    pending.deinit();
}

fn write(self: *Journal, value: anytype) Error!void {
    const span = trace.begin("session.write");
    defer span.end();
    const open_file = blk: {
        const guard = self.storage.lock(self.io);
        defer guard.unlock(self.io);
        switch (guard.value.*) {
            .memory => |*mem| return writeLine(&mem.writer.writer, value),
            .open => |file| break :blk file,
            .closed, .pending, .compressed => return error.WriteFailed,
        }
    };
    try writeLine(&self.file_writer.interface, value);
    open_file.sync(self.io) catch return error.WriteFailed;
}

/// Makes the directory entries on the way to `path` durable, from the
/// deepest directory up to `dir`.
fn syncParents(io: Io, dir: Io.Dir, path: []const u8) !void {
    if (builtin.os.tag == .windows) return;
    var parent = Io.Dir.path.dirname(path);
    while (parent) |sub| : (parent = Io.Dir.path.dirname(sub)) try syncDir(io, dir, sub);
    try syncDir(io, dir, ".");
}

fn syncDir(io: Io, dir: Io.Dir, path: []const u8) !void {
    const file = try dir.openFile(io, path, .{ .allow_directory = true });
    defer file.close(io);
    try file.sync(io);
}

fn writeLine(out: *Io.Writer, value: anytype) Error!void {
    const options: std.json.Stringify.Options = if (@TypeOf(value) == Header)
        .{ .emit_null_optional_fields = false }
    else
        .{};
    std.json.Stringify.value(value, options, out) catch return error.WriteFailed;
    out.writeByte('\n') catch return error.WriteFailed;
    out.flush() catch return error.WriteFailed;
}

fn now(self: *const Journal) i64 {
    return Io.Timestamp.now(self.io, .real).toMilliseconds();
}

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

/// The creation time that starts `id`, in milliseconds since the Unix epoch, or null if `id` does not start
/// with a valid time. The rest of `id` is not checked.
pub fn createdMs(id: []const u8) ?i64 {
    if (id.len != id_len or id[8] != 'T') return null;
    const year = std.fmt.parseInt(u32, id[0..4], 10) catch return null;
    const month = std.fmt.parseInt(u32, id[4..6], 10) catch return null;
    const day = std.fmt.parseInt(u32, id[6..8], 10) catch return null;
    const hour = std.fmt.parseInt(u32, id[9..11], 10) catch return null;
    const minute = std.fmt.parseInt(u32, id[11..13], 10) catch return null;
    const second = std.fmt.parseInt(u32, id[13..15], 10) catch return null;
    if (year < 1970 or month < 1 or month > 12 or day < 1) return null;

    const march_year = if (month <= 2) year - 1 else year;
    const march_month = (month + 9) % 12;
    const leap_days = march_year / 4 - march_year / 100 + march_year / 400;
    const days = 365 * march_year + leap_days + (153 * march_month + 2) / 5 + day - 1 - 719_468;
    const seconds = @as(i64, days) * std.time.s_per_day + hour * 3600 + minute * 60 + second;
    if (!std.mem.eql(u8, idAt(seconds, @splat(0))[0..16], id[0..16])) return null;
    return seconds * std.time.ms_per_s;
}

/// The longest header that `Journal.create` writes: JSON escapes a byte of
/// the cwd as at most 6 bytes.
pub const max_header_len = ("{\"type\":\"session\",\"version\":4294967295,\"id\":\"\",\"cwd\":\"\"," ++
    "\"time\":-9223372036854775808}\n").len +
    id_len + 6 * Io.Dir.max_path_bytes;

const testing = std.testing;

fn plainParts(comptime text: []const u8) [1]content.Part {
    return .{.{ .bundle = .{ .entries = &.{.{ .mime = content.mime_plain, .value = .{ .text = text } }} } }};
}

fn toolCall(id: []const u8, name: []const u8, args_json: []const u8) provider.ToolCall {
    return .{ .id = id, .name = name, .args_json = args_json };
}

const test_id = "20260102T030405-0123abcd";

fn expectHistory(expected: []const Message, actual: []const Message) !void {
    try testing.expectEqualDeep(expected, actual);
}

fn readSession(gpa: Allocator, io: Io, dir: Io.Dir) ![]u8 {
    return dir.readFileAlloc(io, test_id ++ extension, gpa, .limited(1 << 20));
}

test "a session that was written loads with the same history, selection and totals" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const call = toolCall("call-1", "read", "{\"path\":\"a\"}");

    var journal: Journal = undefined;
    try journal.create(testing.io, tmp.dir, test_id, "/work");
    try journal.selection("kimi-k2.6", .high);
    _ = try journal.user(.{ .text = "read \"a\"\nplease" }, 0);
    try journal.usage("kimi-k2.6", .{ .input = 1_000_000, .output = 10, .cache_read = 5 });
    _ = try journal.assistant(
        "kimi-k2.6",
        .{
            .text = "ok",
            .thinking = "hm",
            .tool_calls = &.{call},
            .state = .{ .shape = .anthropic_messages, .model = "p/m", .json = "[{\"type\":\"thinking\"}]" },
        },
        &.{},
        0,
    );
    _ = try journal.toolResult(
        "call-1",
        false,
        .{ .text = "1 line" },
        &.{
            .{
                .bundle = .{ .entries = &.{
                    .{ .mime = content.mime_plain, .value = .{ .text = "content" } },
                    .{
                        .mime = content.mime_segments,
                        .value = .{ .segments = .{
                            .text = "content",
                            .runs = &.{.{ .start = 0, .len = 7, .style = .{ .bold = true } }},
                        } },
                    },
                } },
            },
            .{
                .audience = .model_only,
                .bundle = .{ .entries = &.{.{ .mime = "image/png", .value = .{ .text = "iVBO" } }} },
            },
        },
        0,
    );
    try journal.changeDir("/elsewhere");
    try journal.selection("gpt-oss-120b", .low);
    try journal.changeDir("/other");
    try journal.usage("gpt-oss-120b", .{ .input = 2_000_000 });
    try journal.usage("gone", .{ .input = 3 });
    _ = try journal.assistant("gpt-oss-120b", .{ .text = "done", .tool_calls = &.{} }, &.{}, 0);
    _ = try journal.appendPost(.{
        .id = 0,
        .parent = null,
        .time = 0,
        .name = "job_end",
        .text = "job 1 ended",
        .visibility = .agent,
        .origin = .jig,
    }, 0);
    journal.close();

    var reopened: Journal = undefined;
    const loaded = try reopened.open(testing.allocator, testing.io, tmp.dir, test_id, null);
    defer loaded.deinit(testing.allocator);
    defer reopened.close();

    try testing.expectEqualStrings(test_id, loaded.id);
    try testing.expectEqualSlices(u32, &.{ 1, 3, 4, 10, 11 }, loaded.history.items(.id));
    try expectHistory(&.{
        .{ .user = .{ .text = "read \"a\"\nplease" } },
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
        .{ .post = .{ .name = "job_end", .text = "job 1 ended" } },
    }, loaded.history.items(.message));
    try testing.expectEqual(0, loaded.added);
    try testing.expectEqualStrings("gpt-oss-120b", loaded.selection.?.model);
    try testing.expectEqual(protocol.Level.low, loaded.selection.?.level);
    try testing.expectEqualStrings("/other", loaded.cwd.?);
    try testing.expectEqual(3, loaded.used.map.count());
    try testing.expectEqual(
        provider.Usage{ .input = 1_000_000, .output = 10, .cache_read = 5 },
        loaded.used.map.get("kimi-k2.6").?,
    );
    try testing.expectEqual(
        provider.Usage{ .input = 3_000_003, .output = 10, .cache_read = 5 },
        meter.totalOf(loaded.used),
    );
}

test "prompt records from an agent and event records load and read as posts" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const text =
        \\{"type":"session","version":1,"id":"20260102T030405-0123abcd","cwd":"/work","time":0}
        \\{"type":"user","id":0,"parent":null,"time":0,"text":"go"}
        \\{"type":"user","id":1,"parent":0,"time":0,"text":"again","from":"s/2"}
        \\{"type":"event","id":2,"parent":1,"time":0,"source":"bash","text":"job 1 ended","visible":false}
        \\{"type":"event","id":3,"parent":2,"time":0,"source":"user","text":"interrupted","visible":true}
        \\
    ;
    var loaded = try parse(testing.allocator, text);
    defer loaded.deinit(testing.allocator);
    try expectHistory(&.{
        .{ .user = .{ .text = "go" } },
        .{ .post = .{ .text = "again", .from = "s/2" } },
        .{ .post = .{ .name = "bash", .text = "job 1 ended" } },
        .{ .post = .{ .name = "user", .text = "interrupted" } },
    }, loaded.history.items(.message));

    const snaps = try branchSnapshots(arena, text, null, false, null);
    try testing.expectEqualStrings("go", snaps[0].body.user.text);
    try testing.expectEqualStrings("again", snaps[1].body.post.text);
    try testing.expectEqual(Post.Origin.agent, snaps[1].body.post.origin);
    try testing.expectEqualStrings("s/2", snaps[1].body.post.from);
    try testing.expectEqualStrings("job 1 ended", snaps[2].body.post.text);
    try testing.expectEqual(Post.Origin.jig, snaps[2].body.post.origin);
    try testing.expectEqual(Post.Visibility.agent, snaps[2].body.post.visibility);
    try testing.expectEqual(Post.Visibility.both, snaps[3].body.post.visibility);
}

test "reopened session continues appending to one parent chain" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    var journal: Journal = undefined;
    try journal.create(testing.io, tmp.dir, test_id, "/work");
    _ = try journal.user(.{ .text = "one" }, 0);
    _ = try journal.assistant("fake", .{ .text = "first", .tool_calls = &.{} }, &.{}, 0);
    journal.close();

    {
        var again: Journal = undefined;
        const loaded = try again.open(testing.allocator, testing.io, tmp.dir, test_id, null);
        defer loaded.deinit(testing.allocator);
        defer again.close();
        _ = try again.user(.{ .text = "two" }, 0);
    }

    const text = try readSession(testing.allocator, testing.io, tmp.dir);
    defer testing.allocator.free(text);
    const loaded = try parse(testing.allocator, text);
    defer loaded.deinit(testing.allocator);
    try expectHistory(&.{
        .{ .user = .{ .text = "one" } },
        .{ .assistant = .{ .text = "first", .tool_calls = &.{} } },
        .{ .user = .{ .text = "two" } },
    }, loaded.history.items(.message));
    try testing.expectEqual(2, loaded.leaf.?);
    try testing.expect(std.mem.find(u8, text, "\"id\":2,\"parent\":1,") != null);
    try testing.expectEqual(null, loaded.selection);
    try testing.expectEqual(null, loaded.cwd);
}

test "compaction replaces earlier messages with summary and subsequent ones replace it" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    var journal: Journal = undefined;
    try journal.create(testing.io, tmp.dir, test_id, "/work");
    _ = try journal.user(.{ .text = "one" }, 0);
    _ = try journal.assistant("fake", .{ .text = "first", .tool_calls = &.{} }, &.{}, 0);
    _ = try journal.user(.{ .text = "two" }, 0);
    _ = try journal.compaction("about one", 1, 900, 30, "p/m", 12_000);
    _ = try journal.assistant("fake", .{ .text = "second", .tool_calls = &.{} }, &.{}, 0);
    {
        const text = try readSession(testing.allocator, testing.io, tmp.dir);
        defer testing.allocator.free(text);
        const loaded = try parse(testing.allocator, text);
        defer loaded.deinit(testing.allocator);
        try testing.expectEqualSlices(u32, &.{ 3, 2, 4 }, loaded.history.items(.id));
        try expectHistory(&.{
            .{ .summary = "about one" },
            .{ .user = .{ .text = "two" } },
            .{ .assistant = .{ .text = "second", .tool_calls = &.{} } },
        }, loaded.history.items(.message));

        var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const full = try branchEntries(arena, text, null, false);
        try testing.expectEqual(5, full.len);
        try testing.expectEqual(@as(u32, 0), full[0].id);
        try testing.expectEqualStrings("one", full[0].message.user.text);
        try testing.expectEqual(@as(u32, 3), full[3].id);
        try testing.expectEqualStrings("about one", full[3].message.summary);
        try testing.expectEqual(@as(u32, 4), full[4].id);

        const view = try branchEntries(arena, text, null, true);
        try testing.expectEqual(3, view.len);
        try testing.expectEqual(@as(u32, 3), view[0].id);
        try testing.expectEqual(@as(u32, 2), view[1].id);
        try testing.expectEqual(@as(u32, 4), view[2].id);

        const earlier = try branchEntries(arena, text, 2, true);
        try testing.expectEqual(3, earlier.len);
        try testing.expectEqual(@as(u32, 0), earlier[0].id);
        try testing.expectEqual(@as(u32, 1), earlier[1].id);
        try testing.expectEqual(@as(u32, 2), earlier[2].id);
    }
    _ = try journal.compaction("about all", 0, 400, 10, "p/m", null);
    journal.close();

    const text = try readSession(testing.allocator, testing.io, tmp.dir);
    defer testing.allocator.free(text);
    const loaded = try parse(testing.allocator, text);
    defer loaded.deinit(testing.allocator);
    try testing.expectEqualSlices(u32, &.{5}, loaded.history.items(.id));
    try expectHistory(&.{.{ .summary = "about all" }}, loaded.history.items(.message));
}

test "a session opens when a compaction dropped its damaged messages, but not when it kept them" {
    const header = "{\"type\":\"session\",\"version\":1,\"id\":\"" ++ test_id ++ "\",\"cwd\":\"/\",\"time\":0}\n";
    const prompt = "{\"type\":\"user\",\"id\":0,\"parent\":null,\"time\":1,\"text\":\"one\"}\n";
    const reply = "{\"type\":\"assistant\",\"id\":1,\"parent\":0,\"time\":2,\"model\":\"m\",\"text\":\"\"," ++
        "\"calls\":[{\"id\":\"c1\",\"name\":\"bash\",\"args\":\"{}\"}]}\n";
    const damaged_reply = "{\"type\":\"assistant\",\"id\":1,\"parent\":0,\"time\":2,\"model\":\"m\",\"text\":7}\n";
    const damaged_result = "{\"type\":\"tool_result\",\"id\":2,\"parent\":1,\"time\":3,\"call_id\":\"c1\"," ++
        "\"is_error\":false,\"parts\":7}\n";
    const compaction_start = "{\"type\":\"compaction\",\"id\":3,\"parent\":2,\"time\":4,\"summary\":\"s\",\"kept\":";
    const compaction_end = ",\"tokens_before\":1,\"tokens_after\":1,\"model\":\"m\"}\n";

    const dropped = try parse(
        testing.allocator,
        header ++ prompt ++ damaged_reply ++ damaged_result ++ compaction_start ++ "0" ++ compaction_end,
    );
    defer dropped.deinit(testing.allocator);
    try expectHistory(&.{.{ .summary = "s" }}, dropped.history.items(.message));
    try testing.expectEqual(3, dropped.last_time_ms);

    const kept = header ++ prompt ++ reply ++ damaged_result ++ compaction_start ++ "1" ++ compaction_end;
    var damage: Damage = .{};
    try testing.expectError(error.Invalid, parseLines(testing.allocator, kept, &damage, true));
    try testing.expectEqual(4, damage.line);
}

test "message records load the same with their fields in another order" {
    const text = "{\"type\":\"session\",\"version\":1,\"id\":\"" ++ test_id ++ "\",\"cwd\":\"/\",\"time\":0}\n" ++
        "{\"type\":\"user\",\"id\":0,\"parent\":null,\"time\":1,\"text\":\"one\"}\n" ++
        "{\"type\":\"assistant\",\"text\":\"a \\\"}],{\\\\\"," ++
        "\"model\":\"m\",\"calls\":[{\"id\":\"c1\",\"name\":\"bash\"," ++
        "\"args\":\"{}\"}],\"time\":2,\"parent\":0,\"id\":1}\n" ++
        "{\"type\":\"tool_result\",\"id\":2,\"parent\":1,\"time\":3,\"call_id\":\"n1\"," ++
        "\"is_error\":false,\"parts\":[],\"parent_call_id\":\"c1\"}\n" ++
        "{\"type\":\"tool_result\",\"is_error\":false,\"parts\":[],\"call_id\":\"c1\"," ++
        "\"time\":4,\"parent\":2,\"id\":3}\n";
    const loaded = try parse(testing.allocator, text);
    defer loaded.deinit(testing.allocator);
    try testing.expectEqualSlices(u32, &.{ 0, 1, 3 }, loaded.history.items(.id));
    try expectHistory(&.{
        .{ .user = .{ .text = "one" } },
        .{ .assistant = .{
            .text = "a \"}],{\\",
            .tool_calls = &.{.{ .id = "c1", .name = "bash", .args_json = "{}" }},
        } },
        .{ .tool_result = .{ .call_id = "c1", .text = "" } },
    }, loaded.history.items(.message));
    try testing.expectEqual(4, loaded.last_time_ms);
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
    var buffer: [Io.Dir.max_path_bytes]u8 = undefined;
    const cwd = buffer[0..try tmp.dir.realPath(io, &buffer)];
    var root_buffer: [Io.Dir.max_path_bytes]u8 = undefined;
    const session_root = try std.mem.print(&root_buffer, "{s}/sessions", .{cwd});
    const dir = try session_dirs.openDir(io, session_root, cwd);
    defer dir.close(io);
    var first: Journal = undefined;
    var second: Journal = undefined;
    {
        try first.create(io, dir, test_id, cwd);
        defer first.close();
        _ = try first.user(.{ .text = "one" }, 0);
        if (second.open(testing.allocator, io, dir, test_id, null)) |loaded| {
            defer loaded.deinit(testing.allocator);
            defer second.close();
            return error.SessionOpenedTwice;
        } else |err| try testing.expectEqual(error.WouldBlock, err);
        if (@hasDecl(Permissions, "toMode")) {
            try testing.expectEqual(0o600, (try first.storage.inner.open.stat(io)).permissions.toMode() & 0o777);
            try testing.expectEqual(0o700, (try dir.stat(io)).permissions.toMode() & 0o777);
        }
    }
    const loaded = try second.open(testing.allocator, io, dir, test_id, null);
    defer loaded.deinit(testing.allocator);
    defer second.close();
    try expectHistory(&.{.{ .user = .{ .text = "one" } }}, loaded.history.items(.message));
}

test "a call id becomes a file name of letters, digits, dashes and underscores" {
    var buffer: [max_safe_name]u8 = undefined;
    try testing.expectEqualStrings("toolu_01_a", safeName(&buffer, "toolu/01:a"));
    try testing.expectEqualStrings("call", safeName(&buffer, ""));
}

test "the file of a child agent goes below its session, named after its id" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var journal: Journal = undefined;
    try journal.createAgent(
        io,
        tmp.dir,
        test_id,
        12,
        "/work",
        .{ .parent = test_id, .agent = "researcher", .title = "find x", .depth = 1 },
    );
    _ = try journal.user(.{ .text = "find x" }, 0);
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    try testing.expectError(
        error.WouldBlock,
        Journal.readAgentParent(arena_state.allocator(), io, tmp.dir, test_id, 12),
    );
    journal.close();
    try testing.expectEqualStrings(
        test_id,
        (try Journal.readAgentParent(arena_state.allocator(), io, tmp.dir, test_id, 12)).?,
    );

    const text = try tmp.dir.readFileAlloc(io, test_id ++ "/agents/12.jsonl", testing.allocator, .limited(4096));
    defer testing.allocator.free(text);
    try testing.expect(std.mem.find(u8, text, "\"id\":\"12\"") != null);
    try testing.expect(std.mem.find(u8, text, "find x") != null);
    try testing.expectEqual(@as(u32, 12), Journal.maxAgentNumber(io, tmp.dir, test_id));
    try testing.expectError(error.PathAlreadyExists, journal.createAgent(io, tmp.dir, test_id, 12, "/work", .{}));

    var reopened: Journal = undefined;
    const loaded = try reopened.openAgent(testing.allocator, io, tmp.dir, test_id, 12, null);
    defer reopened.close();
    defer loaded.deinit(testing.allocator);
    try testing.expectEqualStrings("/work", loaded.header_cwd);
    try testing.expectEqualStrings(test_id, loaded.meta.parent.?);
    try testing.expectEqualStrings("researcher", loaded.meta.agent.?);
    try testing.expectEqualStrings("find x", loaded.meta.title.?);
    try testing.expectEqual(@as(?u32, 1), loaded.meta.depth);
    try testing.expectEqual(@as(usize, 1), loaded.history.len);
}

test "truncated trailing line is ignored on load and next record starts cleanly" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    var journal: Journal = undefined;
    try journal.create(testing.io, tmp.dir, test_id, "/work");
    _ = try journal.user(.{ .text = "one" }, 0);
    try journal.file_writer.interface.writeAll(
        "{\"type\":\"user\",\"id\":1,\"parent\":0,\"time\":5,\"text\":\"cu",
    );
    try journal.file_writer.interface.flush();
    journal.close();

    {
        var again: Journal = undefined;
        const loaded = try again.open(testing.allocator, testing.io, tmp.dir, test_id, null);
        defer loaded.deinit(testing.allocator);
        defer again.close();
        try expectHistory(&.{.{ .user = .{ .text = "one" } }}, loaded.history.items(.message));
        _ = try again.user(.{ .text = "two" }, 0);
    }

    const text = try readSession(testing.allocator, testing.io, tmp.dir);
    defer testing.allocator.free(text);
    const loaded = try parse(testing.allocator, text);
    defer loaded.deinit(testing.allocator);
    try expectHistory(&.{
        .{ .user = .{ .text = "one" } },
        .{ .user = .{ .text = "two" } },
    }, loaded.history.items(.message));
    try testing.expectEqual(text.len, loaded.valid_len);
}

test "a last line with zeros from a power loss is cut on open, and a NUL byte before it fails open" {
    const header = "{\"type\":\"session\",\"version\":1,\"id\":\"" ++ test_id ++ "\",\"cwd\":\"/work\",\"time\":1}\n";
    const prompt = "{\"type\":\"user\",\"id\":0,\"parent\":null,\"time\":2,\"text\":\"one\"}\n";
    const torn = "\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\"text\":\"two\"}\n";

    {
        var tmp = testing.tmpDir(.{});
        defer tmp.cleanup();
        try tmp.dir.writeFile(testing.io, .{ .sub_path = test_id ++ extension, .data = header ++ prompt ++ torn });
        var journal: Journal = undefined;
        const loaded = try journal.open(testing.allocator, testing.io, tmp.dir, test_id, null);
        defer loaded.deinit(testing.allocator);
        defer journal.close();
        try expectHistory(&.{.{ .user = .{ .text = "one" } }}, loaded.history.items(.message));
        const after = try readSession(testing.allocator, testing.io, tmp.dir);
        defer testing.allocator.free(after);
        try testing.expectEqualStrings(header ++ prompt, after);
    }

    const parsed = try parse(testing.allocator, header ++ prompt ++ torn);
    defer parsed.deinit(testing.allocator);
    try testing.expectEqual(header.len + prompt.len, parsed.valid_len);

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = test_id ++ extension, .data = header ++ torn ++ prompt });
    var journal: Journal = undefined;
    try testing.expectError(error.Invalid, journal.open(testing.allocator, testing.io, tmp.dir, test_id, null));
}

test "dangling tool calls get synthetic error results persisted on reopen" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const calls = [_]provider.ToolCall{
        toolCall("call-1", "read", "{}"),
        toolCall("call-2", "bash", "{}"),
        toolCall("call-3", "bash", "{}"),
    };
    const expected = [_]Message{
        .{ .user = .{ .text = "go" } },
        .{ .assistant = .{ .text = "", .tool_calls = &calls } },
        .{ .tool_result = .{ .call_id = "call-1", .text = "content" } },
        .{ .tool_result = .{ .call_id = "call-2", .text = "result unknown: the core stopped" } },
        .{ .tool_result = .{ .call_id = "call-3", .text = "result unknown: the core stopped" } },
    };

    var journal: Journal = undefined;
    try journal.create(testing.io, tmp.dir, test_id, "/work");
    _ = try journal.user(.{ .text = "go" }, 0);
    _ = try journal.assistant("fake", .{ .text = "", .tool_calls = &calls }, &.{}, 0);
    _ = try journal.toolResult("call-1", false, .{}, &plainParts("content"), 0);
    journal.close();

    {
        var again: Journal = undefined;
        const loaded = try again.open(testing.allocator, testing.io, tmp.dir, test_id, null);
        defer loaded.deinit(testing.allocator);
        defer again.close();
        try testing.expectEqualSlices(u32, &.{ 0, 1, 2, 3, 4 }, loaded.history.items(.id));
        try expectHistory(&expected, loaded.history.items(.message));
        try testing.expectEqual(2, loaded.added);
    }

    const text = try readSession(testing.allocator, testing.io, tmp.dir);
    defer testing.allocator.free(text);
    const loaded = try parse(testing.allocator, text);
    defer loaded.deinit(testing.allocator);
    try testing.expectEqualSlices(u32, &.{ 0, 1, 2, 3, 4 }, loaded.history.items(.id));
    try expectHistory(&expected, loaded.history.items(.message));
    try testing.expectEqual(0, loaded.added);

    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const file = try read(arena_state.allocator(), text);
    const written = file.path[file.path.len - 1].tool_result;
    try testing.expect(written.is_error);
    try testing.expectEqualStrings("interrupted", written.summary.text);
}

test "results load in call order when the calls finished in another order" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const first = [_]provider.ToolCall{ toolCall("a-1", "read", "{}"), toolCall("a-2", "bash", "{}") };
    const last = [_]provider.ToolCall{
        toolCall("b-1", "read", "{}"),
        toolCall("b-2", "bash", "{}"),
        toolCall("b-3", "bash", "{}"),
    };
    const expected = [_]Message{
        .{ .assistant = .{ .text = "", .tool_calls = &first } },
        .{ .tool_result = .{ .call_id = "a-1", .text = "slow" } },
        .{ .tool_result = .{ .call_id = "a-2", .text = "fast" } },
        .{ .assistant = .{ .text = "", .tool_calls = &last } },
        .{ .tool_result = .{ .call_id = "b-1", .text = "slow" } },
        .{ .tool_result = .{ .call_id = "b-2", .text = "result unknown: the core stopped" } },
        .{ .tool_result = .{ .call_id = "b-3", .text = "fast" } },
    };
    const ids = [_]u32{ 0, 2, 1, 3, 5, 6, 4 };

    var journal: Journal = undefined;
    try journal.create(testing.io, tmp.dir, test_id, "/work");
    _ = try journal.assistant("fake", .{ .text = "", .tool_calls = &first }, &.{}, 0);
    _ = try journal.toolResult("a-2", false, .{}, &plainParts("fast"), 0);
    _ = try journal.toolResult("a-1", false, .{}, &plainParts("slow"), 0);
    _ = try journal.assistant("fake", .{ .text = "", .tool_calls = &last }, &.{}, 0);
    _ = try journal.toolResult("b-3", false, .{}, &plainParts("fast"), 0);
    _ = try journal.toolResult("b-1", false, .{}, &plainParts("slow"), 0);
    journal.close();

    for ([_]usize{ 1, 0 }) |added| {
        var again: Journal = undefined;
        const loaded = try again.open(testing.allocator, testing.io, tmp.dir, test_id, null);
        defer loaded.deinit(testing.allocator);
        defer again.close();
        try testing.expectEqualSlices(u32, &ids, loaded.history.items(.id));
        try expectHistory(&expected, loaded.history.items(.message));
        try testing.expectEqual(added, loaded.added);
    }

    const text = try readSession(testing.allocator, testing.io, tmp.dir);
    defer testing.allocator.free(text);
    const loaded = try parse(testing.allocator, text);
    defer loaded.deinit(testing.allocator);
    try testing.expectEqualSlices(u32, &ids, loaded.history.items(.id));

    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    for ([_]bool{ false, true }) |context| {
        const snaps = try branchSnapshots(arena, text, null, context, null);
        try testing.expectEqual(ids.len, snaps.len);
        for (ids, snaps) |id, snap| try testing.expectEqual(id, snap.id);
    }

    var reader: Journal = undefined;
    const opened = try reader.open(testing.allocator, testing.io, tmp.dir, test_id, null);
    defer opened.deinit(testing.allocator);
    defer reader.close();
    var index: HistoryIndex = .{};
    defer index.deinit(testing.allocator);
    for ([_]bool{ false, true }) |context| {
        const page = try reader.querySnapshots(testing.allocator, arena, &index, .{ .context = context }, null);
        try testing.expectEqual(ids.len, page.entries.len);
        for (ids, page.entries) |id, snap| try testing.expectEqual(id, snap.id);
    }
}

test "invalid complete record fails open with line number without altering file" {
    const header = "{\"type\":\"session\",\"version\":1,\"id\":\"" ++ test_id ++ "\",\"cwd\":\"/work\",\"time\":1}\n";
    const prompt = "{\"type\":\"user\",\"id\":0,\"parent\":null,\"time\":2,\"text\":\"one\"}\n";
    const calls = "{\"type\":\"assistant\",\"id\":1,\"parent\":0,\"time\":3,\"model\":\"fake\",\"text\":\"\"," ++
        "\"calls\":[{\"id\":\"c1\",\"name\":\"bash\",\"args\":\"{}\"},{\"id\":\"c2\",\"name\":\"bash\"," ++
        "\"args\":\"{}\"}]}\n";
    const used = "{\"type\":\"usage\",\"id\":2,\"parent\":1,\"time\":3,\"model\":\"fake\",\"input\":1,\"output\":1," ++
        "\"cache_read\":0,\"cache_write\":0}\n";
    const cases = [_]struct { usize, []const u8 }{
        .{ 3, header ++ prompt ++ "not json\n" ++ "{\"type\":\"user\",\"id\":2,\"parent\":1,\"time\":3,\"text\":\"cu" },
        .{ 1, "{\"version\":1,\"id\":\"" ++ test_id ++ "\",\"cwd\":\"/work\",\"time\":1}\n" ++ prompt },
        .{ 3, header ++ prompt ++ "{\"type\":\"user\",\"id\":1,\"parent\":0,\"time\":3,\"text\":\"cut\"\n" },
        .{
            3,
            header ++ prompt ++ "{\"type\":\"tool_result\",\"id\":1,\"parent\":0,\"time\":3,\"call_id\":\"c1\"," ++
                "\"is_error\":false,\"parts\":[]}\n",
        },
        .{
            5,
            header ++ prompt ++ calls ++ used ++ "{\"type\":\"tool_result\",\"id\":3,\"parent\":2,\"time\":3," ++
                "\"call_id\":\"c3\",\"is_error\":false,\"parts\":[]}\n",
        },
        .{ 6, header ++ prompt ++ calls ++ used ++
            "{\"type\":\"tool_result\",\"id\":3,\"parent\":2,\"time\":3,\"call_id\":\"c1\",\"is_error\":false," ++
            "\"parts\":[]}\n" ++
            "{\"type\":\"tool_result\",\"id\":4,\"parent\":3,\"time\":3,\"call_id\":\"c1\",\"is_error\":false," ++
            "\"parts\":[]}\n" },
    };
    for (cases) |case| {
        var tmp = testing.tmpDir(.{});
        defer tmp.cleanup();
        try tmp.dir.writeFile(testing.io, .{ .sub_path = test_id ++ extension, .data = case[1] });

        var journal: Journal = undefined;
        var damage: Damage = .{};
        try testing.expectError(error.Invalid, journal.open(testing.allocator, testing.io, tmp.dir, test_id, &damage));
        try testing.expectEqual(case[0], damage.line);
        const after = try readSession(testing.allocator, testing.io, tmp.dir);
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

    try testing.expectEqualSlices(u32, &.{ 0, 4, 6 }, loaded.history.items(.id));
    try expectHistory(&.{
        .{ .user = .{ .text = "root" } },
        .{ .user = .{ .text = "branch" } },
        .{ .assistant = .{ .text = "right", .tool_calls = &.{} } },
    }, loaded.history.items(.message));
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const left = try branchEntries(arena_state.allocator(), text, 3, false);
    try testing.expectEqual(2, left.len);
    try testing.expectEqual(@as(u32, 0), left[0].id);
    try testing.expectEqual(@as(u32, 3), left[1].id);
    try testing.expectEqualStrings("left", left[1].message.assistant.text);
    try testing.expectEqual(null, loaded.selection);
    try testing.expectEqual(provider.Usage{ .input = 12, .output = 3 }, meter.totalOf(loaded.used));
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
        .{ error.UnsupportedVersion, "{\"type\":\"session\",\"version\":3,\"id\":\"x\",\"cwd\":\"/\",\"time\":1}\n" },
        .{ error.Invalid, header ++ "not json\n" },
        .{ error.Invalid, header ++ "\n" },
        .{ error.Invalid, header ++ "{\"type\":\"summary\",\"parent\":null,\"time\":2}\n" },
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
    const state = loaded.history.items(.message)[1].assistant.state.?;
    try testing.expectEqualStrings("", state.model);
    try testing.expectEqualStrings("[1]", state.json);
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
        "\"summary\":{\"text\":\"r\",\"runs\":[]},\"parts\":[{\"bundle\":{\"text/plain\":\"r\"}}]}\n" ++
        \\
    ;
    try testing.checkAllAllocationFailures(testing.allocator, parseAndFree, .{text});
}

test "a session file stores each result once and opening it holds at most 1.5 times its size" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const result = try testing.allocator.alloc(u8, 1024);
    defer testing.allocator.free(result);
    @memset(result, 'x');

    var journal: Journal = undefined;
    try journal.create(testing.io, tmp.dir, test_id, "/work");
    for (0..50) |step| {
        var id_buffer: [16]u8 = undefined;
        const call_id = try std.mem.print(&id_buffer, "call-{d}", .{step});
        _ = try journal.user(.{ .text = "a question about the code" }, 0);
        _ = try journal.assistant("fake", .{
            .text = "an answer",
            .tool_calls = &.{.{ .id = call_id, .name = "read", .args_json = "{}" }},
        }, &.{}, 0);
        const entries = [_]content.Bundle.Entry{.{ .mime = content.mime_plain, .value = .{ .text = result } }};
        const parts = [_]content.Part{.{ .bundle = .{ .entries = &entries } }};
        _ = try journal.toolResult(call_id, false, .{ .text = "a result" }, &parts, 0);
    }
    const written = try journal.snapshot(testing.allocator);
    defer testing.allocator.free(written);
    journal.close();

    var counting: CountingAllocator = .init(testing.allocator);
    var reopened: Journal = undefined;
    const loaded = try reopened.open(counting.allocator(), testing.io, tmp.dir, test_id, null);
    const counts = counting.counts();
    loaded.deinit(counting.allocator());
    reopened.close();

    try testing.expectEqual(150, loaded.history.len);
    try testing.expectEqual(counts.allocations, counting.counts().frees);
    try testing.expect(counts.bytes <= written.len * 2);
    try testing.expect(written.len < 50 * result.len * 3 / 2);
    try testing.expect(counts.peak <= written.len * 3 / 2);
}

test "trim clears the provider state of replies that the model no longer reads" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const state = ",\"state\":{\"shape\":\"anthropic_messages\",\"model\":\"p/m\",\"json\":\"[]\"}";
    const lines = [_][]const u8{
        "{\"type\":\"session\",\"version\":1,\"id\":\"" ++ test_id ++ "\",\"cwd\":\"/work\",\"time\":1}",
        "{\"type\":\"user\",\"id\":0,\"parent\":null,\"time\":2,\"text\":\"one  more\\nline\"}",
        "{\"type\":\"assistant\",\"id\":1,\"parent\":0,\"time\":3,\"model\":\"m\",\"text\":\"a\"" ++ state ++ "}",
        "{\"type\":\"assistant\",\"id\":2,\"parent\":0,\"time\":3,\"model\":\"m\",\"text\":\"off\"" ++ state ++ "}",
        "{\"type\":\"user\",\"id\":3,\"parent\":1,\"time\":4,\"text\":\"two\"}",
        "{\"type\":\"assistant\",\"id\":4,\"parent\":3,\"time\":5,\"model\":\"m\",\"text\":\"b\"" ++ state ++ "}",
        "{\"type\":\"post\",\"id\":5,\"parent\":4,\"time\":6,\"name\":\"job_end\",\"text\":\"three\"," ++
            "\"visibility\":\"agent\",\"origin\":\"jig\"}",
        "{\"type\":\"assistant\",\"id\":6,\"parent\":5,\"time\":7,\"model\":\"m\",\"text\":\"c\"" ++ state ++ "}",
        "{\"type\":\"compaction\",\"id\":7,\"parent\":6,\"time\":8,\"summary\":\"s\",\"kept\":2," ++
            "\"tokens_before\":9,\"tokens_after\":1,\"model\":\"p/m\"}",
        "{\"type\":\"title\",\"id\":8,\"parent\":7,\"time\":9,\"title\":\"Old\"}",
        "{\"type\":\"title\",\"id\":9,\"parent\":8,\"time\":9,\"title\":\"New\"}",
        "{\"type\":\"assistant\",\"id\":10,\"parent\":9,\"time\":10,\"model\":\"m\",\"text\":\"d\"" ++ state ++ "}",
    };
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(testing.allocator);
    for (lines) |line| {
        try text.appendSlice(testing.allocator, line);
        try text.append(testing.allocator, '\n');
    }
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "s.jsonl", .data = text.items });
    const file = try tmp.dir.openFile(testing.io, "s.jsonl", .{});
    defer file.close(testing.io);

    var out: Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try trim(testing.allocator, testing.io, file, &out.writer);

    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var trimmed = std.mem.splitScalar(u8, out.written(), '\n');
    const header = try parseLine(Header, arena, trimmed.next().?);
    try testing.expectEqualStrings(test_id, header.id);
    const expected: Sealed = .{ .title = "New", .preview = "one more line", .has_message = true };
    try testing.expectEqualDeep(expected, header.sealed.?);
    const cleared = [_]u32{ 1, 2, 4 };
    for (lines[1..]) |line| {
        const got = trimmed.next().?;
        const id = (try parseLine(struct { id: u32 }, arena, line)).id;
        if (std.mem.findScalar(u32, &cleared, id) == null) {
            try testing.expectEqualStrings(line, got);
            continue;
        }
        const before = try parseLine(Assistant, arena, line);
        const after = try parseLine(Assistant, arena, got);
        try testing.expectEqual(null, after.state);
        try testing.expectEqualDeep(Assistant{
            .id = before.id,
            .parent = before.parent,
            .time = before.time,
            .model = before.model,
            .text = before.text,
        }, after);
    }
    try testing.expectEqualStrings("", trimmed.next().?);
    try testing.expectEqual(null, trimmed.next());
}

test "a compressed session opens with its history, child agents and outputs" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = testing.io;
    var journal: Journal = undefined;
    try journal.create(io, tmp.dir, test_id, "/work");
    _ = try journal.user(.{ .text = "question" }, 1);
    _ = try journal.assistant("fake", .{ .text = "answer", .tool_calls = &.{} }, &.{}, 2);
    journal.close();
    var agent: Journal = undefined;
    try agent.createAgent(io, tmp.dir, test_id, 1, "/work", .{ .parent = test_id });
    _ = try agent.user(.{ .text = "task" }, 3);
    _ = try agent.appendPost(.{ .id = 0, .parent = null, .time = 4, .name = "test.future", .data = "42" }, 4);
    agent.close();
    try tmp.dir.createDirPath(io, test_id ++ "/output");
    try tmp.dir.writeFile(io, .{ .sub_path = test_id ++ "/output/c1.txt", .data = "long output\n" });
    const agent_text = try tmp.dir.readFileAlloc(io, test_id ++ "/agents/1.jsonl", testing.allocator, .unlimited);
    defer testing.allocator.free(agent_text);

    try compressSession(testing.allocator, io, tmp.dir, test_id);
    for ([_][]const u8{ test_id ++ ".jsonl", test_id ++ "/agents/1.jsonl", test_id ++ "/output/c1.txt" }) |path| {
        try testing.expectError(error.FileNotFound, tmp.dir.statFile(io, path, .{}));
        var gz_buffer: [64]u8 = undefined;
        _ = try tmp.dir.statFile(io, try std.mem.print(&gz_buffer, "{s}.gz", .{path}), .{});
    }

    var reopened: Journal = undefined;
    const loaded = try reopened.open(testing.allocator, io, tmp.dir, test_id, null);
    defer loaded.deinit(testing.allocator);
    reopened.close();
    try expectHistory(&.{
        .{ .user = .{ .text = "question" } },
        .{ .assistant = .{ .text = "answer", .tool_calls = &.{} } },
    }, loaded.history.items(.message));
    const output = try tmp.dir.readFileAlloc(io, test_id ++ "/output/c1.txt", testing.allocator, .unlimited);
    defer testing.allocator.free(output);
    try testing.expectEqualStrings("long output\n", output);
    const agent_after = try tmp.dir.readFileAlloc(io, test_id ++ "/agents/1.jsonl", testing.allocator, .unlimited);
    defer testing.allocator.free(agent_after);
    const records_before = agent_text[std.mem.findScalar(u8, agent_text, '\n').?..];
    try testing.expect(std.mem.find(u8, agent_after, "test.future") != null);
    try testing.expectEqualStrings(records_before, agent_after[std.mem.findScalar(u8, agent_after, '\n').?..]);
    const compressed = [_][]const u8{
        test_id ++ ".jsonl.gz",
        test_id ++ "/agents/1.jsonl.gz",
        test_id ++ "/output/c1.txt.gz",
    };
    for (compressed) |path| {
        try testing.expectError(error.FileNotFound, tmp.dir.statFile(io, path, .{}));
    }
}

test "compressing a session leaves a file in use as it is" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = testing.io;
    var journal: Journal = undefined;
    try journal.create(io, tmp.dir, test_id, "/work");
    defer journal.close();
    _ = try journal.user(.{ .text = "question" }, 1);
    try compressSession(testing.allocator, io, tmp.dir, test_id);
    _ = try tmp.dir.statFile(io, test_id ++ ".jsonl", .{});
    try testing.expectError(error.FileNotFound, tmp.dir.statFile(io, test_id ++ ".jsonl.gz", .{}));
}

test "a session with a plain and a compressed file opens the plain file and removes the other" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = testing.io;
    var journal: Journal = undefined;
    try journal.create(io, tmp.dir, test_id, "/work");
    _ = try journal.user(.{ .text = "old" }, 1);
    journal.close();
    try compressSession(testing.allocator, io, tmp.dir, test_id);
    try journal.create(io, tmp.dir, test_id, "/work");
    _ = try journal.user(.{ .text = "new" }, 1);
    journal.close();

    const loaded = try journal.open(testing.allocator, io, tmp.dir, test_id, null);
    defer loaded.deinit(testing.allocator);
    journal.close();
    try expectHistory(&.{.{ .user = .{ .text = "new" } }}, loaded.history.items(.message));
    try testing.expectError(error.FileNotFound, tmp.dir.statFile(io, test_id ++ ".jsonl.gz", .{}));
}

test "opening a damaged compressed session fails and leaves its file as it is" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const io = testing.io;
    try tmp.dir.writeFile(io, .{ .sub_path = test_id ++ compressed_extension, .data = "\x1f\x8b\x08\x00not deflate" });
    var journal: Journal = undefined;
    try testing.expect(std.meta.isError(journal.open(testing.allocator, io, tmp.dir, test_id, null)));
    try testing.expectError(error.FileNotFound, tmp.dir.statFile(io, test_id ++ extension, .{}));
    const kept = try tmp.dir.readFileAlloc(io, test_id ++ compressed_extension, testing.allocator, .unlimited);
    defer testing.allocator.free(kept);
    try testing.expectEqualStrings("\x1f\x8b\x08\x00not deflate", kept);
    var entries = tmp.dir.iterate();
    var count: usize = 0;
    while (try entries.next(io)) |_| count += 1;
    try testing.expectEqual(1, count);
}

test "a prompt keeps its images through the session file" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = testing.io;
    const images = [_]content.Image{.{ .media_type = "image/png", .data = "iVBO" }};
    var journal: Journal = undefined;
    try journal.create(io, tmp.dir, test_id, "/work");
    const built = try attachments.fromImages(testing.allocator, &images);
    defer attachments.deinitOccurrences(testing.allocator, built.occurrences);
    defer attachments.deinitPayloads(testing.allocator, built.payloads);
    _ = try journal.user(.{
        .text = "what is [image 1]?",
        .occurrences = built.occurrences,
        .payloads = built.payloads,
    }, 1);
    _ = try journal.user(.{ .text = "plain" }, 2);
    journal.close();

    const text = try readSession(testing.allocator, io, tmp.dir);
    defer testing.allocator.free(text);
    try testing.expect(std.mem.find(u8, text, "\"text\":\"plain\"}\n") != null);
    const loaded = try journal.open(testing.allocator, io, tmp.dir, test_id, null);
    defer loaded.deinit(testing.allocator);
    journal.close();
    try expectHistory(&.{
        .{ .user = .{
            .text = "what is [image 1]?",
            .occurrences = built.occurrences,
            .payloads = built.payloads,
        } },
        .{ .user = .{ .text = "plain" } },
    }, loaded.history.items(.message));

    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const entries = try branchEntries(arena_state.allocator(), text, null, true);
    try testing.expectEqualDeep(built.payloads, entries[0].message.user.payloads);
}

test "legacy tool_result without parts fails cleanly" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const old_result =
        "{\"type\":\"tool_result\",\"id\":1,\"parent\":0,\"time\":1,\"call_id\":\"c1\"," ++
        "\"is_error\":false,\"text\":\"hello\",\"body\":[{\"bundle\":{\"text/plain\":\"hello\"}}]}";
    try testing.expectError(error.Invalid, parseLine(ToolResult, arena, old_result));
    try testing.expectError(error.Invalid, HistoryToolResult.parse(arena, old_result));
}

fn sharedResult(arena: Allocator, line: []const u8) !shared_results.Result {
    return std.json.parseFromSliceLeaky(shared_results.Result, arena, line, .{});
}

test "a shared result keeps omitted, null, and false fields after it is stored" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var journal: Journal = undefined;
    try journal.createMemory(testing.allocator, testing.io, "/work");
    defer journal.close();
    for (protocol_fixtures.results) |line| _ = try journal.toolResultRecord(&.{
        .call_id = "c1",
        .is_error = true,
        .result = try sharedResult(arena, line),
        .time = 3,
    });
    const file = try read(arena, try journal.snapshot(arena));
    try testing.expectEqual(protocol_fixtures.results.len, file.path.len);
    for (protocol_fixtures.results, file.path) |line, record| {
        try testing.expect(record.tool_result.is_error);
        const stored = record.tool_result.result orelse return error.TestUnexpectedResult;
        try testing.expectEqualStrings(line, try std.json.Stringify.valueAlloc(arena, stored, .{}));
    }
}

test "history holds a shared result's text, images, and details" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const png = protocol_fixtures.result_png;
    const image = "{\"image\":{\"media_type\":\"image/png\",\"data\":\"" ++ png ++ "\"}}";
    const cases = [_]struct { line: []const u8, text: []const u8, images: usize = 0, details: []const u8 = "" }{
        .{ .line = "{}", .text = "" },
        .{ .line = "{\"content\":{\"text\":\"{}\"},\"presentation\":false}", .text = "{}" },
        .{ .line = "{\"content\":{\"json\":null},\"details\":null}", .text = "null", .details = "null" },
        .{
            .line = "{\"content\":{\"json\":{\"a\":[1]}},\"details\":false}",
            .text = "{\"a\":[1]}",
            .details = "false",
        },
        .{
            .line = "{\"content\":{\"text\":\"found\"},\"details\":{\"n\":1}}",
            .text = "found",
            .details = "{\"n\":1}",
        },
        .{ .line = "{\"content\":" ++ image ++ ",\"details\":\"\"}", .text = "", .images = 1, .details = "\"\"" },
        .{
            .line = "{\"content\":{\"sequence\":[{\"text\":\"a\"}," ++ image ++ ",{\"text\":\"b\"}]}}",
            .text = "ab",
            .images = 1,
        },
    };
    for (cases) |case| {
        var journal: Journal = undefined;
        try journal.createMemory(testing.allocator, testing.io, "/work");
        defer journal.close();
        _ = try journal.assistant("m", .{ .text = "", .tool_calls = &.{
            .{ .id = "c1", .name = "read", .args_json = "{}" },
        } }, &.{}, 1);
        for ([_]?[]const u8{ "c1", null }) |parent| _ = try journal.toolResultRecord(&.{
            .call_id = if (parent == null) "c1" else "c1/1",
            .parent_call_id = parent,
            .is_error = false,
            .result = try sharedResult(arena, case.line),
            .time = 2,
        });
        const text = try journal.snapshot(arena);
        const loaded = try parse(testing.allocator, text);
        defer loaded.deinit(testing.allocator);
        const message = loaded.history.items(.message)[1].tool_result;
        try testing.expectEqualStrings(case.text, message.text);
        try testing.expectEqual(case.images, message.images.len);
        for (message.images) |found| try testing.expectEqualStrings(png, found.data);
        try testing.expectEqualStrings(case.details, loaded.history.items(.details)[1]);

        var index: HistoryIndex = .{};
        defer index.deinit(testing.allocator);
        const page = try journal.querySnapshots(testing.allocator, arena, &index, .{}, null);
        const branch = try branchSnapshots(arena, text, null, false, null);
        for ([_][]const Snapshot{ page.entries, branch }) |entries| {
            try testing.expectEqual(3, entries.len);
            for (entries[1..]) |entry| {
                try testing.expectEqualStrings(case.text, entry.body.tool_result.text);
                try testing.expectEqual(case.images, entry.body.tool_result.images.len);
                try testing.expectEqualStrings(case.details, entry.body.tool_result.details);
                const stored = entry.body.tool_result.result orelse return error.TestUnexpectedResult;
                try testing.expectEqualDeep(try sharedResult(arena, case.line), stored);
            }
        }
    }
}

test "history keeps the position of each image in a shared result" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const image: content.Image = .{ .media_type = "image/png", .data = protocol_fixtures.result_png };
    var journal: Journal = undefined;
    try journal.createMemory(testing.allocator, testing.io, "/work");
    defer journal.close();
    _ = try journal.assistant("m", .{ .text = "", .tool_calls = &.{
        .{ .id = "c1", .name = "read", .args_json = "{}" },
    } }, &.{}, 1);
    _ = try journal.toolResultRecord(&.{
        .call_id = "c1",
        .is_error = false,
        .yielded = .{ .sequence = &.{ .{ .text = "one" }, .{ .image = image } } },
        .result = .{
            .content = .{ .sequence = &.{ .{ .text = "two" }, .{ .image = image }, .{ .image = image } } },
            .details = .{ .text = "\"details\"" },
            .presentation = .{ .shown = .{ .summary = .{ .text = "summary" } } },
        },
        .time = 2,
    });
    const loaded = try parse(testing.allocator, try journal.snapshot(arena));
    defer loaded.deinit(testing.allocator);
    const result = loaded.history.items(.message)[1].tool_result;
    try testing.expectEqualStrings("onetwo", result.text);
    try testing.expectEqualSlices(usize, &.{ 3, 6, 6 }, result.image_offsets);
}

test "a yielded value is joined with the final content for the model and UIs" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var journal: Journal = undefined;
    try journal.createMemory(testing.allocator, testing.io, "/work");
    defer journal.close();
    _ = try journal.toolResultRecord(&.{
        .call_id = "c1",
        .is_error = false,
        .yielded = .{ .text = "Searching" },
        .result = .{ .content = .{ .json = .{ .text = "{\"found\":3}" } } },
        .time = 1,
    });
    _ = try journal.toolResultRecord(&.{
        .call_id = "c2",
        .is_error = true,
        .yielded = .{ .text = "partial" },
        .result = .{},
        .time = 2,
    });
    _ = try journal.toolResultRecord(&.{
        .call_id = "launch",
        .is_error = false,
        .yielded = .{ .text = "one" },
        .result = .{ .content = .{ .text = "ready" }, .job = 8 },
        .time = 3,
    });
    const file = try read(arena, try journal.snapshot(arena));
    const launch = file.path[2].tool_result;
    try testing.expectEqual(8, launch.result.?.job);
    const projected = try projectToolResultForModel(arena, null, &launch);
    try testing.expectEqualStrings("oneready\n{\"job\":8}", projected.text);
    const first = file.path[0].tool_result;
    try testing.expectEqualStrings("{\"found\":3}", first.result.?.content.?.json.text);
    for ([_][]const u8{ "Searching\n{\"found\":3}", "partial" }, file.path[0..2]) |expected, record| {
        const model = try projectToolResultForModel(arena, null, &record.tool_result);
        try testing.expectEqualStrings(expected, model.text);
        const view = (try viewResult(arena, null, &record.tool_result)).?;
        try testing.expectEqualStrings(expected, try content.bodyText(arena, view.body));
    }
}

test "a stored call keeps each omitted, empty, and hidden part of its display" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const label: content.Block = .{ .text = "label" };
    const cases = [_]struct { shown: ?Assistant.Shown, summary: ?[]const u8, newer: bool }{
        .{ .shown = .nothing, .summary = null, .newer = false },
        .{ .shown = .{ .view = .{ .summary = label } }, .summary = "label", .newer = false },
        .{ .shown = .{ .view = .{ .summary = label, .body = null } }, .summary = "label", .newer = true },
        .{ .shown = .{ .view = .{ .summary = null, .icon = "file" } }, .summary = "{}", .newer = true },
    };
    for (cases) |case| for ([_]bool{ false, true }) |nested| {
        var journal: Journal = undefined;
        try journal.createMemory(testing.allocator, testing.io, "/work");
        defer journal.close();
        _ = if (nested)
            try journal.toolCallRecord(&.{
                .call_id = "c1",
                .name = "read",
                .args = "{}",
                .shown = case.shown,
                .time = 1,
            })
        else
            try journal.assistant("m", .{ .text = "", .tool_calls = &.{
                .{ .id = "c1", .name = "read", .args_json = "{}" },
            } }, &.{case.shown}, 1);
        const text = try journal.snapshot(arena);
        try testing.expectEqual(case.newer, std.mem.find(u8, text, "\"version\":2,") != null);
        const record = (try read(arena, text)).path[0];
        const stored = if (nested) record.tool_call.shown else record.assistant.calls[0].shown;
        try testing.expectEqualDeep(case.shown, stored);
        const view = viewCall(stored, "{}");
        try testing.expectEqual(case.summary == null, view == null);
        if (case.summary) |summary| try testing.expectEqualStrings(summary, view.?.summary.text);
    };
}

test "a nested call without a stored display shows its arguments" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var journal: Journal = undefined;
    try journal.createMemory(testing.allocator, testing.io, "/work");
    defer journal.close();
    _ = try journal.toolCallRecord(&.{ .call_id = "c1", .name = "read", .args = "{}", .shown = null, .time = 1 });
    const call = (try read(arena, try journal.snapshot(arena))).path[0].tool_call;
    try testing.expectEqual(null, call.shown);
    try testing.expectEqualStrings("{}", viewCall(call.shown, call.args).?.summary.text);
}

test "a session file changes to version 2 with its first shared result" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const path = test_id ++ extension;
    const shared: ToolResultInput = .{
        .call_id = "c1",
        .is_error = false,
        .result = .{ .content = .{ .text = "new" } },
        .time = 3,
    };
    {
        var journal: Journal = undefined;
        try journal.create(io, tmp.dir, test_id, "/work");
        defer journal.close();
        _ = try journal.assistant("m", .{ .text = "", .tool_calls = &.{
            .{ .id = "c0", .name = "read", .args_json = "{}" },
        } }, &.{}, 1);
        _ = try journal.toolResult("c0", false, .{}, &plainParts("old"), 2);
    }
    const before = try tmp.dir.readFileAlloc(io, path, arena, .unlimited);
    {
        var journal: Journal = undefined;
        const loaded = try journal.open(testing.allocator, io, tmp.dir, test_id, null);
        defer loaded.deinit(testing.allocator);
        defer journal.close();
        try testing.expectEqualStrings(before, try tmp.dir.readFileAlloc(io, path, arena, .unlimited));
        _ = try journal.assistant("m", .{ .text = "", .tool_calls = &.{
            .{ .id = "c1", .name = "read", .args_json = "{}" },
        } }, &.{}, 3);
        const plain = try tmp.dir.readFileAlloc(io, path, arena, .unlimited);
        try testing.expectEqualStrings(before, plain[0..before.len]);
        _ = try journal.toolResultRecord(&shared);
    }
    const after = try tmp.dir.readFileAlloc(io, path, arena, .unlimited);
    const digit = std.mem.find(u8, before, "\"version\":1,").? + "\"version\":".len;
    try testing.expectEqual('2', after[digit]);
    try testing.expectEqualStrings(before[0..digit], after[0..digit]);
    try testing.expectEqualStrings(before[digit + 1 ..], after[digit + 1 .. before.len]);

    try compressSession(testing.allocator, io, tmp.dir, test_id);
    var journal: Journal = undefined;
    const loaded = try journal.open(testing.allocator, io, tmp.dir, test_id, null);
    defer loaded.deinit(testing.allocator);
    defer journal.close();
    const messages = loaded.history.items(.message);
    try testing.expectEqualStrings("old", messages[1].tool_result.text);
    try testing.expectEqualStrings("new", messages[3].tool_result.text);
    try testing.expect(std.mem.find(u8, try journal.snapshot(arena), "\"version\":2,") != null);
}

test "a shared result's image artifacts are restored in order and are not deleted" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    for ([_][]const u8{ "a1.png", "a2.png", "a3.png", "a4.png" }) |name| {
        try writeArtifact(io, tmp.dir, test_id, name, name);
    }
    const stored: content.Image = .{ .media_type = "image/png", .data = "" };
    {
        var journal: Journal = undefined;
        try journal.create(io, tmp.dir, test_id, "/work");
        defer journal.close();
        _ = try journal.toolResultRecord(&.{
            .call_id = "c1",
            .is_error = false,
            .result = .{
                .content = .{ .sequence = &.{
                    .{ .image = stored }, .{ .text = "between" }, .{ .image = stored },
                } },
                .presentation = .{ .shown = .{ .body = &.{.{}} } },
            },
            .content_artifacts = &.{
                .{ .item = 0, .mime = "image/png", .file = "a1.png", .bytes = 6 },
                .{ .item = 2, .mime = "image/png", .file = "a2.png", .bytes = 6 },
            },
            .artifacts = &.{.{ .part = 0, .mime = "image/png", .file = "a3.png", .bytes = 6 }},
            .time = 1,
        });
    }
    try testing.expectEqual(1, try pruneArtifacts(testing.allocator, io, tmp.dir, test_id));
    const text = try tmp.dir.readFileAlloc(io, test_id ++ extension, arena, .unlimited);
    const file = try read(arena, text);
    const source: ArtifactSource = .{ .io = io, .dir = tmp.dir, .session_id = test_id };
    const result = try hydrateResult(arena, source, &file.path[0].tool_result);
    const items = result.?.content.?.sequence;
    try testing.expectEqualStrings("YTEucG5n", items[0].image.data);
    try testing.expectEqualStrings("between", items[1].text);
    try testing.expectEqualStrings("YTIucG5n", items[2].image.data);
    const body = result.?.presentation.?.shown.body.?;
    try testing.expectEqualStrings("image/png", body[0].bundle.entries[0].mime);
    try testing.expectEqualStrings("YTMucG5n", body[0].bundle.entries[0].value.text);
}

test "trim preserves active assistant state across multiple compactions and skips empty preview" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = testing.io;
    var journal: Journal = undefined;
    try journal.create(io, tmp.dir, test_id, "/work");
    const s1: provider.State = .{ .shape = .anthropic_messages, .json = "\"s1\"" };
    const s2: provider.State = .{ .shape = .anthropic_messages, .json = "\"s2\"" };
    const s3: provider.State = .{ .shape = .anthropic_messages, .json = "\"s3\"" };
    _ = try journal.user(.{ .text = "   " }, 1);
    _ = try journal.assistant("fake", .{ .text = "r1", .tool_calls = &.{}, .state = s1 }, &.{}, 2);
    _ = try journal.user(.{ .text = "real prompt" }, 3);
    const kept_reply = try journal.assistant("fake", .{ .text = "r2", .tool_calls = &.{}, .state = s2 }, &.{}, 4);
    _ = try journal.compaction("sum1", 2, 10, 5, "fake/m", null);
    _ = try journal.user(.{ .text = "u3" }, 6);
    _ = try journal.assistant("fake", .{ .text = "r3", .tool_calls = &.{}, .state = s3 }, &.{}, 7);
    // Active history before compaction 2 is [sum1, u2, r2, u3, r3]; keeping 3 preserves [r2, u3, r3].
    _ = try journal.compaction("sum2", 3, 10, 5, "fake/m", null);
    journal.close();

    const file = try tmp.dir.openFile(io, test_id ++ extension, .{});
    defer file.close(io);
    var out: Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try trim(testing.allocator, io, file, &out.writer);

    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const first_nl = std.mem.findScalar(u8, out.written(), '\n').?;
    const head = try parseLine(Header, arena, out.written()[0..first_nl]);
    const parsed = try read(arena, out.written());
    try testing.expectEqualStrings("real prompt", head.sealed.?.preview.?);
    try testing.expectEqual(null, parsed.path[1].assistant.state);
    try testing.expectEqualDeep(@as(?provider.State, s2), parsed.path[kept_reply].assistant.state);
}

test "trim keeps the provider state of a reply whose tool call has nested calls" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = testing.io;
    var journal: Journal = undefined;
    try journal.create(io, tmp.dir, test_id, "/work");
    const state: provider.State = .{ .shape = .anthropic_messages, .json = "\"s\"" };
    _ = try journal.user(.{ .text = "run" }, 1);
    const reply = try journal.assistant("fake", .{
        .text = "",
        .tool_calls = &.{.{ .id = "c1", .name = "lua", .args_json = "{}" }},
        .state = state,
    }, &.{}, 2);
    for ([_][]const u8{ "n1", "n2" }) |id| {
        _ = try journal.toolCallRecord(&.{ .call_id = id, .parent_call_id = "c1", .name = "read", .time = 3 });
        _ = try journal.toolResultRecord(&.{
            .call_id = id,
            .parent_call_id = "c1",
            .is_error = false,
            .summary = .{},
            .parts = &plainParts("nested"),
            .time = 4,
        });
    }
    _ = try journal.toolResult("c1", false, .{}, &plainParts("done"), 5);
    _ = try journal.compaction("sum", 2, 10, 5, "fake/m", null);
    journal.close();

    const file = try tmp.dir.openFile(io, test_id ++ extension, .{});
    defer file.close(io);
    var out: Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try trim(testing.allocator, io, file, &out.writer);

    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const parsed = try read(arena_state.allocator(), out.written());
    try testing.expectEqualDeep(@as(?provider.State, state), parsed.path[reply].assistant.state);
}

test "compressSession and open preserve file mtime" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = testing.io;
    var journal: Journal = undefined;
    try journal.create(io, tmp.dir, test_id, "/work");
    _ = try journal.user(.{ .text = "keep timestamp" }, 1);
    journal.close();

    const target_ns: i96 = 1_700_000_000 * std.time.ns_per_s;
    {
        const f = try tmp.dir.openFile(io, test_id ++ extension, .{ .mode = .read_write });
        defer f.close(io);
        try f.setTimestamps(io, .{
            .access_timestamp = .{ .new = Io.Timestamp.fromNanoseconds(target_ns) },
            .modify_timestamp = .{ .new = Io.Timestamp.fromNanoseconds(target_ns) },
        });
    }
    try compressSession(testing.allocator, io, tmp.dir, test_id);
    const gz_stat = try tmp.dir.statFile(io, test_id ++ compressed_extension, .{});
    try testing.expectEqual(target_ns, gz_stat.mtime.nanoseconds);

    const loaded = try journal.open(testing.allocator, io, tmp.dir, test_id, null);
    defer loaded.deinit(testing.allocator);
    journal.close();
    const open_stat = try tmp.dir.statFile(io, test_id ++ extension, .{});
    try testing.expectEqual(target_ns, open_stat.mtime.nanoseconds);
}

test "opening a session handles records larger than the read buffer" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const big = try testing.allocator.alloc(u8, 80 * 1024);
    defer testing.allocator.free(big);
    @memset(big, 'z');

    var journal: Journal = undefined;
    try journal.create(testing.io, tmp.dir, test_id, "/work");
    _ = try journal.user(.{ .text = big }, 1);
    _ = try journal.assistant("fake", .{ .text = "ok", .tool_calls = &.{} }, &.{}, 2);
    journal.close();

    var reopened: Journal = undefined;
    const loaded = try reopened.open(testing.allocator, testing.io, tmp.dir, test_id, null);
    defer loaded.deinit(testing.allocator);
    defer reopened.close();

    try testing.expectEqual(@as(usize, 2), loaded.history.len);
    try testing.expectEqualStrings(big, loaded.history.items(.message)[0].user.text);
    try testing.expectEqualStrings("ok", loaded.history.items(.message)[1].assistant.text);
}

test "a session id holds its time and ids sort by time" {
    try testing.expectEqualStrings("20260102T030405-0123abcd", &idAt(1767323045, .{ 0x01, 0x23, 0xab, 0xcd }));
    try testing.expectEqualStrings("19700101T000000-ffffffff", &idAt(0, .{ 0xff, 0xff, 0xff, 0xff }));
    const early = idAt(1767323045, .{ 0xff, 0xff, 0xff, 0xff });
    const late = idAt(1767323046, .{ 0, 0, 0, 0 });
    try testing.expectEqual(.lt, std.mem.order(u8, &early, &late));
}

test "a session id holds the time when the session was created" {
    for ([_]i64{ 0, 951_782_399, 951_782_400, 1_767_323_045, 4_107_542_400 }) |seconds| {
        try testing.expectEqual(seconds * 1000, createdMs(&idAt(seconds, .{ 1, 2, 3, 4 })));
    }
    for ([_][]const u8{
        "",
        "s1",
        "20260230T030405-0123abcd",
        "20260102T036005-0123abcd",
        "2026x102T030405-0123abcd",
    }) |id| {
        try testing.expectEqual(null, createdMs(id));
    }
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
    try testing.expectError(
        error.InvalidSessionId,
        journal.createDeferred(testing.allocator, testing.io, tmp.dir, "short", "/work"),
    );
}

test "deferred journal creates no file until a record is appended" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    {
        var unused: Journal = undefined;
        try unused.createDeferred(testing.allocator, testing.io, tmp.dir, test_id, "/work");
        try unused.changeDir("/moved");
        const snap = try unused.snapshot(arena);
        const parsed = try read(arena, snap);
        try testing.expectEqual(0, parsed.path.len);
        try testing.expect(std.mem.find(u8, snap, "\"cwd\":\"/moved\"") != null);
        try testing.expectError(error.FileNotFound, tmp.dir.statFile(testing.io, test_id ++ extension, .{}));
        unused.close();
        try testing.expectError(error.FileNotFound, tmp.dir.statFile(testing.io, test_id ++ extension, .{}));
    }

    {
        var active: Journal = undefined;
        try active.createDeferred(testing.allocator, testing.io, tmp.dir, test_id, "/work");
        defer active.close();
        _ = try active.user(.{ .text = "hello" }, 42);
        _ = try tmp.dir.statFile(testing.io, test_id ++ extension, .{});
        const snap = try active.snapshot(arena);
        const parsed = try read(arena, snap);
        try testing.expectEqual(1, parsed.path.len);
        try testing.expectEqualStrings("hello", parsed.path[0].user.text);
    }

    var reopened: Journal = undefined;
    const loaded = try reopened.open(testing.allocator, testing.io, tmp.dir, test_id, null);
    defer loaded.deinit(testing.allocator);
    defer reopened.close();
    try expectHistory(&.{.{ .user = .{ .text = "hello" } }}, loaded.history.items(.message));
}

test "deferred journal recovers from a failed header write" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const failHeader = struct {
        fn write(_: *Journal, _: *const Pending, out: *Io.Writer) Error!void {
            out.writeAll("{\"type\":\"session\"") catch return error.WriteFailed;
            out.flush() catch return error.WriteFailed;
            return error.WriteFailed;
        }
    }.write;

    var journal: Journal = undefined;
    try journal.createDeferred(testing.allocator, testing.io, tmp.dir, test_id, "/work");
    defer journal.close();

    try testing.expectError(error.WriteFailed, journal.materializeWith(failHeader));
    try testing.expectError(error.FileNotFound, tmp.dir.statFile(testing.io, test_id ++ extension, .{}));

    _ = try journal.user(.{ .text = "retry" }, 42);
    journal.close();

    var reopened: Journal = undefined;
    const loaded = try reopened.open(testing.allocator, testing.io, tmp.dir, test_id, null);
    defer loaded.deinit(testing.allocator);
    defer reopened.close();
    try expectHistory(&.{.{ .user = .{ .text = "retry" } }}, loaded.history.items(.message));
}

test "display records stay out of model history, preserve tool pairing, and compress artifacts" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = testing.io;

    var journal: Journal = undefined;
    try journal.create(io, tmp.dir, test_id, "/work");
    _ = try journal.user(.{ .text = "visualize this" }, 1);
    const call: provider.ToolCall = .{ .id = "c1", .name = "display", .args_json = "{}" };
    _ = try journal.assistant("fake/m", .{ .text = "", .tool_calls = &.{call} }, &.{null}, 2);
    try writeArtifact(io, tmp.dir, test_id, "a1.html", "<h1>Diagram</h1>");
    try writeArtifact(io, tmp.dir, test_id, "a1.png", "\x89PNG\r\n\x1a\nfake");
    const disp_parts = [_]Display.Part{.{
        .title = .{ .text = "Architecture" },
        .caption = "Architecture diagram",
        .file = .{ .path = "/work/arch.html", .start = 3, .highlights = &.{.{ .start = 4, .note = "root" }} },
        .actions = &.{.{
            .name = "diagram.refresh",
            .label = "Refresh",
            .icon = "refresh",
            .args = .{ .text = "{\"depth\":2}" },
        }},
        .artifacts = &.{
            .{ .mime = content.mime_html, .file = "a1.html", .bytes = 16 },
            .{ .mime = "image/png", .file = "a1.png", .bytes = 12 },
        },
    }};
    _ = try journal.display(&disp_parts, 3);
    const result_parts = [_]content.Part{.{ .bundle = .{ .entries = &.{
        .{ .mime = content.mime_plain, .value = .{ .text = "Displayed: Architecture" } },
    } } }};
    _ = try journal.toolResult("c1", false, .{}, &result_parts, 4);
    journal.close();

    try compressSession(testing.allocator, io, tmp.dir, test_id);
    try testing.expectError(error.FileNotFound, tmp.dir.statFile(io, test_id ++ "/artifacts/a1.html", .{}));
    _ = try tmp.dir.statFile(io, test_id ++ "/artifacts/a1.html.gz", .{});
    _ = try tmp.dir.statFile(io, test_id ++ "/artifacts/a1.png", .{});
    try testing.expectError(error.FileNotFound, tmp.dir.statFile(io, test_id ++ "/artifacts/a1.png.gz", .{}));

    const html_while_compressed = try readArtifact(testing.allocator, io, tmp.dir, test_id, "a1.html", 1024);
    defer testing.allocator.free(html_while_compressed);
    try testing.expectEqualStrings("<h1>Diagram</h1>", html_while_compressed);

    var reopened: Journal = undefined;
    const loaded = try reopened.open(testing.allocator, io, tmp.dir, test_id, null);
    defer loaded.deinit(testing.allocator);
    reopened.close();
    try testing.expectEqual(@as(usize, 3), loaded.history.len);
    _ = try tmp.dir.statFile(io, test_id ++ "/artifacts/a1.html", .{});

    const hydrated = try hydrateDisplayParts(testing.allocator, io, tmp.dir, test_id, &disp_parts);
    defer content.deinitBody(testing.allocator, hydrated);
    try testing.expectEqual(@as(usize, 1), hydrated.len);
    try testing.expectEqualStrings("Architecture", hydrated[0].title.?.text);
    try testing.expectEqualDeep(disp_parts[0].file, hydrated[0].file);
    try testing.expectEqualDeep(disp_parts[0].actions, hydrated[0].actions);
    try testing.expectEqualStrings("<h1>Diagram</h1>", hydrated[0].bundle.get(content.mime_html).?.text);
    try testing.expect(hydrated[0].bundle.get("image/png") != null);
    try testing.expectEqualStrings("Architecture diagram", hydrated[0].bundle.plain().?);
}

test "surface part with mime_input round-trips through journal and hydrateDisplayParts" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = testing.io;

    const payload =
        "{\"action\":\"panel.ask\",\"placeholder\":\"Type here\",\"label\":\"Send\"," ++
        "\"value\":\"draft\",\"field\":\"question\",\"args\":{\"surface_id\":\"panel\"}}";
    const surface_parts = [_]Display.Part{.{
        .id = "prompt",
        .bundle = .{ .entries = &.{
            .{ .mime = content.mime_input, .value = .{ .json = payload } },
            .{ .mime = content.mime_plain, .value = .{ .text = "Fallback" } },
        } },
    }};

    var journal: Journal = undefined;
    try journal.create(io, tmp.dir, test_id, "/work");
    _ = try journal.surface("panel", test_id, "Panel", &surface_parts, "", "", &.{}, 10);
    journal.close();

    var reopened: Journal = undefined;
    const loaded = try reopened.open(testing.allocator, io, tmp.dir, test_id, null);
    defer loaded.deinit(testing.allocator);
    reopened.close();

    try testing.expectEqual(@as(usize, 1), loaded.surfaces.len);
    const hydrated = try hydrateDisplayParts(testing.allocator, io, tmp.dir, test_id, loaded.surfaces[0].parts);
    defer content.deinitBody(testing.allocator, hydrated);

    try testing.expectEqual(@as(usize, 1), hydrated.len);
    const input_val = hydrated[0].bundle.get(content.mime_input).?;
    try testing.expectEqualStrings(payload, input_val.json);
    try testing.expectEqualStrings("Fallback", hydrated[0].bundle.plain().?);
}

test "surface part with layout tabs round-trips through journal and hydrateDisplayParts" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = testing.io;

    const surface_parts = [_]Display.Part{.{
        .id = "tabs",
        .layout = .tabs,
        .parts = &.{
            .{
                .id = "summary",
                .title = .{ .text = "Summary" },
                .bundle = .{ .entries = &.{.{ .mime = content.mime_plain, .value = .{ .text = "Overview" } }} },
            },
            .{
                .id = "details",
                .title = .{ .text = "Details" },
                .bundle = .{ .entries = &.{.{ .mime = content.mime_plain, .value = .{ .text = "Deep dive" } }} },
            },
        },
    }};

    var journal: Journal = undefined;
    try journal.create(io, tmp.dir, test_id, "/work");
    _ = try journal.surface("tabbed", test_id, "Tabbed", &surface_parts, "", "", &.{}, 10);
    journal.close();

    var reopened: Journal = undefined;
    const loaded = try reopened.open(testing.allocator, io, tmp.dir, test_id, null);
    defer loaded.deinit(testing.allocator);
    reopened.close();

    try testing.expectEqual(@as(usize, 1), loaded.surfaces.len);
    const hydrated = try hydrateDisplayParts(testing.allocator, io, tmp.dir, test_id, loaded.surfaces[0].parts);
    defer content.deinitBody(testing.allocator, hydrated);

    try testing.expectEqual(@as(usize, 1), hydrated.len);
    try testing.expectEqual(content.Part.Layout.tabs, hydrated[0].layout);
    try testing.expectEqual(@as(usize, 2), hydrated[0].parts.len);
    try testing.expectEqual(content.Part.Layout.stack, hydrated[0].parts[0].layout);
    try testing.expectEqualStrings("Summary", hydrated[0].parts[0].title.?.text);
    try testing.expectEqualStrings("Deep dive", hydrated[0].parts[1].bundle.plain().?);
}

test "legacy user images field resumes into unified occurrences and payloads" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = testing.io;
    const raw =
        "{\"type\":\"session\",\"version\":1,\"id\":\"20260102T030405-0123abcd\",\"cwd\":\"/work\",\"time\":1}\n" ++
        "{\"type\":\"user\",\"id\":0,\"parent\":null,\"time\":2,\"text\":\"look\"," ++
        "\"images\":[{\"media_type\":\"image/png\",\"data\":\"aGk=\"}]}\n";
    try tmp.dir.writeFile(io, .{ .sub_path = test_id ++ extension, .data = raw });

    var reopened: Journal = undefined;
    const loaded = try reopened.open(testing.allocator, io, tmp.dir, test_id, null);
    defer loaded.deinit(testing.allocator);
    reopened.close();
    const user_msg = loaded.history.items(.message)[0].user;
    try testing.expectEqualStrings("look", user_msg.text);
    try testing.expectEqual(@as(usize, 1), user_msg.occurrences.len);
    try testing.expectEqual(null, user_msg.occurrences[0].range);
    try testing.expectEqual(@as(u32, 0), user_msg.occurrences[0].payload);
    try testing.expectEqual(@as(usize, 1), user_msg.payloads.len);
    try testing.expectEqualStrings("image/png", user_msg.payloads[0].image.media_type);
    try testing.expectEqualStrings("aGk=", user_msg.payloads[0].image.data);
}

test "compressing a session trims state and prunes dead surface artifacts" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = testing.io;

    var root: Journal = undefined;
    try root.create(io, tmp.dir, test_id, "/work");
    _ = try root.user(.{ .text = "hi" }, 1);
    _ = try root.assistant("fake/m", .{
        .text = "old",
        .tool_calls = &.{},
        .state = .{ .shape = .gemini, .model = "fake/m", .json = "{\"sig\":\"old\"}" },
    }, &.{}, 2);
    _ = try root.compaction("sum", 0, 100, 10, "fake/m", null);
    try writeArtifact(io, tmp.dir, test_id, "a1.html", "<p>disp</p>");
    try writeArtifact(io, tmp.dir, test_id, "a2.html", "<p>old-surf</p>");
    try writeArtifact(io, tmp.dir, test_id, "a3.json", "{\"v\":1}");
    try writeArtifact(io, tmp.dir, test_id, "a4.html", "<p>live-surf</p>");
    try writeArtifact(io, tmp.dir, test_id, "a5.json", "{\"v\":2}");
    try writeArtifact(io, tmp.dir, test_id, "a6.html", "<p>removed</p>");
    try writeArtifact(io, tmp.dir, test_id, "a7.html", "<p>child-disp</p>");
    _ = try root.display(&.{.{ .artifacts = &.{.{ .mime = content.mime_html, .file = "a1.html", .bytes = 11 }} }}, 3);
    _ = try root.surface("dash", "", "Dash", &.{.{
        .artifacts = &.{.{ .mime = content.mime_html, .file = "a2.html", .bytes = 15 }},
    }}, "", "a3.json", &.{}, 4);
    _ = try root.surface("dash", "", "Dash", &.{.{
        .artifacts = &.{.{ .mime = content.mime_html, .file = "a4.html", .bytes = 16 }},
    }}, "", "a5.json", &.{}, 5);
    _ = try root.surface("temp", "", "Temp", &.{.{
        .artifacts = &.{.{ .mime = content.mime_html, .file = "a6.html", .bytes = 14 }},
    }}, "", "", &.{}, 6);
    _ = try root.surfaceRemove("temp", 7);
    root.close();

    var child: Journal = undefined;
    try child.createAgent(io, tmp.dir, test_id, 1, "/work", .{});
    _ = try child.display(&.{.{ .artifacts = &.{.{ .mime = content.mime_html, .file = "a7.html", .bytes = 17 }} }}, 8);
    child.close();

    try compressSession(testing.allocator, io, tmp.dir, test_id);
    const loaded = try root.open(testing.allocator, io, tmp.dir, test_id, null);
    defer loaded.deinit(testing.allocator);
    root.close();

    _ = try tmp.dir.statFile(io, test_id ++ "/artifacts/a1.html", .{});
    try testing.expectError(error.FileNotFound, tmp.dir.statFile(io, test_id ++ "/artifacts/a2.html", .{}));
    try testing.expectError(error.FileNotFound, tmp.dir.statFile(io, test_id ++ "/artifacts/a3.json", .{}));
    _ = try tmp.dir.statFile(io, test_id ++ "/artifacts/a4.html", .{});
    _ = try tmp.dir.statFile(io, test_id ++ "/artifacts/a5.json", .{});
    try testing.expectError(error.FileNotFound, tmp.dir.statFile(io, test_id ++ "/artifacts/a6.html", .{}));
    _ = try tmp.dir.statFile(io, test_id ++ "/artifacts/a7.html", .{});

    const trimmed_text = try tmp.dir.readFileAlloc(io, test_id ++ extension, testing.allocator, .unlimited);
    defer testing.allocator.free(trimmed_text);
    try testing.expect(std.mem.find(u8, trimmed_text, "\"sig\":\"old\"") == null);
}

test "pruneArtifacts reads compressed child journals and aborts on corrupt child" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = testing.io;

    const big = try testing.allocator.alloc(u8, 80 * 1024);
    defer testing.allocator.free(big);
    @memset(big, 'x');

    var root: Journal = undefined;
    try root.create(io, tmp.dir, test_id, "/work");
    _ = try root.user(.{ .text = big }, 1);
    root.close();

    var child: Journal = undefined;
    try child.createAgent(io, tmp.dir, test_id, 1, "/work", .{});
    _ = try child.user(.{ .text = big }, 1);
    try writeArtifact(io, tmp.dir, test_id, "a1.html", "<p>keep</p>");
    try writeArtifact(io, tmp.dir, test_id, "a2.html", "<p>dead</p>");
    _ = try child.display(&.{.{ .artifacts = &.{.{ .mime = content.mime_html, .file = "a1.html", .bytes = 11 }} }}, 2);
    child.close();

    try compressSession(testing.allocator, io, tmp.dir, test_id);
    _ = try tmp.dir.statFile(io, test_id ++ "/artifacts/a1.html.gz", .{});
    try testing.expectError(error.FileNotFound, tmp.dir.statFile(io, test_id ++ "/artifacts/a2.html", .{}));
    try testing.expectError(error.FileNotFound, tmp.dir.statFile(io, test_id ++ "/artifacts/a2.html.gz", .{}));

    try writeArtifact(io, tmp.dir, test_id, "a3.html", "<p>orphan</p>");
    try testing.expectEqual(@as(usize, 1), try pruneArtifacts(testing.allocator, io, tmp.dir, test_id));
    try testing.expectError(error.FileNotFound, tmp.dir.statFile(io, test_id ++ "/artifacts/a3.html", .{}));
    _ = try tmp.dir.statFile(io, test_id ++ "/artifacts/a1.html.gz", .{});

    try writeArtifact(io, tmp.dir, test_id, "a4.html", "<p>orphan2</p>");
    try tmp.dir.writeFile(io, .{ .sub_path = test_id ++ "/agents/2.jsonl.gz", .data = "\x1f\x8b\x08\x00bad" });
    const removed = try pruneArtifacts(testing.allocator, io, tmp.dir, test_id);
    try testing.expectEqual(@as(usize, 0), removed);
    _ = try tmp.dir.statFile(io, test_id ++ "/artifacts/a4.html", .{});
}

test "user and tool_result image artifacts hydrate on open and survive pruneArtifacts" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = testing.io;
    const png_bytes = "\x89PNG\r\n\x1a\nimg";
    var b64_buf: [64]u8 = undefined;
    const png_b64 = std.base64.standard.Encoder.encode(&b64_buf, png_bytes);

    var root: Journal = undefined;
    try root.create(io, tmp.dir, test_id, "/work");
    try writeArtifact(io, tmp.dir, test_id, "a1.png", png_bytes);
    try writeArtifact(io, tmp.dir, test_id, "a2.png", png_bytes);
    const user_arts = [_]Display.Artifact{.{ .mime = "image/png", .file = "a1.png", .bytes = png_bytes.len }};
    _ = try root.userWithArtifacts(.{ .text = "see [image 1]" }, &user_arts, 1);
    const call: provider.ToolCall = .{ .id = "c1", .name = "read", .args_json = "{}" };
    _ = try root.assistant("fake/m", .{ .text = "", .tool_calls = &.{call} }, &.{null}, 2);
    const parts = [_]content.Part{
        .{ .audience = .model_only, .bundle = .{ .entries = &.{
            .{ .mime = content.mime_plain, .value = .{ .text = "Read photo.png" } },
        } } },
        .{ .audience = .both, .bundle = .{ .entries = &.{
            .{ .mime = content.mime_plain, .value = .{ .text = "UI-only caption" } },
        } } },
    };
    const tr_arts = [_]ToolResult.PartArtifact{.{
        .part = 1,
        .mime = "image/png",
        .file = "a2.png",
        .bytes = png_bytes.len,
    }};
    _ = try root.toolResultWithArtifacts("c1", false, .{}, &parts, &tr_arts, 3, null, "");
    root.close();

    const raw_jsonl = try tmp.dir.readFileAlloc(io, test_id ++ extension, testing.allocator, .unlimited);
    defer testing.allocator.free(raw_jsonl);
    try testing.expect(std.mem.find(u8, raw_jsonl, png_b64) == null);

    try testing.expectEqual(@as(usize, 0), try pruneArtifacts(testing.allocator, io, tmp.dir, test_id));
    _ = try tmp.dir.statFile(io, test_id ++ "/artifacts/a1.png", .{});
    _ = try tmp.dir.statFile(io, test_id ++ "/artifacts/a2.png", .{});

    var reopened: Journal = undefined;
    const loaded = try reopened.open(testing.allocator, io, tmp.dir, test_id, null);
    defer loaded.deinit(testing.allocator);
    reopened.close();
    const msgs = loaded.history.items(.message);
    try testing.expectEqual(@as(usize, 3), msgs.len);
    try testing.expectEqual(@as(usize, 1), msgs[0].user.imageCount());
    try testing.expectEqualStrings("image/png", msgs[0].user.payloads[0].image.media_type);
    try testing.expectEqualStrings(png_b64, msgs[0].user.payloads[0].image.data);
    try testing.expectEqualStrings("Read photo.png", msgs[2].tool_result.text);
    try testing.expectEqual(@as(usize, 1), msgs[2].tool_result.images.len);
    try testing.expectEqualStrings("image/png", msgs[2].tool_result.images[0].media_type);
    try testing.expectEqualStrings(png_b64, msgs[2].tool_result.images[0].data);
}

test "branched openPath hydrates image artifacts and missing artifacts skip empty parts" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = testing.io;
    const png_bytes = "\x89PNG\r\n\x1a\nbranch";
    var b64_buf: [64]u8 = undefined;
    const png_b64 = std.base64.standard.Encoder.encode(&b64_buf, png_bytes);

    var j: Journal = undefined;
    try j.create(io, tmp.dir, test_id, "/work");
    try writeArtifact(io, tmp.dir, test_id, "a1.png", png_bytes);
    const root_id = try j.user(.{ .text = "start" }, 1);
    _ = try j.user(.{ .text = "dead branch" }, 2);
    j.leaf = root_id;
    _ = try j.userWithArtifacts(.{ .text = "active branch" }, &.{.{
        .mime = "image/png",
        .file = "a1.png",
        .bytes = png_bytes.len,
    }}, 3);
    const call: provider.ToolCall = .{ .id = "c1", .name = "read", .args_json = "{}" };
    _ = try j.assistant("fake/m", .{ .text = "", .tool_calls = &.{call} }, &.{null}, 4);
    const tr_parts = [_]content.Part{.{ .audience = .both, .bundle = .{ .entries = &.{} } }};
    const tr_arts = [_]ToolResult.PartArtifact{.{
        .part = 0,
        .mime = "image/png",
        .file = "missing.png",
        .bytes = 12,
    }};
    _ = try j.toolResultWithArtifacts("c1", false, .{}, &tr_parts, &tr_arts, 5, null, "");
    j.close();

    var reopened: Journal = undefined;
    const loaded = try reopened.open(testing.allocator, io, tmp.dir, test_id, null);
    defer loaded.deinit(testing.allocator);
    reopened.close();
    const msgs = loaded.history.items(.message);
    try testing.expectEqual(@as(usize, 4), msgs.len);
    try testing.expectEqual(@as(usize, 1), msgs[1].user.payloads.len);
    try testing.expectEqualStrings(png_b64, msgs[1].user.payloads[0].image.data);
    try testing.expectEqualStrings("", msgs[3].tool_result.text);
    try testing.expectEqual(@as(usize, 0), msgs[3].tool_result.images.len);

    const record: ToolResult = .{
        .id = 4,
        .parent = 3,
        .time = 5,
        .call_id = "c1",
        .is_error = false,
        .parts = &tr_parts,
        .artifacts = &tr_arts,
    };
    const hydrated = try hydrateToolResultParts(testing.allocator, io, tmp.dir, test_id, &record);
    defer content.deinitBody(testing.allocator, hydrated);
    try testing.expectEqual(@as(usize, 0), hydrated.len);
}

test "compressInPlace trims, keeps lock on gz, snapshots without inflating, and inflates on write" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = testing.io;

    var journal: Journal = undefined;
    try journal.create(io, tmp.dir, test_id, "/work");
    defer journal.close();
    _ = try journal.user(.{ .text = "first" }, 1);
    _ = try journal.assistant("fake/m", .{
        .text = "old",
        .tool_calls = &.{},
        .state = .{ .shape = .gemini, .model = "fake/m", .json = "{\"sig\":\"gone\"}" },
    }, &.{}, 2);
    _ = try journal.compaction("sum", 0, 100, 10, "fake/m", null);

    try testing.expect(try journal.compressInPlace(testing.allocator, tmp.dir, test_id ++ extension));
    try testing.expectError(error.FileNotFound, tmp.dir.statFile(io, test_id ++ extension, .{}));
    _ = try tmp.dir.statFile(io, test_id ++ compressed_extension, .{});
    try testing.expect(journal.hasFile());
    try testing.expect(!journal.isPlainFile());

    var rival: Journal = undefined;
    try testing.expectError(error.WouldBlock, rival.open(testing.allocator, io, tmp.dir, test_id, null));

    const snap = try journal.snapshot(testing.allocator);
    defer testing.allocator.free(snap);
    try testing.expect(std.mem.find(u8, snap, "\"first\"") != null);
    try testing.expect(std.mem.find(u8, snap, "\"sig\":\"gone\"") == null);
    try testing.expectError(error.FileNotFound, tmp.dir.statFile(io, test_id ++ extension, .{}));

    const next_id = try journal.user(.{ .text = "after-wake" }, 3);
    try testing.expectEqual(@as(u32, 3), next_id);
    try testing.expect(journal.isPlainFile());
    _ = try tmp.dir.statFile(io, test_id ++ extension, .{});
    try testing.expectError(error.FileNotFound, tmp.dir.statFile(io, test_id ++ compressed_extension, .{}));
    try testing.expectError(error.WouldBlock, rival.open(testing.allocator, io, tmp.dir, test_id, null));

    journal.close();
    var reopened: Journal = undefined;
    const loaded = try reopened.open(testing.allocator, io, tmp.dir, test_id, null);
    defer loaded.deinit(testing.allocator);
    reopened.close();
    const msgs = loaded.history.items(.message);
    try testing.expectEqual(@as(usize, 2), msgs.len);
    try testing.expectEqualStrings("sum", msgs[0].summary);
    try testing.expectEqualStrings("after-wake", msgs[1].user.text);
}

/// Fails a rename when the renamed file is not locked under its new name.
const LockedRenameIo = struct {
    var inner: Io.VTable = undefined;
    var vtable: Io.VTable = undefined;
    var renames: usize = 0;

    fn io(base: Io) Io {
        inner = base.vtable.*;
        vtable = inner;
        vtable.dirRename = dirRename;
        renames = 0;
        return .{ .userdata = base.userdata, .vtable = &vtable };
    }

    fn dirRename(
        userdata: ?*anyopaque,
        old_dir: Io.Dir,
        old_path: []const u8,
        new_dir: Io.Dir,
        new_path: []const u8,
    ) Io.Dir.RenameError!void {
        try inner.dirRename(userdata, old_dir, old_path, new_dir, new_path);
        renames += 1;
        const base: Io = .{ .userdata = userdata, .vtable = &inner };
        const file = new_dir.openFile(base, new_path, .{ .lock = .exclusive, .lock_nonblocking = true }) catch |err| {
            return if (err == error.WouldBlock) {} else error.Unexpected;
        };
        file.close(base);
        return error.AccessDenied;
    }
};

test "a compressed or restored session file is locked when it gets its name" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = LockedRenameIo.io(testing.io);
    var journal: Journal = undefined;
    try journal.create(io, tmp.dir, test_id, "/work");
    _ = try journal.user(.{ .text = "question" }, 1);
    journal.close();

    try compressSession(testing.allocator, io, tmp.dir, test_id);
    try testing.expectEqual(1, LockedRenameIo.renames);
    const loaded = try journal.open(testing.allocator, io, tmp.dir, test_id, null);
    defer loaded.deinit(testing.allocator);
    defer journal.close();
    try testing.expectEqual(2, LockedRenameIo.renames);
}

/// An Io whose clocks are two days ahead.
const LaterIo = struct {
    var inner: *const Io.VTable = undefined;
    var vtable: Io.VTable = undefined;

    fn io(base: Io) Io {
        inner = base.vtable;
        vtable = base.vtable.*;
        vtable.now = laterNow;
        return .{ .userdata = base.userdata, .vtable = &vtable };
    }

    fn laterNow(userdata: ?*anyopaque, clock: Io.Clock) Io.Timestamp {
        return inner.now(userdata, clock).addDuration(.fromSeconds(2 * std.time.s_per_day));
    }
};

test "compressing a session removes abandoned temporary files" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = testing.io;
    var journal: Journal = undefined;
    try journal.create(io, tmp.dir, test_id, "/work");
    _ = try journal.user(.{ .text = "question" }, 1);
    journal.close();
    try tmp.dir.createDirPath(io, test_id ++ "/agents");
    const abandoned = test_id ++ ".jsonl.gz.tmp.0123456789abcdef";
    const abandoned_child = test_id ++ "/agents/1.jsonl.gz.tmp.0123456789abcdef";
    const abandoned_store = test_id ++ "/0123456789abcdef";
    const locked = test_id ++ ".jsonl.gz.tmp.fedcba9876543210";
    const other = "notes.tmp.txt";
    for ([_][]const u8{ abandoned, abandoned_child, abandoned_store, other }) |path| {
        try tmp.dir.writeFile(io, .{ .sub_path = path, .data = "partial" });
    }
    const held = try tmp.dir.createFile(io, locked, .{ .lock = .exclusive });
    defer held.close(io);

    try compressSession(testing.allocator, io, tmp.dir, test_id);
    for ([_][]const u8{ abandoned, abandoned_child, abandoned_store, locked, other }) |path| {
        _ = try tmp.dir.statFile(io, path, .{});
    }

    const later = LaterIo.io(io);
    try compressSession(testing.allocator, later, tmp.dir, test_id);
    for ([_][]const u8{ abandoned, abandoned_child, abandoned_store }) |path| {
        try testing.expectError(error.FileNotFound, tmp.dir.statFile(io, path, .{}));
    }
    _ = try tmp.dir.statFile(io, locked, .{});
    _ = try tmp.dir.statFile(io, other, .{});
}

test "compressSession still compresses companion outputs when root is already gz" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = testing.io;

    var journal: Journal = undefined;
    try journal.create(io, tmp.dir, test_id, "/work");
    _ = try journal.user(.{ .text = "hi" }, 1);
    try testing.expect(try journal.compressInPlace(testing.allocator, tmp.dir, test_id ++ extension));
    journal.close();

    try tmp.dir.createDirPath(io, test_id ++ "/output");
    try tmp.dir.writeFile(io, .{ .sub_path = test_id ++ "/output/c1.txt", .data = "spilled\n" });
    try compressSession(testing.allocator, io, tmp.dir, test_id);
    try testing.expectError(error.FileNotFound, tmp.dir.statFile(io, test_id ++ "/output/c1.txt", .{}));
    _ = try tmp.dir.statFile(io, test_id ++ "/output/c1.txt.gz", .{});
}

test "agentNumbers, maxAgentNumber, and readAgentParent handle compressed child journals" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = testing.io;

    var child: Journal = undefined;
    try child.createAgent(io, tmp.dir, test_id, 2, "/work", .{ .parent = test_id });
    _ = try child.user(.{ .text = "task" }, 1);
    child.close();
    try testing.expect(try compressAgentFile(testing.allocator, io, tmp.dir, test_id, 2));

    const nums = try agentNumbers(testing.allocator, io, tmp.dir, test_id);
    defer testing.allocator.free(nums);
    try testing.expectEqualSlices(u32, &.{2}, nums);
    try testing.expectEqual(@as(u32, 2), maxAgentNumber(io, tmp.dir, test_id));
    const parent = try readAgentParent(arena_state.allocator(), io, tmp.dir, test_id, 2);
    try testing.expectEqualStrings(test_id, parent.?);
}
test "title records keep the latest title, clear on empty, and defer until first message" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    {
        var j: Journal = undefined;
        try j.createDeferred(testing.allocator, testing.io, tmp.dir, test_id, "/work");
        try j.setTitle("draft title");
        try testing.expectError(error.FileNotFound, tmp.dir.statFile(testing.io, test_id ++ extension, .{}));
        const snap = try j.snapshot(arena);
        const snap_loaded = try parse(testing.allocator, snap);
        defer snap_loaded.deinit(testing.allocator);
        try testing.expectEqualStrings("draft title", snap_loaded.title.?);
        _ = try j.user(.{ .text = "hello" }, 10);
        try j.setTitle("renamed");
        j.close();
    }
    {
        var j: Journal = undefined;
        const loaded = try j.open(testing.allocator, testing.io, tmp.dir, test_id, null);
        defer loaded.deinit(testing.allocator);
        defer j.close();
        try testing.expectEqualStrings("renamed", loaded.title.?);
        try j.setTitle("");
    }
    {
        var j: Journal = undefined;
        const loaded = try j.open(testing.allocator, testing.io, tmp.dir, test_id, null);
        defer loaded.deinit(testing.allocator);
        defer j.close();
        try testing.expectEqualStrings("", loaded.title.?);
    }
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
    _ = try journal.user(.{ .text = "go" }, 0);
    try journal.usage("fake", .{ .input = 3 });
    _ = try journal.assistant("fake", .{
        .text = "",
        .tool_calls = &.{
            toolCall("call-1", "read", "{}"),
            toolCall("call-2", "read", "{}"),
            toolCall("call-3", "read", "{}"),
        },
    }, &.{
        .{ .view = .{
            .name = "Read",
            .icon = "file",
            .summary = .{ .text = "a file" },
            .body = try content.plainBody(arena, "all of it"),
        } },
        .nothing,
    }, 0);
    var model_part = try content.plainPart(arena, "no");
    model_part.audience = .model_only;
    var ui_part = try content.plainPart(arena, "long");
    ui_part.audience = .ui_only;
    _ = try journal.toolResult("call-1", true, .{ .text = "short" }, &.{ model_part, ui_part }, 0);
    try journal.usage("fake", .{ .input = 9, .output = 1 });

    const file = try read(arena, try journal.snapshot(arena));
    try testing.expectEqual(5, file.path.len);
    try testing.expectEqualStrings("go", file.path[0].user.text);
    const calls = file.path[2].assistant.calls;
    try testing.expectEqualStrings("read", calls[0].name);
    try testing.expectEqualStrings("Read", calls[0].shown.?.view.name.?);
    try testing.expectEqualStrings("file", calls[0].shown.?.view.icon.?);
    try testing.expectEqualStrings("a file", calls[0].shown.?.view.summary.?.text);
    try testing.expectEqualStrings("all of it", calls[0].shown.?.view.body.?[0].bundle.plain().?);
    try testing.expectEqual(.nothing, calls[1].shown.?);
    try testing.expectEqual(null, calls[2].shown);
    try testing.expect(file.path[3].tool_result.is_error);
    try testing.expectEqualStrings("short", file.path[3].tool_result.summary.text);
    const parts = file.path[3].tool_result.parts;
    try testing.expectEqual(2, parts.len);
    try testing.expectEqual(content.Audience.model_only, parts[0].audience);
    try testing.expectEqualStrings("long", parts[1].bundle.plain().?);
    try testing.expectEqual(content.Audience.ui_only, parts[1].audience);
    try testing.expectEqual(provider.Usage{ .input = 9, .output = 1 }, tokens(file.last_request.?));

    // The journal still writes at its end after a snapshot.
    _ = try journal.user(.{ .text = "more" }, 0);
    const again = try read(arena, try journal.snapshot(arena));
    try testing.expectEqual(6, again.path.len);
}

test "a journal in memory holds its records until it is cleared" {
    var journal: Journal = undefined;
    try journal.createMemory(testing.allocator, testing.io, "/work");
    defer journal.close();
    _ = try journal.user(.{ .text = "hi" }, 0);
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const file = try read(arena, try journal.snapshot(arena));
    try testing.expectEqual(1, file.path.len);
    try testing.expectEqualStrings("hi", file.path[0].user.text);

    journal.clear();
    try testing.expectEqual(0, (try read(arena, try journal.snapshot(arena))).path.len);
}

test "child tool_call and tool_result records round-trip without affecting model history or result order" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var journal: Journal = undefined;
    const sid = newId(testing.io);
    try journal.create(testing.io, tmp.dir, &sid, "/work");
    defer journal.close();

    _ = try journal.user(.{ .text = "go" }, 1);
    _ = try journal.assistant("fake/m", .{
        .text = "",
        .thinking = "",
        .tool_calls = &.{toolCall("call-cm", "lua", "{\"script\":\"return 1\"}")},
    }, &.{
        .{ .view = .{ .summary = .{ .text = "return 1" } } },
    }, 2);
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    _ = try journal.toolCallRecord(&.{
        .call_id = "call-cm/1",
        .parent_call_id = "call-cm",
        .name = "read",
        .args = "{\"path\":\"a.txt\"}",
        .shown = .{ .view = .{ .summary = .{ .text = "a.txt" } } },
        .time = 3,
    });
    _ = try journal.toolResultRecord(&.{
        .call_id = "call-cm/1",
        .parent_call_id = "call-cm",
        .is_error = false,
        .summary = .{ .text = "1 line" },
        .parts = try content.plainBody(arena, "1│ hi"),
        .time = 3,
        .elapsed_ms = 340,
        .details = "{\"offset\":1,\"last\":1}",
    });
    _ = try journal.toolCallRecord(&.{
        .call_id = "call-cm/2",
        .parent_call_id = "call-cm",
        .name = "read",
        .args = "{\"path\":\"b.txt\"}",
        .shown = .{ .view = .{ .summary = .{ .text = "b.txt" } } },
        .time = 3,
    });
    _ = try journal.toolResultRecord(&.{
        .call_id = "call-cm/2",
        .parent_call_id = "call-cm",
        .is_error = false,
        .summary = .{ .text = "0 lines" },
        .parts = &.{},
        .time = 3,
    });
    _ = try journal.toolResultWithArtifacts(
        "call-cm",
        false,
        .{},
        try content.plainBody(arena, "hi"),
        &.{},
        4,
        12,
        "{\"code\":0}",
    );

    const bytes = try journal.snapshot(arena);
    const file = try read(arena, bytes);
    try testing.expectEqual(7, file.path.len);
    const call1 = file.path[2].tool_call;
    try testing.expectEqualStrings("call-cm/1", call1.call_id);
    try testing.expectEqualStrings("call-cm", call1.parent_call_id.?);
    try testing.expectEqualStrings("read", call1.name);
    try testing.expectEqualStrings("{\"path\":\"a.txt\"}", call1.args);
    try testing.expectEqualStrings("a.txt", call1.shown.?.view.summary.?.text);
    const res1 = file.path[3].tool_result;
    try testing.expectEqualStrings("call-cm/1", res1.call_id);
    try testing.expectEqualStrings("call-cm", res1.parent_call_id.?);
    try testing.expectEqualStrings("1 line", res1.summary.text);
    try testing.expectEqualStrings("1│ hi", res1.parts[0].bundle.plain().?);
    try testing.expectEqual(@as(?u64, 340), res1.elapsed_ms);
    try testing.expectEqualStrings("{\"offset\":1,\"last\":1}", res1.details.text);
    try testing.expectEqual(@as(?u64, null), file.path[5].tool_result.elapsed_ms);
    try testing.expectEqualStrings("", file.path[5].tool_result.details.text);
    try testing.expectEqual(@as(?[]const u8, null), file.path[6].tool_result.parent_call_id);
    try testing.expectEqualStrings("{\"code\":0}", file.path[6].tool_result.details.text);

    var loaded = try parse(testing.allocator, bytes);
    defer loaded.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 3), loaded.history.len);
    try testing.expectEqualSlices(u32, &.{ 0, 1, 6 }, loaded.history.items(.id));
    try testing.expectEqualStrings("call-cm", loaded.history.items(.message)[2].tool_result.call_id);
}

test "unknown record types degrade cleanly without breaking history or branch chains" {
    const header = "{\"type\":\"session\",\"version\":1,\"id\":\"" ++ test_id ++ "\",\"cwd\":\"/work\",\"time\":1}\n";
    const text = header ++
        "{\"type\":\"user\",\"id\":0,\"parent\":null,\"time\":1,\"text\":\"go\"}\n" ++
        "{\"type\":\"assistant\",\"id\":1,\"parent\":0,\"time\":2,\"model\":\"m\",\"text\":\"\"," ++
        "\"calls\":[{\"id\":\"c1\",\"name\":\"lua\",\"args\":\"{}\"}]}\n" ++
        "{\"type\":\"nested_call\",\"id\":2,\"parent\":1,\"time\":3,\"call_id\":\"c1/1\"," ++
        "\"parent_call_id\":\"c1\",\"name\":\"read\"}\n" ++
        "{\"type\":\"tool_result\",\"id\":3,\"parent\":2,\"time\":4,\"call_id\":\"c1\"," ++
        "\"is_error\":false,\"summary\":{},\"parts\":[]}\n";

    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const file = try read(arena, text);
    try testing.expectEqual(@as(usize, 4), file.path.len);
    try testing.expectEqual(.unknown, std.meta.activeTag(file.path[2]));

    var loaded = try parse(testing.allocator, text);
    defer loaded.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 3), loaded.history.len);
    try testing.expectEqualSlices(u32, &.{ 0, 1, 3 }, loaded.history.items(.id));
    try testing.expectEqualStrings("c1", loaded.history.items(.message)[2].tool_result.call_id);
}

test "surface_remove folds out persisted surfaces and recreating starts at version 1" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var journal: Journal = undefined;
    try journal.createMemory(testing.allocator, testing.io, "/tmp");
    defer journal.close();

    const p1 = [_]Display.Part{.{
        .bundle = .{ .entries = &.{.{ .mime = content.mime_plain, .value = .{ .text = "v1" } }} },
    }};
    const p2 = [_]Display.Part{.{
        .bundle = .{ .entries = &.{.{ .mime = content.mime_plain, .value = .{ .text = "v2" } }} },
    }};
    _ = try journal.surface("dash", "s1", "Dash", &p1, "{\"n\":1}", "", &.{"refresh"}, 2_000_000_000_100);
    _ = try journal.surface("notes", "s1", "Notes", &p1, "", "", &.{}, 2_000_000_000_110);
    _ = try journal.surface("dash", "s1", "Dash 2", &p2, "{\"n\":2}", "", &.{"refresh"}, 2_000_000_000_120);
    _ = try journal.surfaceRemove("dash", 2_000_000_000_130);
    _ = try journal.surface("dash", "s1", "Dash Fresh", &p1, "", "", &.{}, 2_000_000_000_140);
    _ = try journal.surfaceRemove("notes", 2_000_000_000_150);

    const bytes = try journal.snapshot(arena);
    var loaded = try parse(testing.allocator, bytes);
    defer loaded.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 1), loaded.surfaces.len);
    try testing.expectEqualStrings("dash", loaded.surfaces[0].id);
    try testing.expectEqualStrings("Dash Fresh", loaded.surfaces[0].title);
    try testing.expectEqual(@as(u64, 1), loaded.surfaces[0].version);
    try testing.expectEqual(@as(i64, 2_000_000_000_150), loaded.last_time_ms);

    const branched = try std.mem.concat(arena, u8, &.{
        bytes,
        "{\"type\":\"cwd\",\"id\":6,\"parent\":0,\"time\":2000000000160,\"cwd\":\"/other\"}\n",
    });
    var full_loaded = try parse(testing.allocator, branched);
    defer full_loaded.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 1), full_loaded.surfaces.len);
    try testing.expectEqualStrings("dash", full_loaded.surfaces[0].id);
}

test "hydrateSurfaceData ignores corrupted JSON artifact files" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    try writeArtifact(io, tmp.dir, "s-corrupt", "a1.json", "{not valid json");
    try writeArtifact(io, tmp.dir, "s-corrupt", "a2.json", "{\"ok\":true}");

    const bad = try hydrateSurfaceData(testing.allocator, io, tmp.dir, "s-corrupt", "", "a1.json");
    defer if (bad.len > 0) testing.allocator.free(bad);
    try testing.expectEqualStrings("", bad);

    const good = try hydrateSurfaceData(testing.allocator, io, tmp.dir, "s-corrupt", "", "a2.json");
    defer if (good.len > 0) testing.allocator.free(good);
    try testing.expectEqualStrings("{\"ok\":true}", good);
}

test "restart jobs own their arguments and states across session snapshots" {
    var journal: Journal = undefined;
    try journal.createMemory(testing.allocator, testing.io, "/tmp");
    defer journal.close();
    _ = try journal.user(.{ .text = "go" }, 0);
    try journal.restart(false, 318, &.{
        .{
            .id = 32,
            .tool = "deploy",
            .label = "deploy to staging",
            .script = true,
            .call_id = "call-1",
            .args_json = "{\"enabled\":false,\"region\":null}",
            .state = "false",
        },
        .{
            .id = 87,
            .tool = "mcp__worker",
            .label = "worker",
            .call_id = "call-2",
            .args_json = "{\"background\":\"blue\"}",
            .state = "null",
        },
        .{ .id = 95, .tool = "legacy", .state = "{}" },
    });
    var loaded = blk: {
        const bytes = try journal.snapshot(testing.allocator);
        defer testing.allocator.free(bytes);
        var index: usize = 0;
        while (true) : (index += 1) {
            var failing: testing.FailingAllocator = .init(testing.allocator, .{ .fail_index = index });
            const allocator = failing.allocator();
            var restored = parse(allocator, bytes) catch |err| switch (err) {
                error.OutOfMemory => continue,
                else => return err,
            };
            defer restored.deinit(allocator);
            try testing.expectEqual(3, restored.jobsForRestart(318).len);
            try testing.expectEqualStrings("false", restored.restart_jobs[0].state);
            if (!failing.has_induced_failure) break;
        }
        var reopened = try parse(testing.allocator, bytes);
        defer reopened.deinit(testing.allocator);
        try testing.expectEqual(0, reopened.jobsForRestart(null).len);
        try testing.expectEqual(1, reopened.history.len);
        break :blk try parse(testing.allocator, bytes);
    };
    defer loaded.deinit(testing.allocator);
    try testing.expectEqual(318, loaded.restart_id.?);
    try testing.expectEqual(1, loaded.history.len);
    try testing.expectEqual(3, loaded.jobsForRestart(318).len);
    try testing.expectEqual(0, loaded.jobsForRestart(null).len);
    try testing.expectEqual(0, loaded.jobsForRestart(319).len);
    const outer = loaded.restart_jobs[0];
    try testing.expectEqual(32, outer.id);
    try testing.expect(outer.script);
    try testing.expectEqualStrings("deploy", outer.tool);
    try testing.expectEqualStrings("deploy to staging", outer.label);
    try testing.expectEqualStrings("call-1", outer.call_id);
    try testing.expectEqualStrings("{\"enabled\":false,\"region\":null}", outer.args_json.?);
    try testing.expectEqualStrings("false", outer.state);
    const other = loaded.restart_jobs[1];
    try testing.expectEqual(87, other.id);
    try testing.expectEqualStrings("call-2", other.call_id);
    try testing.expectEqualStrings("{\"background\":\"blue\"}", other.args_json.?);
    try testing.expectEqualStrings("null", other.state);
    try testing.expect(loaded.restart_jobs[2].args_json == null);

    _ = try journal.user(.{ .text = "another turn" }, 0);
    const after = try journal.snapshot(testing.allocator);
    defer testing.allocator.free(after);
    var cleared = try parse(testing.allocator, after);
    defer cleared.deinit(testing.allocator);
    try testing.expect(cleared.restart_id == null);
    try testing.expectEqual(0, cleared.restart_jobs.len);
}

test "a legacy restart without job arguments preserves session history" {
    const bytes =
        \\{"type":"session","version":1,"id":"20260102T030405-0123abcd","cwd":"/work","time":1}
        \\{"type":"user","id":0,"parent":null,"time":2,"text":"continue"}
        \\{"type":"restart","id":1,"parent":0,"time":3,"jobs":[{"id":8,"tool":"wait","state":"{}"}]}
        \\
    ;
    var loaded = try parse(testing.allocator, bytes);
    defer loaded.deinit(testing.allocator);
    try testing.expectEqual(1, loaded.history.len);
    try testing.expect(loaded.restart_id == null);
    try testing.expect(loaded.restart_jobs[0].args_json == null);
}

test "restart record carries resume_turn and jobs until a new message or idle restart clears them" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var journal: Journal = undefined;
    try journal.createMemory(testing.allocator, testing.io, "/tmp");
    defer journal.close();

    _ = try journal.user(.{ .text = "go" }, 0);
    _ = try journal.assistant("fake/fake", .{
        .text = "",
        .tool_calls = &.{.{ .id = "c1", .name = "echo", .args_json = "{}" }},
    }, &.{}, 0);
    _ = try journal.toolResult("c1", false, .{}, &plainParts("ok"), 0);
    try journal.restart(true, null, &.{
        .{ .id = 4, .tool = "fetch", .label = "fetch a page", .call_id = "call-2", .state = "{\"step\":2}" },
    });

    {
        const bytes = try journal.snapshot(arena);
        var loaded = try parse(testing.allocator, bytes);
        defer loaded.deinit(testing.allocator);
        try testing.expect(loaded.resume_turn);
        try testing.expectEqual(3, loaded.history.len);
        try testing.expectEqual(1, loaded.restart_jobs.len);
        try testing.expectEqual(4, loaded.restart_jobs[0].id);
        try testing.expectEqualStrings("fetch", loaded.restart_jobs[0].tool);
        try testing.expectEqualStrings("fetch a page", loaded.restart_jobs[0].label);
        try testing.expectEqualStrings("call-2", loaded.restart_jobs[0].call_id);
        try testing.expectEqualStrings("{\"step\":2}", loaded.restart_jobs[0].state);
    }

    _ = try journal.assistant("fake/fake", .{ .text = "continued", .tool_calls = &.{} }, &.{}, 0);
    {
        const bytes = try journal.snapshot(arena);
        var loaded = try parse(testing.allocator, bytes);
        defer loaded.deinit(testing.allocator);
        try testing.expect(!loaded.resume_turn);
        try testing.expectEqual(0, loaded.restart_jobs.len);
    }

    try journal.restart(true, null, &.{});
    try journal.restart(false, null, &.{});
    {
        const bytes = try journal.snapshot(arena);
        var loaded = try parse(testing.allocator, bytes);
        defer loaded.deinit(testing.allocator);
        try testing.expect(!loaded.resume_turn);
    }
}

test "Journal.createAgent removes partial file and closes storage on write failure" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    var journal: Journal = undefined;

    defer create_agent_tw.reset();
    create_agent_tw.errorAlways(.write_header, error.WriteFailed);
    try testing.expectError(
        error.WriteFailed,
        journal.createAgent(io, tmp.dir, "20260102T030405-0123abcd", 1, "/work", .{
            .parent = "20260102T030405-0123abcd",
            .agent = "helper",
            .title = "Helper",
            .depth = 1,
        }),
    );
    try create_agent_tw.end(.reset);
    try testing.expect(journal.storage.inner == .closed);
    journal.close();
    try testing.expectError(
        error.FileNotFound,
        tmp.dir.statFile(io, "20260102T030405-0123abcd/agents/1.jsonl", .{}),
    );
}

test "Journal.openPath closes storage and frees loaded history on repair write failure" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const sid = "20260102T030405-0123abcd";
    {
        var writer: Journal = undefined;
        try writer.create(io, tmp.dir, sid, "/work");
        defer writer.close();
        _ = try writer.user(.{ .text = "run tool" }, 0);
        _ = try writer.assistant("fake/fake", .{
            .text = "",
            .tool_calls = &.{.{ .id = "c1", .name = "echo", .args_json = "{}" }},
        }, &.{}, 0);
    }

    var reopened: Journal = undefined;

    defer open_path_tw.reset();
    open_path_tw.errorAlways(.write_missing_result, error.WriteFailed);
    try testing.expectError(error.WriteFailed, reopened.open(testing.allocator, io, tmp.dir, sid, null));
    try open_path_tw.end(.reset);
    try testing.expect(reopened.storage.inner == .closed);
    reopened.close();
}

test "any session text parses to a valid prefix that parses alone, or fails" {
    try helpers.fuzzBytes(4096, parseAnySession, &.{
        \\{"type":"session","version":1,"id":"20260102T030405-0123abcd","cwd":"/work","time":1}
        \\{"type":"user","id":0,"parent":null,"time":2,"text":"root"}
        \\{"type":"selection","id":1,"parent":0,"time":2,"model":"fake","level":"off"}
        \\{"type":"assistant","id":2,"parent":1,"time":3,"model":"fake","text":"left"}
        \\{"id":3,"parent":0,"type":"user","time":4,"text":"branch"}
        \\{"type":"assistant","id":4,"parent":3,"time":5,"model":"fake","text":"right"}
        \\
        ,
        "{\"type\":\"session\",\"version\":1,\"id\":\"20260102T030405-0123abcd\",\"cwd\":\"/work\",\"time\":1}\n" ++
            "{\"type\":\"user\",\"id\":0,\"parent\":null,\"time\":2,\"text\":\"hi\"}\n" ++
            "{\"type\":\"assistant\",\"id\":1,\"parent\":0,\"time\":3,\"model\":\"m\",\"text\":\"ok\"," ++
            "\"tool_calls\":[{\"id\":\"c1\",\"name\":\"r\",\"args\":\"{}\"}]}\n" ++
            "{\"type\":\"tool_result\",\"id\":2,\"parent\":1,\"time\":4,\"call_id\":\"c1\",\"text\":\"out\"}\n" ++
            "{\"type\":\"usage\",\"id\":3,\"parent\":2,\"time\":5,\"model\":\"m\"," ++
            "\"input\":10,\"output\":5,\"cache_read\":0,\"cache_write\":0}\n" ++
            "{\"type\":\"cwd\",\"id\":4,\"parent\":3,\"time\":6,\"path\":\"/work/sub\"}\n" ++
            "{\"type\":\"title\",\"id\":5,\"parent\":4,\"time\":7,\"title\":\"demo\"}\n" ++
            "{\"type\":\"compaction\",\"id\":6,\"parent\":5,\"time\":8,\"summary\":\"earlier\",\"first_kept\":2}\n" ++
            "{\"type\":\"restart\",\"id\":7,\"parent\":6,\"time\":9,\"resume\":true}\n" ++
            "{\"type\":\"user\",\"id\":8,\"parent\":7,\"time\":10,\"text\":\"trun",
    });
}

fn parseAnySession(text: []const u8) anyerror!void {
    const loaded = parse(testing.allocator, text) catch |err| switch (err) {
        error.Invalid, error.UnsupportedVersion => return,
        error.OutOfMemory => return err,
    };
    defer loaded.deinit(testing.allocator);
    try testing.expect(loaded.valid_len <= text.len);

    const prefix = try parse(testing.allocator, text[0..loaded.valid_len]);
    defer prefix.deinit(testing.allocator);
    try testing.expectEqual(loaded.valid_len, prefix.valid_len);
    try testing.expectEqual(loaded.leaf, prefix.leaf);
    try testing.expectEqual(loaded.added, prefix.added);
    try testing.expectEqual(loaded.resume_turn, prefix.resume_turn);
    try testing.expectEqualStrings(loaded.id, prefix.id);
    try testing.expectEqualDeep(loaded.cwd, prefix.cwd);
    try testing.expectEqualDeep(loaded.title, prefix.title);
    try testing.expectEqualStrings(loaded.vars, prefix.vars);
    try testing.expectEqualStrings(loaded.agent_vars, prefix.agent_vars);
    try testing.expectEqualSlices(u32, loaded.history.items(.id), prefix.history.items(.id));
}

test "Journal persists vars lazily while pending, restores on open, and seals into trimmed headers" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const sid = "20260102T030405-0123abcd";
    var journal: Journal = undefined;
    try journal.createDeferred(testing.allocator, io, tmp.dir, sid, "/work");
    try journal.setVar(.session, "project", "\"/repo\"");
    try journal.setVar(.session, "temp", "1");
    try journal.setVar(.session, "temp", null);
    try journal.setVar(.agent, "phase", "\"plan\"");
    try testing.expectError(error.FileNotFound, tmp.dir.statFile(io, sid ++ extension, .{}));

    _ = try journal.user(.{ .text = "hello" }, 10);
    try journal.setVar(.session, "ticket", "\"CC-1\"");
    try journal.setVar(.session, "project", "\"/repo2\"");
    try journal.setVar(.session, "ticket", null);
    try journal.setVar(.agent, "project", "\"/agent\"");
    _ = try journal.appendPost(.{ .id = 0, .parent = null, .time = 11, .name = "test.sample", .data = "42" }, 11);
    _ = try journal.appendPost(.{ .id = 0, .parent = null, .time = 12, .name = "test.sample", .data = "null" }, 12);
    journal.close();

    var reopened: Journal = undefined;
    const loaded = try reopened.open(testing.allocator, io, tmp.dir, sid, null);
    defer loaded.deinit(testing.allocator);
    defer reopened.close();
    try testing.expectEqualStrings("{\"project\":\"/repo2\"}", loaded.vars);
    try testing.expectEqualStrings("{\"phase\":\"plan\",\"project\":\"/agent\"}", loaded.agent_vars);
    try testing.expectEqual(1, loaded.history.len);

    var trimmed: Io.Writer.Allocating = .init(testing.allocator);
    defer trimmed.deinit();
    const file = try tmp.dir.openFile(io, sid ++ extension, .{});
    defer file.close(io);
    try trim(testing.allocator, io, file, &trimmed.writer);

    var header_arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer header_arena.deinit();
    const first_nl = std.mem.findScalar(u8, trimmed.written(), '\n').?;
    const head = try parseLine(Header, header_arena.allocator(), trimmed.written()[0..first_nl]);
    try testing.expectEqualStrings("{\"project\":\"/repo2\"}", head.sealed.?.vars.?.text);

    const copy_id = "20260102T030406-0123abcd";
    try tmp.dir.writeFile(io, .{ .sub_path = copy_id ++ extension, .data = trimmed.written() });
    var copy: Journal = undefined;
    const kept = try copy.open(testing.allocator, io, tmp.dir, copy_id, null);
    defer kept.deinit(testing.allocator);
    defer copy.close();
    try testing.expectEqualStrings(loaded.vars, kept.vars);
    try testing.expectEqualStrings(loaded.agent_vars, kept.agent_vars);
}

test "a session file keeps the last chosen transcription model" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const sid = "20260102T030405-0123abcd";
    for ([_]?[]const u8{ null, "a/later", "" }) |last| {
        defer tmp.dir.deleteFile(io, sid ++ extension) catch unreachable;
        var journal: Journal = undefined;
        try journal.createDeferred(testing.allocator, io, tmp.dir, sid, "/work");
        try journal.setTranscriptionModel("a/first");
        try testing.expectError(error.FileNotFound, tmp.dir.statFile(io, sid ++ extension, .{}));
        _ = try journal.user(.{ .text = "hello" }, 10);
        if (last) |name| try journal.setTranscriptionModel(name);
        journal.close();

        const text = try tmp.dir.readFileAlloc(io, sid ++ extension, testing.allocator, .limited(1 << 20));
        defer testing.allocator.free(text);
        const linear = try parse(testing.allocator, text);
        defer linear.deinit(testing.allocator);
        try testing.expectEqualStrings(last orelse "a/first", linear.transcription_model.?);
        const branched = try parseBranched(testing.allocator, text, null, false, null);
        defer branched.deinit(testing.allocator);
        try testing.expectEqualStrings(last orelse "a/first", branched.transcription_model.?);
        try testing.expectEqual(1, linear.history.len);
    }
}

test "posts project to model messages and branch snapshots keep every entry" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var journal: Journal = undefined;
    try journal.createMemory(arena, testing.io, "/work");
    defer journal.close();
    _ = try journal.user(.{ .text = "start" }, 1);
    _ = try journal.appendPost(.{
        .id = 0,
        .parent = null,
        .time = 2,
        .name = "test.sample",
        .data = "{\"n\":1}",
    }, 2);
    _ = try journal.appendPost(.{
        .id = 0,
        .parent = null,
        .time = 3,
        .name = "watch.changed",
        .text = "changed",
        .origin = .agent,
        .from = "s/1",
    }, 3);
    _ = try journal.appendPost(.{
        .id = 0,
        .parent = null,
        .time = 4,
        .text = "private note",
        .visibility = .agent,
    }, 4);
    _ = try journal.appendPost(.{
        .id = 0,
        .parent = null,
        .time = 5,
        .text = "for user",
        .visibility = .user,
        .origin = .client,
    }, 5);
    _ = try journal.assistant("m", .{ .text = "reply", .tool_calls = &.{} }, &.{}, 6);
    const text = try journal.snapshot(arena);

    const messages = try branchEntries(arena, text, null, false);
    try testing.expectEqual(@as(usize, 4), messages.len);
    try testing.expectEqualStrings("start", messages[0].message.user.text);
    try testing.expectEqualStrings("watch.changed", messages[1].message.post.name);
    try testing.expectEqualStrings("changed", messages[1].message.post.text);
    try testing.expectEqualStrings("s/1", messages[1].message.post.from);
    try testing.expectEqualStrings("private note", messages[2].message.post.text);
    try testing.expectEqualStrings("reply", messages[3].message.assistant.text);

    const snaps = try branchSnapshots(arena, text, null, false, null);
    try testing.expectEqual(@as(usize, 6), snaps.len);
    try testing.expectEqualStrings("test.sample", snaps[1].body.post.name);
    try testing.expectEqualStrings("{\"n\":1}", snaps[1].body.post.data.?);
    try testing.expectEqualStrings("watch.changed", snaps[2].body.post.name);
    try testing.expectEqualStrings("s/1", snaps[2].body.post.from);
    try testing.expectEqual(Post.Origin.extension, snaps[1].body.post.origin);
    try testing.expectEqual(Post.Origin.agent, snaps[2].body.post.origin);
    try testing.expectEqual(Post.Origin.client, snaps[4].body.post.origin);
    try testing.expectEqualStrings("private note", snaps[3].body.post.text);
    try testing.expectEqual(Post.Visibility.agent, snaps[3].body.post.visibility);
    try testing.expectEqualStrings("for user", snaps[4].body.post.text);

    const earlier = try branchSnapshots(arena, text, 3, false, null);
    try testing.expectEqual(@as(usize, 4), earlier.len);
    try testing.expectEqualStrings("private note", earlier[3].body.post.text);

    const view = try branchSnapshots(arena, text, null, true, null);
    try testing.expectEqual(@as(usize, 4), view.len);
    try testing.expectEqualStrings("start", view[0].body.user.text);
    try testing.expectEqualStrings("watch.changed", view[1].body.post.name);
    try testing.expectEqualStrings("private note", view[2].body.post.text);
    try testing.expectEqualStrings("reply", view[3].body.assistant.text);

    var loaded = try parse(testing.allocator, text);
    defer loaded.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 4), loaded.posts.len);
    try testing.expectEqualStrings("test.sample", loaded.posts[0].name);
    try testing.expectEqualStrings("for user", loaded.posts[3].text);
    try testing.expectEqual(Post.Origin.client, loaded.posts[3].origin);
    try testing.expectEqual(@as(usize, 4), loaded.history.len);
    const loaded_messages = loaded.history.items(.message);
    try testing.expectEqualStrings("start", loaded_messages[0].user.text);
    try testing.expectEqualStrings("watch.changed", loaded_messages[1].post.name);
    try testing.expectEqualStrings("private note", loaded_messages[2].post.text);
    try testing.expectEqualStrings("reply", loaded_messages[3].assistant.text);
}

test "compaction counts posted entries in the model context" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var journal: Journal = undefined;
    try journal.createMemory(arena, testing.io, "/work");
    defer journal.close();
    _ = try journal.user(.{ .text = "start" }, 1);
    _ = try journal.appendPost(.{
        .id = 0,
        .parent = null,
        .time = 2,
        .name = "watch.changed",
        .text = "changed",
    }, 2);
    _ = try journal.appendPost(.{
        .id = 0,
        .parent = null,
        .time = 3,
        .name = "test.sample",
        .data = "1",
    }, 3);
    _ = try journal.assistant("m", .{ .text = "reply", .tool_calls = &.{} }, &.{}, 4);
    _ = try journal.compaction("sum", 1, 10, 4, "m", null);
    const text = try journal.snapshot(arena);

    const view = try branchSnapshots(arena, text, null, true, null);
    try testing.expectEqual(@as(usize, 2), view.len);
    try testing.expectEqualStrings("sum", view[0].body.summary);
    try testing.expectEqualStrings("reply", view[1].body.assistant.text);

    const full = try branchSnapshots(arena, text, null, false, null);
    try testing.expectEqual(@as(usize, 5), full.len);
    try testing.expectEqualStrings("changed", full[1].body.post.text);
    try testing.expectEqualStrings("1", full[2].body.post.data.?);
    try testing.expectEqualStrings("sum", full[4].body.summary);

    var loaded = try parse(testing.allocator, text);
    defer loaded.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 2), loaded.history.len);
    try testing.expectEqualStrings("sum", loaded.history.items(.message)[0].summary);
    try testing.expectEqual(@as(usize, 2), loaded.posts.len);
}

test "branched parse keeps legacy events, readIndex respects hidden events, and trim previews posts" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const sid = "20260102T030405-abcdef99";
    const raw =
        "{\"type\":\"session\",\"version\":1,\"id\":\"" ++ sid ++ "\",\"time\":1,\"cwd\":\"/work\"}\n" ++
        "{\"type\":\"event\",\"id\":0,\"parent\":null,\"time\":2," ++
        "\"source\":\"legacy.hidden\",\"text\":\"secret\",\"visible\":false}\n" ++
        "{\"type\":\"post\",\"id\":1,\"parent\":0,\"time\":3," ++
        "\"name\":\"ci.done\",\"text\":\"build passed\",\"visibility\":\"both\",\"origin\":\"extension\"}\n" ++
        "{\"type\":\"post\",\"id\":2,\"parent\":0,\"time\":4," ++
        "\"name\":\"ci.alt\",\"text\":\"branch preview\",\"visibility\":\"both\",\"origin\":\"extension\"}\n";

    var loaded = try parse(testing.allocator, raw);
    defer loaded.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 2), loaded.posts.len);
    try testing.expectEqualStrings("legacy.hidden", loaded.posts[0].name);
    try testing.expectEqual(Post.Visibility.agent, loaded.posts[0].visibility);
    try testing.expectEqualStrings("ci.alt", loaded.posts[1].name);

    var index_arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer index_arena.deinit();
    const index = try readIndex(index_arena.allocator(), raw);
    try testing.expectEqual(@as(usize, 2), index.branch.len);
    try testing.expect(!index.branch[0].shown);
    try testing.expect(index.branch[1].shown);

    try tmp.dir.writeFile(io, .{ .sub_path = sid ++ extension, .data = raw });
    var trimmed: Io.Writer.Allocating = .init(testing.allocator);
    defer trimmed.deinit();
    const file = try tmp.dir.openFile(io, sid ++ extension, .{});
    defer file.close(io);
    try trim(testing.allocator, io, file, &trimmed.writer);

    const first_nl = std.mem.findScalar(u8, trimmed.written(), '\n').?;
    const head = try parseLine(Header, index_arena.allocator(), trimmed.written()[0..first_nl]);
    try testing.expect(head.sealed.?.has_message);
    try testing.expectEqualStrings("build passed", head.sealed.?.preview.?);
}

test "snapshot on an open journal file does not panic during concurrent appends" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var journal: Journal = undefined;
    const sid = "20260102T030405-abcdef88";
    try journal.create(io, tmp.dir, sid, "/work");
    defer journal.close();
    const payload: [4096]u8 = @splat('x');
    for (0..32) |i| {
        _ = try journal.user(.{ .text = &payload }, @intCast(i + 2));
    }

    var done: std.atomic.Value(bool) = .init(false);
    const Writer = struct {
        fn run(j: *Journal, text: []const u8, flag: *std.atomic.Value(bool)) !void {
            defer flag.store(true, .release);
            for (0..64) |i| {
                _ = try j.user(.{ .text = text }, @intCast(100 + i));
            }
        }
    };
    var writer = try io.concurrent(Writer.run, .{ &journal, &payload, &done });
    defer writer.cancel(io) catch {};

    while (!done.load(.acquire)) {
        const snap = try journal.snapshot(testing.allocator);
        defer testing.allocator.free(snap);
        try testing.expect(snap.len > 0);
    }
    try writer.await(io);
}

test "HistoryIndex incrementally indexes open journals, matches branchSnapshots, and reads only selected lines" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    var journal: Journal = undefined;
    try journal.create(io, tmp.dir, "20260105T060000-abcdef01", "/work");
    defer journal.close();

    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const big_body = try arena.alloc(u8, 64 * 1024);
    @memset(big_body, 'a');

    const first_user = try journal.user(.{ .text = "first prompt" }, 1);
    const calls = [_]provider.ToolCall{.{ .id = "c1", .name = "bash", .args_json = "{}" }};
    _ = try journal.assistant("m", .{ .text = "running", .tool_calls = &calls }, &.{}, 2);
    const nested_parts = [_]content.Part{.{
        .bundle = .{ .entries = &.{.{ .mime = "text/plain", .value = .{ .text = "nested ignored" } }} },
    }};
    const big_parts = [_]content.Part{.{
        .bundle = .{ .entries = &.{.{ .mime = "text/plain", .value = .{ .text = big_body } }} },
    }};
    _ = try journal.toolCallRecord(&.{ .call_id = "c1", .name = "bash", .args = "{}", .time = 3 });
    _ = try journal.toolResultRecord(&.{
        .call_id = "c1",
        .parent_call_id = "outer",
        .is_error = false,
        .parts = &nested_parts,
        .time = 4,
    });
    _ = try journal.toolResultRecord(&.{
        .call_id = "c1",
        .is_error = false,
        .parts = &big_parts,
        .time = 5,
    });
    _ = try journal.appendPost(.{
        .id = 0,
        .parent = null,
        .time = 0,
        .name = "ci.only",
        .data = "{\"n\":1}",
        .visibility = .both,
    }, 6);
    _ = try journal.appendPost(.{
        .id = 0,
        .parent = null,
        .time = 0,
        .name = "ui.note",
        .text = "ui only",
        .visibility = .user,
    }, 7);
    _ = try journal.appendPost(.{
        .id = 0,
        .parent = null,
        .time = 0,
        .name = "watch.msg",
        .text = "for agent",
        .visibility = .agent,
    }, 8);
    _ = try journal.compaction("summary text", 1, 100, 10, "m", null);
    _ = try journal.user(.{ .text = "second prompt" }, 9);
    const a2 = try journal.assistant("m", .{ .text = "after compaction", .tool_calls = &.{} }, &.{}, 10);

    var index: HistoryIndex = .{};
    defer index.deinit(testing.allocator);

    const full_text = try journal.snapshot(arena);
    const expected_full = try branchSnapshots(arena, full_text, null, false, null);
    const got_full = try journal.querySnapshots(testing.allocator, arena, &index, .{}, null);
    try testing.expectEqual(expected_full.len, got_full.total);
    try testing.expectEqual(expected_full.len, got_full.entries.len);
    for (expected_full, got_full.entries) |exp, act| {
        try testing.expectEqual(exp.id, act.id);
        try testing.expectEqual(std.meta.activeTag(exp.body), std.meta.activeTag(act.body));
    }

    const expected_ctx = try branchSnapshots(arena, full_text, null, true, null);
    const got_ctx = try journal.querySnapshots(testing.allocator, arena, &index, .{ .context = true }, null);
    try testing.expectEqual(expected_ctx.len, got_ctx.total);
    try testing.expectEqual(expected_ctx.len, got_ctx.entries.len);
    for (expected_ctx, got_ctx.entries) |exp, act| {
        try testing.expectEqual(exp.id, act.id);
        try testing.expectEqual(std.meta.activeTag(exp.body), std.meta.activeTag(act.body));
    }

    const got_at = try journal.querySnapshots(testing.allocator, arena, &index, .{ .at = first_user }, null);
    try testing.expectEqual(@as(usize, 1), got_at.entries.len);
    try testing.expectEqualStrings("first prompt", got_at.entries[0].body.user.text);

    const bytes_before = index.bytes_read;
    _ = try journal.user(.{ .text = "third prompt" }, 11);
    const users_tail = try journal.querySnapshots(testing.allocator, arena, &index, .{
        .kinds = SnapshotKindSet.initOne(.user),
        .from = .{ .position = -1 },
    }, null);
    const bytes_delta = index.bytes_read - bytes_before;
    try testing.expectEqual(@as(usize, 3), users_tail.total);
    try testing.expectEqual(@as(usize, 1), users_tail.entries.len);
    try testing.expectEqualStrings("third prompt", users_tail.entries[0].body.user.text);
    try testing.expect(bytes_delta < 4096);

    const ctx_at_a2 = try journal.querySnapshots(testing.allocator, arena, &index, .{
        .at = a2,
        .context = true,
        .kinds = SnapshotKindSet.initOne(.summary),
    }, null);
    try testing.expectEqual(@as(usize, 1), ctx_at_a2.total);
    try testing.expectEqualStrings("summary text", ctx_at_a2.entries[0].body.summary);
}

test "an indexed query returns the same entries as a query of the whole branch" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var journal: Journal = undefined;
    try journal.create(io, tmp.dir, "20260105T060000-abcdef03", "/work");
    defer journal.close();

    const read_call = [_]provider.ToolCall{.{ .id = "c1", .name = "read", .args_json = "{}" }};
    const list_call = [_]provider.ToolCall{.{ .id = "c1", .name = "docs__list", .args_json = "{}" }};
    const first = try journal.user(.{ .text = "one" }, 1);
    _ = try journal.assistant("m", .{ .text = "", .tool_calls = &read_call }, &.{}, 2);
    _ = try journal.toolResultRecord(&.{ .call_id = "c1", .is_error = false, .parts = &.{}, .time = 3 });
    _ = try journal.appendPost(.{ .id = 0, .parent = null, .time = 0, .name = "ci.done", .text = "ok" }, 4);
    const hidden = try journal.appendPost(.{
        .id = 0,
        .parent = null,
        .time = 0,
        .name = "ci.note",
        .text = "for the user",
        .visibility = .user,
    }, 5);
    _ = try journal.compaction("summary", 1, 100, 10, "m", null);
    const later = try journal.user(.{ .text = "two" }, 6);
    _ = try journal.assistant("m", .{ .text = "", .tool_calls = &list_call }, &.{}, 7);
    _ = try journal.toolResultRecord(&.{ .call_id = "c1", .is_error = false, .parts = &.{}, .time = 8 });

    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const text = try journal.snapshot(arena);
    var index: HistoryIndex = .{};
    defer index.deinit(testing.allocator);

    const bounds = [_]?HistoryBound{
        null,
        .{ .position = 0 },
        .{ .position = 2 },
        .{ .position = -2 },
        .{ .position = 99 },
        .{ .position = -99 },
        .{ .position = std.math.minInt(i64) },
        .{ .position = std.math.maxInt(i64) },
        .{ .id = first },
        .{ .id = hidden },
        .{ .id = later },
        .{ .id = 999 },
        .{ .id = null },
    };
    const filters = [_]HistoryQuery{
        .{},
        .{ .kinds = .initOne(.assistant) },
        .{ .kinds = .initOne(.tool_result), .tool = "read" },
        .{ .tool = "docs__list" },
        .{ .name = "ci.done" },
        .{ .name = "missing" },
    };
    for ([_]bool{ false, true }) |context| {
        const branch = try branchSnapshots(arena, text, null, context, null);
        for (filters) |filter| for (bounds) |from| for (bounds) |to| {
            var query = filter;
            query.context = context;
            query.from = from;
            query.to = to;
            const expected = try filterAndSliceSnapshots(arena, branch, query);
            const actual = try journal.querySnapshots(testing.allocator, arena, &index, query, null);
            try testing.expectEqual(expected.total, actual.total);
            try testing.expectEqualDeep(expected.entries, actual.entries);
        };
    }
}

test "a history index is read again after the session file is compressed and restored" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const id = "20260105T060000-abcdef05";
    var journal: Journal = undefined;
    try journal.create(io, tmp.dir, id, "/work");
    defer journal.close();
    _ = try journal.user(.{ .text = "one" }, 1);

    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var index: HistoryIndex = .{};
    defer index.deinit(testing.allocator);
    _ = try journal.querySnapshots(testing.allocator, arena, &index, .{}, null);

    try testing.expect(try journal.compressInPlace(testing.allocator, tmp.dir, id ++ ".jsonl"));
    _ = try journal.user(.{ .text = "two" }, 2);

    const page = try journal.querySnapshots(testing.allocator, arena, &index, .{}, null);
    try testing.expectEqual(2, page.entries.len);
    try testing.expectEqualStrings("one", page.entries[0].body.user.text);
    try testing.expectEqualStrings("two", page.entries[1].body.user.text);
}

test "history snapshots keep timestamps, nested calls, result metadata, and top-level call order" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var journal: Journal = undefined;
    try journal.create(io, tmp.dir, "20260105T060000-abcdef09", "/work");
    defer journal.close();

    const calls = [_]provider.ToolCall{
        .{ .id = "c1", .name = "lua", .args_json = "{}" },
        .{ .id = "c2", .name = "read", .args_json = "{}" },
    };
    const nested_part = [_]content.Part{.{
        .bundle = .{ .entries = &.{.{ .mime = content.mime_plain, .value = .{ .text = "nested body" } }} },
    }};
    _ = try journal.user(.{ .text = "hello" }, 1000);
    _ = try journal.assistant("m", .{ .text = "", .tool_calls = &calls }, &.{}, 2000);
    _ = try journal.toolCallRecord(&.{
        .call_id = "n1",
        .parent_call_id = "c1",
        .name = "docs__list",
        .args = "{\"dir\":\"src\"}",
        .time = 2100,
    });
    _ = try journal.toolResultRecord(&.{
        .call_id = "n1",
        .parent_call_id = "c1",
        .is_error = true,
        .parts = &nested_part,
        .time = 2200,
        .details = "{\"code\":2}",
    });
    _ = try journal.toolResultRecord(&.{
        .call_id = "c2",
        .is_error = false,
        .parts = &.{.{
            .bundle = .{ .entries = &.{.{ .mime = content.mime_plain, .value = .{ .text = "second" } }} },
        }},
        .time = 2300,
        .details = "{\"ok\":true}",
    });
    _ = try journal.toolResultRecord(&.{
        .call_id = "c1",
        .is_error = false,
        .parts = &.{.{
            .bundle = .{ .entries = &.{.{ .mime = content.mime_plain, .value = .{ .text = "first" } }} },
        }},
        .time = 2400,
    });
    _ = try journal.appendPost(.{ .id = 0, .parent = null, .time = 0, .name = "ci.done", .text = "ok" }, 2500);
    _ = try journal.compaction("sum", 1, 100, 10, "m", null);

    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const text = try journal.snapshot(arena);
    var index: HistoryIndex = .{};
    defer index.deinit(testing.allocator);

    const branch = try branchSnapshots(arena, text, null, false, null);
    const full = try journal.querySnapshots(testing.allocator, arena, &index, .{}, null);
    try testing.expectEqual(branch.len, full.total);
    try testing.expectEqualDeep(branch, full.entries);

    try testing.expectEqual(@as(usize, 8), full.entries.len);
    try testing.expectEqual(@as(i64, 1000), full.entries[0].time);
    try testing.expectEqual(@as(i64, 2000), full.entries[1].time);
    try testing.expectEqual(@as(i64, 2100), full.entries[2].time);
    try testing.expectEqualStrings("n1", full.entries[2].body.tool_call.call_id);
    try testing.expectEqualStrings("c1", full.entries[2].body.tool_call.parent_call_id);
    try testing.expectEqualStrings("docs__list", full.entries[2].body.tool_call.name);
    try testing.expectEqualStrings("{\"dir\":\"src\"}", full.entries[2].body.tool_call.args_json);
    try testing.expectEqual(@as(i64, 2200), full.entries[3].time);
    try testing.expectEqualStrings("c1", full.entries[3].body.tool_result.parent_call_id.?);
    try testing.expect(full.entries[3].body.tool_result.is_error);
    try testing.expectEqualStrings("nested body", full.entries[3].body.tool_result.text);
    try testing.expectEqualStrings("{\"code\":2}", full.entries[3].body.tool_result.details);
    try testing.expectEqualStrings("c1", full.entries[4].body.tool_result.call_id);
    try testing.expectEqual(@as(i64, 2400), full.entries[4].time);
    try testing.expectEqualStrings("c2", full.entries[5].body.tool_result.call_id);
    try testing.expectEqual(@as(i64, 2300), full.entries[5].time);
    try testing.expectEqualStrings("{\"ok\":true}", full.entries[5].body.tool_result.details);
    try testing.expectEqual(@as(i64, 2500), full.entries[6].time);
    try testing.expectEqual(.summary, std.meta.activeTag(full.entries[7].body));

    const tool_branch = try filterAndSliceSnapshots(arena, branch, .{ .tool = "docs__list" });
    const tool_idx = try journal.querySnapshots(testing.allocator, arena, &index, .{ .tool = "docs__list" }, null);
    try testing.expectEqual(@as(usize, 2), tool_idx.total);
    try testing.expectEqual(tool_branch.total, tool_idx.total);
    try testing.expectEqualDeep(tool_branch.entries, tool_idx.entries);

    const ctx_branch = try branchSnapshots(arena, text, null, true, null);
    const ctx_idx = try journal.querySnapshots(testing.allocator, arena, &index, .{ .context = true }, null);
    try testing.expectEqualDeep(ctx_branch, ctx_idx.entries);
    for (ctx_idx.entries) |entry| {
        try testing.expect(entry.body != .tool_call);
        if (entry.body == .tool_result) try testing.expect(entry.body.tool_result.parent_call_id == null);
    }
}

test "history filters match text, time bounds, limit, and script visibility identically" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var journal: Journal = undefined;
    try journal.create(io, tmp.dir, "20260105T060000-abcdef10", "/work");
    defer journal.close();

    const calls = [_]provider.ToolCall{
        .{ .id = "c1", .name = "read", .args_json = "{\"path\":\"Readme.MD\"}" },
    };
    _ = try journal.user(.{ .text = "First Prompt" }, 1000);
    _ = try journal.assistant("m", .{ .text = "Checking", .thinking = "Plan", .tool_calls = &calls }, &.{}, 2000);
    _ = try journal.toolResultRecord(&.{
        .call_id = "c1",
        .is_error = true,
        .parts = &.{.{
            .bundle = .{ .entries = &.{.{ .mime = content.mime_plain, .value = .{ .text = "missing" } }} },
        }},
        .time = 3000,
        .details = "{\"reason\":\"No File\"}",
    });
    _ = try journal.appendPost(.{
        .id = 0,
        .parent = null,
        .time = 0,
        .name = "ci.data",
        .data = "{\"secret\":\"HiddenVal\"}",
    }, 4000);
    _ = try journal.appendPost(.{
        .id = 0,
        .parent = null,
        .time = 0,
        .name = "ui.note",
        .text = "user only",
        .visibility = .user,
    }, 5000);
    _ = try journal.appendPost(.{
        .id = 0,
        .parent = null,
        .time = 0,
        .name = "ci.done",
        .text = "all green",
        .data = "{\"token\":\"TopSecret\"}",
    }, 6000);

    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const raw = try journal.snapshot(arena);
    const branch = try branchSnapshots(arena, raw, null, false, null);
    var index: HistoryIndex = .{};
    defer index.deinit(testing.allocator);

    for ([_][]const u8{ "No File", "HiddenVal", "TopSecret", "ci.data" }) |needle| {
        const matches = try journal.querySnapshots(testing.allocator, arena, &index, .{ .text = needle }, null);
        try testing.expectEqual(0, matches.total);
    }
    const queries = [_]HistoryQuery{
        .{ .text = "first prompt" },
        .{ .text = "readme.md" },
        .{ .text = "\"reason\":\"no file\"" },
        .{ .text = "topsecret", .script_visible = false },
        .{ .text = "topsecret", .script_visible = true },
        .{ .text = "hiddenval", .script_visible = true },
        .{ .since_ms = 2000, .until_ms = 5000 },
        .{ .tool = "read", .since_ms = 3000 },
        .{ .limit = 2 },
        .{ .from = .{ .position = 2 }, .limit = 2 },
        .{ .script_visible = true },
    };
    for (queries) |query| {
        const expected = try filterAndSliceSnapshots(arena, branch, query);
        const actual = try journal.querySnapshots(testing.allocator, arena, &index, query, null);
        try testing.expectEqual(expected.total, actual.total);
        try testing.expectEqualDeep(expected.entries, actual.entries);
    }

    _ = try journal.appendPost(.{
        .id = 0,
        .parent = null,
        .time = 0,
        .name = "ci.details",
        .result = .{ .details = .{ .text = "false" } },
    }, 7000);
    _ = try journal.appendPost(.{
        .id = 0,
        .parent = null,
        .time = 0,
        .name = "ci.alert",
        .result = .{
            .content = .{ .json = .{ .text = "false" } },
            .details = .{},
            .presentation = .hidden,
        },
    }, 8000);
    const script_all = try journal.querySnapshots(testing.allocator, arena, &index, .{ .script_visible = true }, null);
    try testing.expectEqual(@as(usize, 5), script_all.total);
    const shown = script_all.entries[4].body.post.result.?;
    try testing.expectEqualStrings("false", shown.content.?.json.written());
    try testing.expect(shown.details == null);
    try testing.expect(script_all.entries[3].body.post.data == null);

    const matches_json = try journal.querySnapshots(testing.allocator, arena, &index, .{ .text = "false" }, null);
    try testing.expectEqual(1, matches_json.total);
    try testing.expectEqualStrings("ci.alert", matches_json.entries[0].body.post.name);

    const tracked = try journal.querySnapshots(testing.allocator, arena, &index, .{
        .tool = "read",
        .since_ms = 3000,
    }, null);
    try testing.expectEqual(@as(usize, 1), tracked.total);
    try testing.expectEqualStrings("c1", tracked.entries[0].body.tool_result.call_id);

    const extra_sid = "20260105T060000-abcdef11";
    const extra_header =
        "{\"type\":\"session\",\"version\":1,\"id\":\"" ++ extra_sid ++ "\",\"time\":1,\"cwd\":\"/work\"}\n" ++
        "{\"type\":\"user\",\"id\":0,\"parent\":null,\"time\":10,\"text\":\"\",\"from\":\"s/1\"}\n";
    try tmp.dir.writeFile(io, .{ .sub_path = extra_sid ++ extension, .data = extra_header });
    var extra_journal: Journal = undefined;
    var extra_loaded = try extra_journal.open(testing.allocator, io, tmp.dir, extra_sid, null);
    defer extra_loaded.deinit(testing.allocator);
    defer extra_journal.close();
    const docs_calls = [_]provider.ToolCall{.{ .id = "c1", .name = "docs__list", .args_json = "{}" }};
    _ = try extra_journal.assistant("m", .{ .text = "", .tool_calls = &docs_calls }, &.{}, 20);
    _ = try extra_journal.toolResultRecord(&.{
        .call_id = "c1",
        .is_error = false,
        .parts = &.{
            .{ .bundle = .{ .entries = &.{.{ .mime = content.mime_plain, .value = .{ .text = "foo" } }} } },
            .{ .bundle = .{ .entries = &.{.{ .mime = content.mime_plain, .value = .{ .text = "bar" } }} } },
        },
        .time = 30,
    });
    _ = try extra_journal.toolResultRecord(&.{
        .call_id = "c1",
        .is_error = false,
        .parts = &.{.{
            .file = .{ .path = "/work/a.txt", .start = 1 },
            .bundle = .{ .entries = &.{.{ .mime = content.mime_plain, .value = .{ .text = "line" } }} },
        }},
        .time = 40,
    });
    const extra_raw = try extra_journal.snapshot(arena);
    const extra_branch = try branchSnapshots(arena, extra_raw, null, false, null);
    var extra_index: HistoryIndex = .{};
    defer extra_index.deinit(testing.allocator);
    for ([_]HistoryQuery{
        .{ .script_visible = true },
        .{ .text = "docs.list" },
        .{ .text = "foobar" },
        .{ .text = "1│ line" },
    }) |q| {
        const expected = try filterAndSliceSnapshots(arena, extra_branch, q);
        const actual = try extra_journal.querySnapshots(testing.allocator, arena, &extra_index, q, null);
        try testing.expectEqual(expected.total, actual.total);
        try testing.expectEqualDeep(expected.entries, actual.entries);
    }
    const dotted = try extra_journal.querySnapshots(testing.allocator, arena, &extra_index, .{
        .text = "docs.list",
    }, null);
    try testing.expectEqual(@as(usize, 1), dotted.total);
    const joined = try extra_journal.querySnapshots(testing.allocator, arena, &extra_index, .{
        .text = "foobar",
    }, null);
    try testing.expectEqual(@as(usize, 1), joined.total);
    const numbered = try extra_journal.querySnapshots(testing.allocator, arena, &extra_index, .{
        .text = "1│ line",
    }, null);
    try testing.expectEqual(@as(usize, 1), numbered.total);
    const legacy_vis = try extra_journal.querySnapshots(testing.allocator, arena, &extra_index, .{
        .kinds = .initOne(.post),
        .script_visible = true,
    }, null);
    try testing.expectEqual(@as(usize, 0), legacy_vis.total);
}

test "an indexed query from an entry id reads only the records it returns" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var journal: Journal = undefined;
    try journal.create(io, tmp.dir, "20260105T060000-abcdef04", "/work");
    defer journal.close();

    const text: [16 * 1024]u8 = @splat('x');
    for (0..8) |_| _ = try journal.assistant("m", .{ .text = &text, .tool_calls = &.{} }, &.{}, 1);
    const prompt = try journal.user(.{ .text = "next" }, 2);
    const reply = try journal.assistant("m", .{ .text = "short", .tool_calls = &.{} }, &.{}, 3);

    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var index: HistoryIndex = .{};
    defer index.deinit(testing.allocator);
    _ = try journal.querySnapshots(testing.allocator, arena, &index, .{ .from = .{ .position = -1 } }, null);

    const before = index.bytes_read;
    const page = try journal.querySnapshots(testing.allocator, arena, &index, .{
        .kinds = .initOne(.assistant),
        .from = .{ .id = prompt },
    }, null);
    try testing.expectEqual(9, page.total);
    try testing.expectEqual(1, page.entries.len);
    try testing.expectEqual(reply, page.entries[0].id);
    try testing.expect(index.bytes_read - before < 1024);
}

test "HistoryIndex handles reordered JSON keys, legacy user.from posts, crash damage at EOF, and memory journals" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const sid = "20260105T070000-abcdef02";
    const raw =
        "{\"type\":\"session\",\"version\":1,\"id\":\"" ++ sid ++ "\",\"time\":1,\"cwd\":\"/work\"}\n" ++
        "{\"id\":0,\"parent\":null,\"type\":\"user\",\"time\":2,\"text\":\"reordered\"}\n" ++
        "{\"type\":\"user\",\"id\":1,\"parent\":0,\"time\":3,\"text\":\"from peer\",\"from\":\"s/1\"}\n" ++
        "{\"type\":\"assistant\",\"id\":2,\"parent\":1,\"time\":4,\"model\":\"m\"," ++
        "\"calls\":[{\"id\":\"c1\",\"name\":\"read\",\"args\":\"{}\"}]}\n" ++
        "{\"type\":\"tool_result\",\"id\":3,\"parent\":2,\"time\":5," ++
        "\"parts\":[],\"is_error\":false,\"call_id\":\"c1\"}\n" ++
        "{\"type\":\"user\",\"id\":4,\"parent\":3,\"time\":6,\"text\":\"cut\x00line\"}\n";
    try tmp.dir.writeFile(io, .{ .sub_path = sid ++ extension, .data = raw });

    var journal: Journal = undefined;
    var loaded = try journal.open(testing.allocator, io, tmp.dir, sid, null);
    defer loaded.deinit(testing.allocator);
    defer journal.close();

    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var index: HistoryIndex = .{};
    defer index.deinit(testing.allocator);

    const posts = try journal.querySnapshots(testing.allocator, arena, &index, .{
        .kinds = SnapshotKindSet.initOne(.post),
    }, null);
    try testing.expectEqual(@as(usize, 1), posts.total);
    try testing.expectEqual(@as(usize, 1), posts.entries.len);
    try testing.expectEqualStrings("from peer", posts.entries[0].body.post.text);

    const users = try journal.querySnapshots(testing.allocator, arena, &index, .{
        .kinds = SnapshotKindSet.initOne(.user),
    }, null);
    try testing.expectEqual(@as(usize, 1), users.total);
    try testing.expectEqualStrings("reordered", users.entries[0].body.user.text);

    var mem_journal: Journal = undefined;
    try mem_journal.createMemory(testing.allocator, io, "/work");
    defer mem_journal.close();
    _ = try mem_journal.user(.{ .text = "mem one" }, 1);
    _ = try mem_journal.user(.{ .text = "mem two" }, 2);

    var mem_index: HistoryIndex = .{};
    defer mem_index.deinit(testing.allocator);
    const mem_tail = try mem_journal.querySnapshots(testing.allocator, arena, &mem_index, .{
        .kinds = SnapshotKindSet.initOne(.user),
        .from = .{ .position = -1 },
    }, null);
    try testing.expectEqual(@as(usize, 2), mem_tail.total);
    try testing.expectEqual(@as(usize, 1), mem_tail.entries.len);
    try testing.expectEqualStrings("mem two", mem_tail.entries[0].body.user.text);
}

test "Display.Part JSON decode rejects parts nested deeper than max_depth" {
    const gpa = testing.allocator;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const buildNested = struct {
        fn build(alloc: Allocator, levels: usize) ![]const u8 {
            var buf: std.ArrayList(u8) = .empty;
            for (0..levels) |i| {
                if (i > 0) try buf.appendSlice(alloc, ",\"parts\":[");
                try buf.appendSlice(alloc, "{\"caption\":\"x\"");
            }
            for (0..levels) |i| {
                if (i > 0) try buf.append(alloc, ']');
                try buf.append(alloc, '}');
            }
            return buf.items;
        }
    }.build;

    const ok_json = try buildNested(arena, content.max_depth);
    const parsed_ok = try std.json.parseFromSliceLeaky(Display.Part, arena, ok_json, .{});
    try testing.expectEqualStrings("x", parsed_ok.caption.?);
    const val_ok = try std.json.parseFromSliceLeaky(std.json.Value, arena, ok_json, .{});
    const parsed_val_ok = try std.json.parseFromValueLeaky(Display.Part, arena, val_ok, .{});
    try testing.expectEqualStrings("x", parsed_val_ok.caption.?);

    const deep_json = try buildNested(arena, content.max_depth + 1);
    try testing.expectError(
        error.UnexpectedToken,
        std.json.parseFromSliceLeaky(Display.Part, arena, deep_json, .{}),
    );
    const val_deep = try std.json.parseFromSliceLeaky(std.json.Value, arena, deep_json, .{});
    try testing.expectError(
        error.UnexpectedToken,
        std.json.parseFromValueLeaky(Display.Part, arena, val_deep, .{}),
    );
}

test "Journal.user persists voice medium and typed length, and omits their defaults" {
    var tmp: testing.TmpDir = testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = testing.io;
    const session_id = "20260401T120000-voice001";
    {
        var journal: Journal = undefined;
        try journal.create(io, tmp.dir, session_id, ".");
        defer journal.close();
        _ = try journal.user(.{ .text = "typed line", .medium = .text }, 2);
        _ = try journal.user(.{ .text = "spoken line", .medium = .voice }, 3);
        _ = try journal.user(.{ .text = "typed\nspoken", .medium = .voice, .typed = "typed\n".len }, 4);
    }
    const raw = try tmp.dir.readFileAlloc(io, session_id ++ extension, testing.allocator, .limited(64 * 1024));
    defer testing.allocator.free(raw);
    try testing.expect(std.mem.find(u8, raw, "\"medium\":\"voice\"") != null);
    try testing.expect(std.mem.find(u8, raw, "\"medium\":\"text\"") == null);

    var reopened: Journal = undefined;
    const loaded = try reopened.open(testing.allocator, io, tmp.dir, session_id, null);
    defer loaded.deinit(testing.allocator);
    defer reopened.close();
    const msgs = loaded.history.items(.message);
    try testing.expectEqual(@as(usize, 3), msgs.len);
    try testing.expectEqual(0, msgs[1].user.typed);
    try testing.expectEqual("typed\n".len, msgs[2].user.typed);
    try testing.expectEqual(1, std.mem.count(u8, raw, "\"typed\":"));
    try testing.expectEqual(protocol.PromptMedium.text, msgs[0].user.medium);
    try testing.expectEqualStrings("typed line", msgs[0].user.text);
    try testing.expectEqual(protocol.PromptMedium.voice, msgs[1].user.medium);
    try testing.expectEqualStrings("spoken line", msgs[1].user.text);
}

test "Journal.last_transcript_id advances only on transcript records" {
    const io = testing.io;
    var journal: Journal = undefined;
    try journal.createMemory(testing.allocator, io, "/work");
    defer journal.close();

    try testing.expectEqual(@as(?u32, null), journal.last_transcript_id);
    try journal.selection("fake/m", .off);
    try testing.expectEqual(@as(?u32, null), journal.last_transcript_id);
    try journal.setTitle("title");
    try testing.expectEqual(@as(?u32, null), journal.last_transcript_id);
    try journal.setVar(.session, "k", "1");
    try testing.expectEqual(@as(?u32, null), journal.last_transcript_id);
    try journal.changeDir("/other");
    try testing.expectEqual(@as(?u32, null), journal.last_transcript_id);
    _ = try journal.surface("s1", "a", "t", &.{}, "", "", &.{}, 1);
    try testing.expectEqual(@as(?u32, null), journal.last_transcript_id);
    try journal.usage("fake/m", .{});
    try testing.expectEqual(@as(?u32, null), journal.last_transcript_id);

    const user_id = try journal.user(.{ .text = "hello" }, 2);
    try testing.expectEqual(@as(?u32, user_id), journal.last_transcript_id);
    try journal.usage("fake/m", .{ .input = 10 });
    try testing.expectEqual(@as(?u32, user_id), journal.last_transcript_id);
    try journal.setTitle("renamed");
    try testing.expectEqual(@as(?u32, user_id), journal.last_transcript_id);

    const reply_id = try journal.assistant("fake/m", .{ .text = "hi", .tool_calls = &.{} }, &.{}, 3);
    try testing.expectEqual(@as(?u32, reply_id), journal.last_transcript_id);
    try journal.usage("fake/m", .{ .output = 5 });
    try testing.expectEqual(@as(?u32, reply_id), journal.last_transcript_id);

    const display_id = try journal.display(&.{}, 4);
    try testing.expectEqual(@as(?u32, display_id), journal.last_transcript_id);
    const hidden_post = try journal.appendPost(
        .{ .id = 0, .parent = null, .time = 5, .text = "hidden", .visibility = .agent },
        5,
    );
    try testing.expectEqual(@as(?u32, display_id), journal.last_transcript_id);
    try testing.expect(hidden_post > display_id);
    _ = try journal.toolCallRecord(&.{
        .call_id = "h1",
        .name = "secret",
        .shown = .nothing,
        .time = 5,
    });
    try testing.expectEqual(@as(?u32, display_id), journal.last_transcript_id);
    const post_id = try journal.appendPost(
        .{ .id = 0, .parent = null, .time = 5, .text = "note", .visibility = .user },
        5,
    );
    try testing.expectEqual(@as(?u32, post_id), journal.last_transcript_id);

    journal.clear();
    try testing.expectEqual(@as(?u32, null), journal.last_transcript_id);
}

test "Journal.snapshot runs safely during materialization, compression, and inflation" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const sid = "20260401T120000-lock0001";
    var journal: Journal = undefined;
    try journal.createDeferred(testing.allocator, io, tmp.dir, sid, "/work");
    defer journal.close();

    const Reader = struct {
        fn run(j: *Journal, worker_io: Io, stop: *std.atomic.Value(bool)) !void {
            while (!stop.load(.acquire)) {
                const text = try j.snapshot(testing.allocator);
                defer testing.allocator.free(text);
                try testing.expect(text.len > 0);
                try Io.sleep(worker_io, .fromMilliseconds(1), .awake);
            }
        }
    };

    var stop: std.atomic.Value(bool) = .init(false);
    var reader = try io.concurrent(Reader.run, .{ &journal, io, &stop });
    defer {
        stop.store(true, .release);
        reader.await(io) catch {};
    }

    try journal.setTitle("before");
    _ = try journal.user(.{ .text = "materialize" }, 1);
    _ = try journal.assistant("fake/m", .{ .text = "reply", .tool_calls = &.{} }, &.{}, 2);
    try testing.expect(try journal.compressInPlace(testing.allocator, tmp.dir, sid ++ extension));
    _ = try journal.user(.{ .text = "inflate" }, 3);
    try testing.expect(journal.isPlainFile());

    stop.store(true, .release);
    try reader.await(io);
}
