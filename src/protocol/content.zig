//! Styled content produced by tool renderers and owned by protocol messages.

const std = @import("std");

const deep = @import("../base/owned.zig");
const protocol = @import("protocol.zig");
const Json = protocol.Json;

/// Styled spans. A newline inside a span starts a new line.
pub const Content = []const Span;

pub const Span = struct {
    text: []const u8,
    style: Style = .{},
};

/// Semantic role for a span, styled by the UI's theme instead of hardcoding
/// colors. `hint` labels a keybinding and its action.
pub const Role = enum {
    normal,
    muted,
    accent,
    added,
    removed,
    warning,
    err,
    hint,

    /// Parses a role name used in Lua and JSON options. `"error"` maps to `.err`.
    pub fn parse(raw: []const u8) ?Role {
        if (std.mem.eql(u8, raw, "error")) return .err;
        const known = std.meta.stringToEnum(Role, raw) orelse return null;
        return if (known == .err) null else known;
    }

    /// Returns the role name used in Lua and JSON options.
    pub fn name(self: Role) []const u8 {
        return if (self == .err) "error" else @tagName(self);
    }
};

/// Styling a tool may set on its own words. The UI owns the colors, the
/// background, the width, the wrapping and the placement. A field that is
/// missing in JSON has its default value.
pub const Style = struct {
    /// Use bold text. Defaults to false.
    bold: bool = false,
    /// Use italic text. Defaults to false.
    italic: bool = false,
    /// Semantic color role. Defaults to `normal`.
    role: Role = .normal,
    /// Text at the start of a line that is not content, such as a line
    /// number. Wrapped lines align after it. Selection leaves it out.
    prefix: bool = false,

    /// Writes only the fields that differ from their default.
    pub fn jsonStringify(self: Style, json: *std.json.Stringify) std.Io.Writer.Error!void {
        try json.beginObject();
        const defaults: Style = .{};
        inline for (@typeInfo(Style).@"struct".field_names) |name| {
            const value = @field(self, name);
            if (!std.meta.eql(value, @field(defaults, name))) {
                try json.objectField(name);
                try json.write(value);
            }
        }
        try json.endObject();
    }
};

/// One plain span.
pub fn text(arena: std.mem.Allocator, value: []const u8) std.mem.Allocator.Error!Content {
    return spans(arena, &.{.{ .text = value }});
}

/// One span in a role.
pub fn role(
    arena: std.mem.Allocator,
    value: []const u8,
    which: Role,
) std.mem.Allocator.Error!Content {
    return spans(arena, &.{.{ .text = value, .style = .{ .role = which } }});
}

pub fn spans(arena: std.mem.Allocator, items: []const Span) std.mem.Allocator.Error!Content {
    return arena.dupe(Span, items);
}

/// The text of every span, joined.
pub fn plain(arena: std.mem.Allocator, content: Content) std.mem.Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (content) |span| try out.appendSlice(arena, span.text);
    return out.items;
}

/// The length of the start of a UTF-8 character at the end of `bytes`
/// that needs more bytes, or 0.
pub fn partialEnd(bytes: []const u8) usize {
    var start = bytes.len;
    while (start > 0 and bytes.len - start < 3) {
        start -= 1;
        if (bytes[start] & 0xC0 == 0x80) continue;
        const len = std.unicode.utf8ByteSequenceLength(bytes[start]) catch return 0;
        return if (len > bytes.len - start) bytes.len - start else 0;
    }
    return 0;
}

/// `limit`, or less so that `bytes[0..limit]` does not end inside a UTF-8
/// character that goes on after it.
pub fn cut(bytes: []const u8, limit: usize) usize {
    if (limit >= bytes.len) return bytes.len;
    if (bytes[limit] & 0xC0 != 0x80) return limit;
    return limit - partialEnd(bytes[0..limit]);
}

/// Content in one owned text buffer, so it can cross threads and free in one
/// step. The text is valid UTF-8 and breaks lines with `\n` only. An empty
/// block draws nothing.
pub const Block = struct {
    /// UTF-8 text.
    text: []const u8 = "",
    /// Styled ranges in the text.
    runs: []const Run = &.{},

    /// A styled byte range in the block.
    pub const Run = struct {
        /// Zero-based byte offset.
        start: u32,
        /// Length in bytes.
        len: u32,
        /// A style that is missing in JSON is the default style.
        style: Style = .{},

        /// Leaves out a default style.
        pub fn jsonStringify(self: Run, json: *std.json.Stringify) std.Io.Writer.Error!void {
            try json.beginObject();
            try json.objectField("start");
            try json.write(self.start);
            try json.objectField("len");
            try json.write(self.len);
            if (!std.meta.eql(self.style, .{})) {
                try json.objectField("style");
                try json.write(self.style);
            }
            try json.endObject();
        }
    };

    /// Copies `content`, replacing invalid UTF-8 with U+FFFD and normalizing CR
    /// / CRLF to LF.
    pub fn init(gpa: std.mem.Allocator, content: Content) std.mem.Allocator.Error!Block {
        var total_len: usize = 0;
        var non_empty: usize = 0;
        for (content) |span| {
            total_len += span.text.len;
            non_empty += @intFromBool(span.text.len > 0);
        }
        if (total_len == 0) return .{};
        var out: std.ArrayList(u8) = try .initCapacity(gpa, total_len);
        defer out.deinit(gpa);
        var runs: std.ArrayList(Run) = try .initCapacity(gpa, non_empty);
        defer runs.deinit(gpa);
        for (content) |span| {
            if (span.text.len == 0) continue;
            const start = out.items.len;
            if (std.unicode.utf8ValidateSlice(span.text) and std.mem.findScalar(u8, span.text, '\r') == null) {
                try out.appendSlice(gpa, span.text);
            } else {
                try out.print(gpa, "{f}", .{std.unicode.fmtUtf8(span.text)});
                var write = start;
                var read = start;
                while (read < out.items.len) : (read += 1) {
                    var byte = out.items[read];
                    if (byte == '\r') {
                        if (read + 1 < out.items.len and out.items[read + 1] == '\n') {
                            read += 1;
                        }
                        byte = '\n';
                    }
                    out.items[write] = byte;
                    write += 1;
                }
                out.shrinkRetainingCapacity(write);
            }
            if (out.items.len > start) {
                runs.appendAssumeCapacity(.{
                    .start = @intCast(start),
                    .len = @intCast(out.items.len - start),
                    .style = span.style,
                });
            }
        }
        const owned = try out.toOwnedSlice(gpa);
        errdefer gpa.free(owned);
        return .{ .text = owned, .runs = try runs.toOwnedSlice(gpa) };
    }

    /// A copy that `gpa` owns.
    pub fn dupe(self: Block, gpa: std.mem.Allocator) std.mem.Allocator.Error!Block {
        return deep.dupe(gpa, self);
    }

    pub fn deinit(self: Block, gpa: std.mem.Allocator) void {
        deep.deinit(gpa, self);
    }

    /// The block as spans that borrow its text.
    pub fn spans(self: Block, arena: std.mem.Allocator) std.mem.Allocator.Error!Content {
        const items = try arena.alloc(Span, self.runs.len);
        for (items, self.runs) |*item, run| item.* = .{ .text = self.slice(run), .style = run.style };
        return items;
    }

    pub fn slice(self: Block, run: Run) []const u8 {
        std.debug.assert(run.start <= self.text.len);
        std.debug.assert(run.len <= self.text.len - run.start);
        return self.text[run.start..][0..run.len];
    }
};

pub const mime_plain = "text/plain";
pub const mime_segments = "application/vnd.jig.segments+json";
pub const mime_input = "application/vnd.jig.input+json";
pub const mime_diff = "text/x-diff";
pub const mime_markdown = "text/markdown";
pub const mime_mermaid = "text/vnd.mermaid";
pub const mime_html = "text/html";
pub const mime_svg = "image/svg+xml";

/// Declarative text input payload (`application/vnd.jig.input+json`).
pub const PartInput = struct {
    /// Registered action name to invoke via `action_run`.
    action: []const u8,
    /// Optional placeholder shown when the field is empty.
    placeholder: ?[]const u8 = null,
    /// Optional submit button label. UIs fall back to `"Submit"`.
    label: ?[]const u8 = null,
    /// Optional submit button icon name.
    icon: ?[]const u8 = null,
    /// Optional initial text value.
    value: ?[]const u8 = null,
    /// Optional key under which submitted text is merged into `args`. Defaults to `"text"`.
    field: ?[]const u8 = null,
    /// Optional JSON object of base arguments merged before `[field]`.
    args: Json = .{},

    pub fn jsonStringify(self: PartInput, json: *std.json.Stringify) std.Io.Writer.Error!void {
        try json.beginObject();
        try json.objectField("action");
        try json.write(self.action);
        if (self.placeholder) |placeholder| {
            try json.objectField("placeholder");
            try json.write(placeholder);
        }
        if (self.label) |label| {
            try json.objectField("label");
            try json.write(label);
        }
        if (self.icon) |icon| {
            try json.objectField("icon");
            try json.write(icon);
        }
        if (self.value) |value| {
            try json.objectField("value");
            try json.write(value);
        }
        if (self.field) |field| {
            try json.objectField("field");
            try json.write(field);
        }
        if (self.args.text.len > 0) {
            try json.objectField("args");
            try json.write(self.args);
        }
        try json.endObject();
    }

    pub fn dupe(self: PartInput, gpa: std.mem.Allocator) std.mem.Allocator.Error!PartInput {
        return deep.dupe(gpa, self);
    }

    pub fn deinit(self: PartInput, gpa: std.mem.Allocator) void {
        deep.deinit(gpa, self);
    }
};

/// Returns whether `pattern` (exact MIME type, `type/*`, or `*/*`) matches `mime`.
pub fn mimeMatches(pattern: []const u8, mime: []const u8) bool {
    if (std.mem.eql(u8, pattern, "*/*")) return mime.len > 0;
    if (std.mem.endsWith(u8, pattern, "/*")) {
        return std.mem.startsWith(u8, mime, pattern[0 .. pattern.len - 1]);
    }
    return std.mem.eql(u8, pattern, mime);
}

/// Content of a part that `content_read` returns.
pub const Deferred = struct {
    /// Opaque ID for `content_read`.
    id: []const u8,
    /// MIME type of the source.
    mime: []const u8,
    /// Size of the source in bytes.
    bytes: u64,
    /// Size at which the source shows when it is a PNG, JPEG, GIF, or WebP
    /// image. For a JPEG, this is the size after the rotation in its Exif data.
    image_size: ?ImageSize = null,

    /// Text that stands in for a source without a caption, such as `[text/csv]`.
    pub fn placeholder(arena: std.mem.Allocator, mime: []const u8) std.mem.Allocator.Error![]const u8 {
        return arena.print("[{s}]", .{mime});
    }

    /// Whether `caption` is the placeholder of this content.
    pub fn isPlaceholder(self: Deferred, caption: []const u8) bool {
        const inner = std.mem.cutPrefix(u8, caption, "[") orelse return false;
        return std.mem.eql(u8, std.mem.cutSuffix(u8, inner, "]") orelse return false, self.mime);
    }
};

/// Size of an image in pixels.
pub const ImageSize = struct {
    /// Width in pixels.
    width: u32,
    /// Height in pixels.
    height: u32,
};

/// Content in one MIME type.
pub const ContentResult = struct {
    /// MIME type of `value`.
    mime: []const u8,
    /// The content, encoded as in a part's `bundle`.
    value: Bundle.Value,
    /// Size of the decoded content in bytes.
    bytes: u64,

    pub fn jsonParseFromValue(
        arena: std.mem.Allocator,
        value: std.json.Value,
        options: std.json.ParseOptions,
    ) std.json.ParseFromValueError!ContentResult {
        const Wire = struct { mime: []const u8, value: std.json.Value, bytes: u64 };
        const read = try std.json.innerParseFromValue(Wire, arena, value, options);
        var object: std.json.ObjectMap = .empty;
        try object.put(arena, read.mime, read.value);
        const bundle: Bundle = try .jsonParseFromValue(arena, .{ .object = object }, options);
        if (bundle.entries.len != 1) return error.UnexpectedToken;
        return .{ .mime = read.mime, .value = bundle.entries[0].value, .bytes = read.bytes };
    }
};

/// How an `accept` list matches a MIME type.
pub const Acceptance = enum { none, wildcard, exact };

/// Returns the best match of `mime` in `accept`. A wildcard never matches HTML.
pub fn acceptance(accept: []const []const u8, mime: []const u8) Acceptance {
    var best: Acceptance = .none;
    for (accept) |pattern| {
        if (std.mem.eql(u8, pattern, mime)) return .exact;
        if (patternAccepts(pattern, mime)) best = .wildcard;
    }
    return best;
}

fn patternAccepts(pattern: []const u8, mime: []const u8) bool {
    if (std.mem.endsWith(u8, pattern, "/*") and std.mem.eql(u8, mime, mime_html)) return false;
    return mimeMatches(pattern, mime);
}

/// The file on disk that a part shows. Each entry of the part's bundle
/// shows the same lines of it.
pub const File = struct {
    /// Absolute path.
    path: []const u8,
    /// The number of the first line that the part shows. Null when the
    /// part does not show the file's lines, as for a diff.
    start: ?u32 = null,
    /// Highlighted line ranges and optional notes.
    highlights: []const Highlight = &.{},

    /// A range of lines to emphasize.
    pub const Highlight = struct {
        /// 1-based starting line number.
        start: u32,
        /// 1-based inclusive ending line number, or null for a single line.
        end: ?u32 = null,
        /// Optional note on the range.
        note: ?[]const u8 = null,

        pub fn jsonStringify(self: Highlight, json: *std.json.Stringify) std.Io.Writer.Error!void {
            try json.beginObject();
            try json.objectField("start");
            try json.write(self.start);
            if (self.end) |end| {
                try json.objectField("end");
                try json.write(end);
            }
            if (self.note) |note| {
                try json.objectField("note");
                try json.write(note);
            }
            try json.endObject();
        }
    };

    pub fn jsonStringify(self: File, json: *std.json.Stringify) std.Io.Writer.Error!void {
        try json.beginObject();
        try json.objectField("path");
        try json.write(self.path);
        if (self.start) |start| {
            try json.objectField("start");
            try json.write(start);
        }
        if (self.highlights.len > 0) {
            try json.objectField("highlights");
            try json.write(self.highlights);
        }
        try json.endObject();
    }
};

/// A MIME-keyed bundle of representations for one body part.
pub const Bundle = struct {
    entries: []const Entry = &.{},

    pub const Entry = struct {
        mime: []const u8,
        value: Value,

        pub fn dupe(self: Entry, gpa: std.mem.Allocator) std.mem.Allocator.Error!Entry {
            return deep.dupe(gpa, self);
        }

        pub fn deinit(self: Entry, gpa: std.mem.Allocator) void {
            deep.deinit(gpa, self);
        }
    };

    /// A value for one MIME type: a string, a `Block`, or any JSON value.
    pub const Value = union(enum) {
        /// Plain text, diff, markdown, base64 image data, or any string-valued MIME type.
        text: []const u8,
        /// Styled spans (`application/vnd.jig.segments+json`).
        segments: Block,
        /// Raw JSON value for any other structured MIME type.
        json: []const u8,

        pub fn jsonStringify(self: Value, json: *std.json.Stringify) std.Io.Writer.Error!void {
            switch (self) {
                .text => |t| try json.write(t),
                .segments => |b| try json.write(b),
                .json => |raw| {
                    if (raw.len == 0) {
                        try json.write(null);
                    } else {
                        try json.beginWriteRaw();
                        try json.writer.writeAll(raw);
                        json.endWriteRaw();
                    }
                },
            }
        }

        pub fn dupe(self: Value, gpa: std.mem.Allocator) std.mem.Allocator.Error!Value {
            return deep.dupe(gpa, self);
        }

        pub fn deinit(self: Value, gpa: std.mem.Allocator) void {
            deep.deinit(gpa, self);
        }
    };

    pub fn jsonStringify(self: Bundle, json: *std.json.Stringify) std.Io.Writer.Error!void {
        try json.beginObject();
        for (self.entries) |entry| {
            try json.objectField(entry.mime);
            try json.write(entry.value);
        }
        try json.endObject();
    }

    pub fn jsonParse(
        arena: std.mem.Allocator,
        source: anytype,
        options: std.json.ParseOptions,
    ) std.json.ParseError(@TypeOf(source.*))!Bundle {
        if (try source.next() != .object_begin) return error.UnexpectedToken;
        const alloc_when = options.allocate orelse .alloc_if_needed;
        var small: [4]Entry = undefined;
        var small_len: usize = 0;
        var overflow: std.ArrayList(Entry) = .empty;
        while (true) {
            const key_token = try source.nextAlloc(arena, alloc_when);
            const mime = switch (key_token) {
                .object_end => break,
                .allocated_string, .string => |s| s,
                else => return error.UnexpectedToken,
            };
            const parsed: Value = if (std.mem.eql(u8, mime, mime_segments)) blk: {
                const block = try std.json.innerParse(Block, arena, source, options);
                for (block.runs) |run| {
                    if (run.start > block.text.len or run.len > block.text.len - run.start) {
                        return error.UnexpectedToken;
                    }
                }
                break :blk .{ .segments = block };
            } else blk: {
                const next = try source.peekNextTokenType();
                if (next == .string) {
                    const text_tok = try source.nextAlloc(arena, alloc_when);
                    const s = switch (text_tok) {
                        .allocated_string, .string => |raw| raw,
                        else => return error.UnexpectedToken,
                    };
                    break :blk .{ .text = s };
                }
                const raw = try std.json.innerParse(std.json.Value, arena, source, options);
                break :blk .{ .json = try Json.textOf(arena, raw) };
            };
            const entry: Entry = .{ .mime = mime, .value = parsed };
            if (overflow.items.len == 0 and small_len < small.len) {
                small[small_len] = entry;
                small_len += 1;
            } else {
                if (overflow.items.len == 0) try overflow.appendSlice(arena, small[0..small_len]);
                try overflow.append(arena, entry);
            }
        }
        if (overflow.items.len > 0) return .{ .entries = overflow.items };
        if (small_len == 0) return .{};
        return .{ .entries = try arena.dupe(Entry, small[0..small_len]) };
    }

    pub fn jsonParseFromValue(
        arena: std.mem.Allocator,
        value: std.json.Value,
        options: std.json.ParseOptions,
    ) std.json.ParseFromValueError!Bundle {
        if (value != .object) return error.UnexpectedToken;
        const count = value.object.count();
        const entries = try arena.alloc(Entry, count);
        var it = value.object.iterator();
        var i: usize = 0;
        while (it.next()) |kv| : (i += 1) {
            const mime = try arena.dupe(u8, kv.key_ptr.*);
            const parsed: Value = if (std.mem.eql(u8, mime, mime_segments))
                .{ .segments = try std.json.innerParseFromValue(Block, arena, kv.value_ptr.*, options) }
            else switch (kv.value_ptr.*) {
                .string => |s| .{ .text = try arena.dupe(u8, s) },
                else => .{ .json = try Json.textOf(arena, kv.value_ptr.*) },
            };
            entries[i] = .{ .mime = mime, .value = parsed };
        }
        return .{ .entries = entries };
    }

    pub fn get(self: Bundle, mime: []const u8) ?Value {
        for (self.entries) |entry| if (std.mem.eql(u8, entry.mime, mime)) return entry.value;
        return null;
    }

    pub fn plain(self: Bundle) ?[]const u8 {
        const value = self.get(mime_plain) orelse return null;
        return switch (value) {
            .text => |t| t,
            else => null,
        };
    }

    pub fn segments(self: Bundle) ?Block {
        const value = self.get(mime_segments) orelse return null;
        return switch (value) {
            .segments => |b| b,
            else => null,
        };
    }

    pub fn input(self: Bundle) ?[]const u8 {
        const value = self.get(mime_input) orelse return null;
        return switch (value) {
            .json => |raw| raw,
            else => null,
        };
    }

    pub fn diff(self: Bundle) ?[]const u8 {
        const value = self.get(mime_diff) orelse return null;
        return switch (value) {
            .text => |t| t,
            else => null,
        };
    }

    pub fn markdown(self: Bundle) ?[]const u8 {
        const value = self.get(mime_markdown) orelse return null;
        return switch (value) {
            .text => |t| t,
            else => null,
        };
    }

    pub fn mermaid(self: Bundle) ?[]const u8 {
        const value = self.get(mime_mermaid) orelse return null;
        return switch (value) {
            .text => |t| t,
            else => null,
        };
    }

    pub fn plainText(self: Bundle) []const u8 {
        if (self.plain()) |t| return t;
        if (self.segments()) |b| return b.text;
        if (self.markdown()) |m| return m;
        if (self.diff()) |d| return d;
        for (self.entries) |entry| switch (entry.value) {
            .text => |t| return t,
            .segments => |b| return b.text,
            .json => |raw| return raw,
        };
        return "";
    }

    pub fn initPlain(gpa: std.mem.Allocator, value: []const u8) std.mem.Allocator.Error!Bundle {
        const clean = try gpa.print("{f}", .{std.unicode.fmtUtf8(value)});
        errdefer gpa.free(clean);
        const mime = try gpa.dupe(u8, mime_plain);
        errdefer gpa.free(mime);
        const entries = try gpa.alloc(Entry, 1);
        entries[0] = .{ .mime = mime, .value = .{ .text = clean } };
        return .{ .entries = entries };
    }

    pub fn dupe(self: Bundle, gpa: std.mem.Allocator) std.mem.Allocator.Error!Bundle {
        return deep.dupe(gpa, self);
    }

    pub fn deinit(self: Bundle, gpa: std.mem.Allocator) void {
        deep.deinit(gpa, self);
    }
};

/// The readers of a part. In JSON, `["model"]` or `["ui"]` lists them.
/// A part for both leaves the field out.
pub const Audience = enum {
    both,
    model_only,
    ui_only,

    pub fn model(self: Audience) bool {
        return self != .ui_only;
    }

    pub fn ui(self: Audience) bool {
        return self != .model_only;
    }

    pub fn jsonStringify(self: Audience, json: *std.json.Stringify) std.Io.Writer.Error!void {
        try json.beginArray();
        if (self.model()) try json.write("model");
        if (self.ui()) try json.write("ui");
        try json.endArray();
    }

    pub fn jsonParse(
        arena: std.mem.Allocator,
        source: anytype,
        options: std.json.ParseOptions,
    ) std.json.ParseError(@TypeOf(source.*))!Audience {
        const readers = try std.json.innerParse([]const []const u8, arena, source, options);
        return fromReaders(readers) orelse error.UnexpectedToken;
    }

    pub fn jsonParseFromValue(
        arena: std.mem.Allocator,
        value: std.json.Value,
        options: std.json.ParseOptions,
    ) std.json.ParseFromValueError!Audience {
        const readers = try std.json.innerParseFromValue([]const []const u8, arena, value, options);
        return fromReaders(readers) orelse error.UnexpectedToken;
    }

    fn fromReaders(readers: []const []const u8) ?Audience {
        var model_reads = false;
        var ui_reads = false;
        for (readers) |reader| {
            if (std.mem.eql(u8, reader, "model")) {
                model_reads = true;
            } else if (std.mem.eql(u8, reader, "ui")) {
                ui_reads = true;
            } else return null;
        }

        if (model_reads and ui_reads) return .both;
        if (model_reads) return .model_only;
        if (ui_reads) return .ui_only;
        return null;
    }
};

/// Maximum nesting depth of recursive `Part.parts` trees.
pub const max_depth: usize = 16;

/// One part of a body: an optional title, MIME bundle, and nested child parts.
pub const Part = struct {
    /// Optional heading.
    title: ?Block = null,
    /// Set when the user can fold the part under its title. Folding hides the
    /// bundle and nested parts.
    fold: ?Fold = null,
    /// Identifies the part among its siblings across updates of the body.
    /// Defaults to its position among them.
    id: ?[]const u8 = null,
    /// Arrangement of nested child `parts`. Defaults to `stack`.
    layout: Layout = .stack,
    /// Recipients. Defaults to both the model and the UI.
    audience: Audience = .both,
    /// Set when the part shows a file on disk.
    file: ?File = null,
    /// Declarative action buttons attached to this part.
    actions: []const Action = &.{},
    /// Content by MIME type.
    bundle: Bundle = .{},
    /// Set when `content_read` returns more content for the part. The bundle
    /// holds the content to show until then.
    deferred: ?Deferred = null,
    /// Nested child parts.
    parts: []const Part = &.{},

    /// How a UI first shows a part that can fold.
    pub const Fold = enum { collapsed, expanded };

    /// How a UI arranges a part's direct child `parts`.
    pub const Layout = enum { stack, tabs };

    /// A declarative action button attached to a part, referencing a registered
    /// action by name.
    pub const Action = struct {
        /// Registered action name to invoke via `action_run`.
        name: []const u8,
        /// Optional button label. UIs fall back to `name` when omitted.
        label: ?[]const u8 = null,
        /// Optional UI icon name.
        icon: ?[]const u8 = null,
        /// Optional JSON arguments passed to `action_run`.
        args: Json = .{},

        pub fn jsonStringify(self: Action, json: *std.json.Stringify) std.Io.Writer.Error!void {
            try json.beginObject();
            try json.objectField("name");
            try json.write(self.name);
            if (self.label) |label| {
                try json.objectField("label");
                try json.write(label);
            }
            if (self.icon) |icon| {
                try json.objectField("icon");
                try json.write(icon);
            }
            if (self.args.text.len > 0) {
                try json.objectField("args");
                try json.write(self.args);
            }
            try json.endObject();
        }
    };

    /// The title, or null when it is missing or empty.
    pub fn heading(self: *const Part) ?Block {
        const title = self.title orelse return null;
        return if (title.text.len > 0) title else null;
    }

    pub fn jsonStringify(self: Part, json: *std.json.Stringify) std.Io.Writer.Error!void {
        try self.stringifyAt(json, 0);
    }

    fn stringifyAt(self: Part, json: *std.json.Stringify, depth: usize) std.Io.Writer.Error!void {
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
        if (self.file) |file| {
            try json.objectField("file");
            try json.write(file);
        }
        if (self.actions.len > 0) {
            try json.objectField("actions");
            try json.write(self.actions);
        }
        if (self.audience != .both) {
            try json.objectField("audience");
            try json.write(self.audience);
        }
        try json.objectField("bundle");
        try json.write(self.bundle);
        if (self.deferred) |deferred| {
            try json.objectField("deferred");
            try json.write(deferred);
        }
        if (self.parts.len > 0 and depth + 1 < max_depth) {
            try json.objectField("parts");
            try json.beginArray();
            for (self.parts) |child| try child.stringifyAt(json, depth + 1);
            try json.endArray();
        }
        try json.endObject();
    }

    pub fn jsonParse(
        arena: std.mem.Allocator,
        source: anytype,
        options: std.json.ParseOptions,
    ) std.json.ParseError(@TypeOf(source.*))!Part {
        return parseAt(arena, source, options, 0);
    }

    fn parseAt(
        arena: std.mem.Allocator,
        source: anytype,
        options: std.json.ParseOptions,
        depth: usize,
    ) std.json.ParseError(@TypeOf(source.*))!Part {
        if (depth >= max_depth) return error.UnexpectedToken;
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
                out.title = try std.json.innerParse(?Block, arena, source, options);
            } else if (std.mem.eql(u8, key, "fold")) {
                out.fold = try std.json.innerParse(?Fold, arena, source, options);
            } else if (std.mem.eql(u8, key, "id")) {
                out.id = try std.json.innerParse(?[]const u8, arena, source, options);
            } else if (std.mem.eql(u8, key, "layout")) {
                out.layout = try std.json.innerParse(Layout, arena, source, options);
            } else if (std.mem.eql(u8, key, "audience")) {
                out.audience = try std.json.innerParse(Audience, arena, source, options);
            } else if (std.mem.eql(u8, key, "file")) {
                out.file = try std.json.innerParse(?File, arena, source, options);
            } else if (std.mem.eql(u8, key, "actions")) {
                out.actions = try std.json.innerParse([]const Action, arena, source, options);
            } else if (std.mem.eql(u8, key, "bundle")) {
                out.bundle = try std.json.innerParse(Bundle, arena, source, options);
            } else if (std.mem.eql(u8, key, "deferred")) {
                out.deferred = try std.json.innerParse(?Deferred, arena, source, options);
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
        arena: std.mem.Allocator,
        value: std.json.Value,
        options: std.json.ParseOptions,
    ) std.json.ParseFromValueError!Part {
        return parseValueAt(arena, value, options, 0);
    }

    fn parseValueAt(
        arena: std.mem.Allocator,
        value: std.json.Value,
        options: std.json.ParseOptions,
        depth: usize,
    ) std.json.ParseFromValueError!Part {
        if (depth >= max_depth) return error.UnexpectedToken;
        if (value != .object) return error.UnexpectedToken;
        var out: Part = .{};
        var it = value.object.iterator();
        while (it.next()) |kv| {
            const key = kv.key_ptr.*;
            const val = kv.value_ptr.*;
            if (std.mem.eql(u8, key, "title")) {
                out.title = try std.json.innerParseFromValue(?Block, arena, val, options);
            } else if (std.mem.eql(u8, key, "fold")) {
                out.fold = try std.json.innerParseFromValue(?Fold, arena, val, options);
            } else if (std.mem.eql(u8, key, "id")) {
                out.id = try std.json.innerParseFromValue(?[]const u8, arena, val, options);
            } else if (std.mem.eql(u8, key, "layout")) {
                out.layout = try std.json.innerParseFromValue(Layout, arena, val, options);
            } else if (std.mem.eql(u8, key, "audience")) {
                out.audience = try std.json.innerParseFromValue(Audience, arena, val, options);
            } else if (std.mem.eql(u8, key, "file")) {
                out.file = try std.json.innerParseFromValue(?File, arena, val, options);
            } else if (std.mem.eql(u8, key, "actions")) {
                out.actions = try std.json.innerParseFromValue([]const Action, arena, val, options);
            } else if (std.mem.eql(u8, key, "bundle")) {
                out.bundle = try std.json.innerParseFromValue(Bundle, arena, val, options);
            } else if (std.mem.eql(u8, key, "deferred")) {
                out.deferred = try std.json.innerParseFromValue(?Deferred, arena, val, options);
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

    pub fn dupe(self: Part, gpa: std.mem.Allocator) std.mem.Allocator.Error!Part {
        return deep.dupe(gpa, self);
    }

    pub fn deinit(self: Part, gpa: std.mem.Allocator) void {
        deep.deinit(gpa, self);
    }
};

/// A tool call or tool result body: ordered list of MIME-bundled parts.
pub const Body = []const Part;

/// Duplicates a `Body` into `gpa`.
pub fn dupeBody(gpa: std.mem.Allocator, body: Body) std.mem.Allocator.Error!Body {
    return deep.dupe(gpa, body);
}

/// Frees a `Body` owned by `gpa`.
pub fn deinitBody(gpa: std.mem.Allocator, body: Body) void {
    deep.deinit(gpa, body);
}

/// Reports whether two bodies have identical parts, metadata, and bundle entries.
pub fn eqlBody(a: Body, b: Body) bool {
    return deep.eql(a, b);
}

fn bestEntry(entries: []const Bundle.Entry, accept: []const []const u8) ?*const Bundle.Entry {
    for ([_]Acceptance{ .exact, .wildcard }) |level| for (accept) |pattern| {
        for (entries) |*entry| {
            if (std.mem.eql(u8, entry.mime, mime_plain)) continue;
            if (acceptance(&.{pattern}, entry.mime) == level) return entry;
        }
    };
    return null;
}

/// The plain text form of `entry`.
pub fn toPlain(arena: std.mem.Allocator, entry: Bundle.Entry) std.mem.Allocator.Error![]const u8 {
    if (std.mem.startsWith(u8, entry.mime, "image/")) return imagePlaceholder(arena, entry.mime);
    if (std.mem.eql(u8, entry.mime, mime_html)) return "[html]";
    return switch (entry.value) {
        .text => |value| value,
        .segments => |block| block.text,
        .json => |raw| raw,
    };
}

pub fn negotiateBundle(
    gpa: std.mem.Allocator,
    bundle: Bundle,
    accept: []const []const u8,
) std.mem.Allocator.Error!Bundle {
    if (bundle.entries.len == 0) return .{};
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const chosen = bestEntry(bundle.entries, accept);
    const plain_entry: ?Bundle.Entry = if (chosen) |entry| plain: {
        if (!std.mem.startsWith(u8, entry.mime, "image/") and
            !std.mem.eql(u8, entry.mime, mime_html))
        {
            break :plain null;
        }
        const caption = bundle.get(mime_plain) orelse break :plain null;
        break :plain .{ .mime = mime_plain, .value = caption };
    } else plain: {
        const first = for (bundle.entries) |entry| {
            if (std.mem.eql(u8, entry.mime, mime_plain)) break entry;
        } else bundle.entries[0];
        break :plain .{ .mime = mime_plain, .value = .{ .text = try toPlain(arena, first) } };
    };
    var entries: [2]Bundle.Entry = undefined;
    var count: usize = 0;
    if (chosen) |entry| {
        entries[count] = entry.*;
        count += 1;
    }
    if (plain_entry) |entry| {
        entries[count] = entry;
        count += 1;
    }
    const negotiated: Bundle = .{ .entries = entries[0..count] };
    return negotiated.dupe(gpa);
}

pub fn negotiateBody(
    gpa: std.mem.Allocator,
    body: Body,
    accept: []const []const u8,
) std.mem.Allocator.Error!Body {
    return negotiateBodyDepth(gpa, body, accept, 0);
}

fn negotiateBodyDepth(
    gpa: std.mem.Allocator,
    body: Body,
    accept: []const []const u8,
    depth: usize,
) std.mem.Allocator.Error!Body {
    if (body.len == 0 or depth >= max_depth) return &.{};
    const parts = try gpa.alloc(Part, body.len);
    var built: usize = 0;
    errdefer {
        for (parts[0..built]) |part| part.deinit(gpa);
        gpa.free(parts);
    }
    for (body) |part| {
        if (!part.audience.ui()) continue;
        const children = if (part.parts.len > 0)
            try negotiateBodyDepth(gpa, part.parts, accept, depth + 1)
        else
            &.{};
        errdefer deinitBody(gpa, children);
        if (part.bundle.entries.len == 0 and part.deferred == null and part.heading() == null and
            part.actions.len == 0 and children.len == 0)
        {
            deinitBody(gpa, children);
            continue;
        }
        const bundle = try negotiateBundle(gpa, part.bundle, accept);
        errdefer bundle.deinit(gpa);
        var head = part;
        head.audience = .both;
        head.bundle = .{};
        head.parts = &.{};
        parts[built] = try head.dupe(gpa);
        parts[built].bundle = bundle;
        parts[built].parts = children;
        built += 1;
    }
    if (built == 0) {
        gpa.free(parts);
        return &.{};
    }
    if (built < parts.len) return gpa.realloc(parts, built);
    return parts;
}

/// The text and images that a model reads in a body.
pub const ModelView = struct {
    text: []const u8,
    images: []const Image,
    /// The byte offset in `text` where each image belongs. Empty when all
    /// images follow the text.
    image_offsets: []const usize = &.{},
};

pub fn projectForModel(arena: std.mem.Allocator, parts: Body) std.mem.Allocator.Error!ModelView {
    var text_out: std.ArrayList(u8) = .empty;
    var images: std.ArrayList(Image) = .empty;
    try projectForModelDepth(arena, parts, &text_out, &images, 0);
    return .{ .text = try text_out.toOwnedSlice(arena), .images = try images.toOwnedSlice(arena) };
}

fn projectForModelDepth(
    arena: std.mem.Allocator,
    parts: Body,
    text_out: *std.ArrayList(u8),
    images: *std.ArrayList(Image),
    depth: usize,
) std.mem.Allocator.Error!void {
    if (depth >= max_depth) return;
    for (parts) |part| {
        if (!part.audience.model()) continue;
        const form = try modelForm(arena, part);
        if (form.image) |image| {
            try images.append(arena, image);
        } else {
            try text_out.appendSlice(arena, form.text);
        }
        if (part.parts.len > 0) {
            try projectForModelDepth(arena, part.parts, text_out, images, depth + 1);
        }
    }
}

pub fn splitForModel(
    arena: std.mem.Allocator,
    model_text: []const u8,
    images: []const Image,
    body: Body,
) std.mem.Allocator.Error!Body {
    var position: usize = 0;
    var image_index: usize = 0;
    var parts = try splitPartsForModel(arena, model_text, images, body, &position, &image_index, 0);
    if (position < model_text.len) try parts.append(arena, try modelText(arena, model_text[position..]));
    for (images[image_index..]) |image| try parts.append(arena, try modelImage(arena, image));

    const split = try parts.toOwnedSlice(arena);
    if (try matchesModel(arena, split, model_text, images)) return split;

    var fallback: std.ArrayList(Part) = .empty;
    if (model_text.len > 0) try fallback.append(arena, try modelText(arena, model_text));
    for (body) |part| {
        var hidden = part;
        hidden.audience = .ui_only;
        try fallback.append(arena, hidden);
    }
    for (images) |image| try fallback.append(arena, try modelImage(arena, image));
    return fallback.toOwnedSlice(arena);
}

fn splitPartsForModel(
    arena: std.mem.Allocator,
    model_text: []const u8,
    images: []const Image,
    body: Body,
    position: *usize,
    image_index: *usize,
    depth: usize,
) std.mem.Allocator.Error!std.ArrayList(Part) {
    var parts: std.ArrayList(Part) = .empty;
    if (depth >= max_depth) return parts;
    for (body) |part| {
        var shared = part;
        shared.audience = .both;
        const form = try modelForm(arena, part);
        var matched_self = false;
        if (form.image) |image| {
            if (image_index.* < images.len and imageEql(images[image_index.*], image)) {
                image_index.* += 1;
                matched_self = true;
            }
        } else if (form.text.len > 0) {
            if (std.mem.findPos(u8, model_text, position.*, form.text)) |at| {
                if (at > position.*) {
                    try parts.append(arena, try modelText(arena, model_text[position.*..at]));
                }
                position.* = at + form.text.len;
                matched_self = true;
            }
        } else if (part.parts.len > 0) {
            matched_self = true;
        }

        if (matched_self) {
            if (part.parts.len > 0) {
                var children = try splitPartsForModel(
                    arena,
                    model_text,
                    images,
                    part.parts,
                    position,
                    image_index,
                    depth + 1,
                );
                shared.parts = try children.toOwnedSlice(arena);
            }
            try parts.append(arena, shared);
        } else {
            shared.audience = .ui_only;
            try parts.append(arena, shared);
        }
    }
    return parts;
}

/// The parts of `body` that UIs show. The result shares its text with `body`.
pub fn uiBody(arena: std.mem.Allocator, body: Body) std.mem.Allocator.Error!Body {
    return uiBodyDepth(arena, body, 0);
}

fn uiBodyDepth(arena: std.mem.Allocator, parts: Body, depth: usize) std.mem.Allocator.Error!Body {
    if (parts.len == 0 or depth >= max_depth) return &.{};
    var kept: std.ArrayList(Part) = .empty;
    for (parts) |part| {
        if (!part.audience.ui()) continue;
        var shown = part;
        shown.audience = .both;
        shown.parts = if (part.parts.len > 0) try uiBodyDepth(arena, part.parts, depth + 1) else &.{};
        try kept.append(arena, shown);
    }
    return kept.items;
}

pub fn bodyText(arena: std.mem.Allocator, body: Body) std.mem.Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try bodyTextDepth(arena, body, &out, 0);
    return out.toOwnedSlice(arena);
}

fn bodyTextDepth(
    arena: std.mem.Allocator,
    body: Body,
    out: *std.ArrayList(u8),
    depth: usize,
) std.mem.Allocator.Error!void {
    if (depth >= max_depth) return;
    for (body) |part| {
        const entry = for (part.bundle.entries) |entry| {
            if (!std.mem.startsWith(u8, entry.mime, "image/")) break entry;
        } else null;
        if (entry) |found| {
            if (out.items.len > 0) try out.append(arena, '\n');
            try out.appendSlice(arena, try toPlain(arena, found));
        }
        if (part.parts.len > 0) {
            try bodyTextDepth(arena, part.parts, out, depth + 1);
        }
    }
}

const ModelForm = struct {
    text: []const u8 = "",
    image: ?Image = null,
};

fn modelForm(arena: std.mem.Allocator, part: Part) std.mem.Allocator.Error!ModelForm {
    const entries = part.bundle.entries;
    if (entries.len == 0) return .{};
    for (entries) |entry| {
        if (!std.mem.startsWith(u8, entry.mime, "image/")) continue;
        switch (entry.value) {
            .text => |data| return .{ .image = .{ .media_type = entry.mime, .data = data } },
            else => {},
        }
    }

    const entry = for (entries) |entry| {
        if (std.mem.eql(u8, entry.mime, mime_plain)) break entry;
    } else entries[0];
    const plain_text = try toPlain(arena, entry);
    if (part.file) |file| if (file.start) |start| return .{ .text = try numberLines(arena, plain_text, start) };
    return .{ .text = plain_text };
}

fn numberLines(arena: std.mem.Allocator, code_text: []const u8, start: u32) std.mem.Allocator.Error![]const u8 {
    if (code_text.len == 0) return "";
    var out: std.ArrayList(u8) = .empty;
    const body_text = if (std.mem.endsWith(u8, code_text, "\n")) code_text[0 .. code_text.len - 1] else code_text;
    var lines = std.mem.splitScalar(u8, body_text, '\n');
    var number: u64 = start;
    while (lines.next()) |line| : (number += 1) {
        try out.print(arena, "{d}│ {s}\n", .{ number, line });
    }
    return out.toOwnedSlice(arena);
}

fn imageEql(a: Image, b: Image) bool {
    return std.mem.eql(u8, a.media_type, b.media_type) and std.mem.eql(u8, a.data, b.data);
}

fn modelText(arena: std.mem.Allocator, value: []const u8) std.mem.Allocator.Error!Part {
    var part = try single(arena, .{ .mime = mime_plain, .value = .{ .text = value } });
    part.audience = .model_only;
    return part;
}

fn modelImage(arena: std.mem.Allocator, image: Image) std.mem.Allocator.Error!Part {
    var part = try single(arena, .{ .mime = image.media_type, .value = .{ .text = image.data } });
    part.audience = .model_only;
    return part;
}

fn matchesModel(
    arena: std.mem.Allocator,
    parts: Body,
    model_text: []const u8,
    images: []const Image,
) std.mem.Allocator.Error!bool {
    const model = try projectForModel(arena, parts);
    if (!std.mem.eql(u8, model.text, model_text)) return false;
    if (model.images.len != images.len) return false;
    for (model.images, images) |a, b| if (!imageEql(a, b)) return false;
    return true;
}

/// Normalizes UTF-8 and line endings (CR / CRLF -> LF) into `gpa`.
pub fn normalizeText(gpa: std.mem.Allocator, raw: []const u8) std.mem.Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    try out.print(gpa, "{f}", .{std.unicode.fmtUtf8(raw)});
    var write: usize = 0;
    var read: usize = 0;
    while (read < out.items.len) : (read += 1) {
        var byte = out.items[read];
        if (byte == '\r') {
            if (read + 1 < out.items.len and out.items[read + 1] == '\n') read += 1;
            byte = '\n';
        }
        out.items[write] = byte;
        write += 1;
    }
    out.shrinkRetainingCapacity(write);
    return out.toOwnedSlice(gpa);
}

/// Builds an unstyled part title.
pub fn titleOf(arena: std.mem.Allocator, value: []const u8) std.mem.Allocator.Error!Block {
    return .init(arena, &.{.{ .text = value }});
}

/// Builds a single-part `text/plain` body (or empty body when `value` is empty).
pub fn plainBody(arena: std.mem.Allocator, value: []const u8) std.mem.Allocator.Error!Body {
    if (value.len == 0) return &.{};
    return arena.dupe(Part, &.{try plainPart(arena, value)});
}

/// Builds a `Part` carrying `text/plain` only.
pub fn plainPart(arena: std.mem.Allocator, value: []const u8) std.mem.Allocator.Error!Part {
    const clean = try normalizeText(arena, value);
    return .{
        .bundle = .{
            .entries = try arena.dupe(Bundle.Entry, &.{
                .{ .mime = mime_plain, .value = .{ .text = clean } },
            }),
        },
    };
}

/// Builds a `Part` carrying `application/vnd.jig.segments+json`, or
/// `text/plain` when no span has a style. Null when `items` is empty.
pub fn segmentsPart(arena: std.mem.Allocator, items: Content) std.mem.Allocator.Error!?Part {
    const block: Block = try .init(arena, items);
    if (block.runs.len == 0) return null;
    const styled = for (block.runs) |run| {
        if (!std.meta.eql(run.style, .{})) break true;
    } else false;
    const entry: Bundle.Entry = if (styled)
        .{ .mime = mime_segments, .value = .{ .segments = block } }
    else
        .{ .mime = mime_plain, .value = .{ .text = block.text } };
    return .{ .bundle = .{ .entries = try arena.dupe(Bundle.Entry, &.{entry}) } };
}

/// Builds a single-part body from `Content`, or empty body if empty.
pub fn segmentsBody(arena: std.mem.Allocator, items: Content) std.mem.Allocator.Error!Body {
    const part = (try segmentsPart(arena, items)) orelse return &.{};
    return arena.dupe(Part, &.{part});
}

/// Derives a language hint from `path`: lower-case extension without the dot
/// (for example `foo.ZIG` -> `"zig"`), or the base name when there is no
/// extension or only a leading dot (for example `Makefile`, `.bashrc`).
pub fn languageHint(arena: std.mem.Allocator, path: []const u8) std.mem.Allocator.Error![]const u8 {
    const trimmed = std.mem.trimEnd(u8, path, "/");
    const base = if (std.mem.findScalarLast(u8, trimmed, '/')) |slash| trimmed[slash + 1 ..] else trimmed;
    if (base.len == 0) return "";
    if (std.mem.findScalarLast(u8, base, '.')) |dot| {
        if (dot > 0 and dot + 1 < base.len) {
            return std.ascii.allocLowerString(arena, base[dot + 1 ..]);
        }
    }
    return arena.dupe(u8, base);
}

/// Builds a `Part` with one text entry of type `mime`.
pub fn textPart(arena: std.mem.Allocator, mime: []const u8, value: []const u8) std.mem.Allocator.Error!Part {
    const clean = try normalizeText(arena, value);
    return single(arena, .{ .mime = mime, .value = .{ .text = clean } });
}

/// Builds a `Part` that shows `file` as plain text.
pub fn filePart(arena: std.mem.Allocator, file: File, file_text: []const u8) std.mem.Allocator.Error!Part {
    var part = try plainPart(arena, file_text);
    part.file = file;
    return part;
}

/// Builds a `Part` carrying `text/markdown`.
pub fn markdownPart(arena: std.mem.Allocator, markdown_text: []const u8) std.mem.Allocator.Error!Part {
    const clean = try normalizeText(arena, markdown_text);
    return single(arena, .{ .mime = mime_markdown, .value = .{ .text = clean } });
}

/// Builds a single-part `text/markdown` body, or empty body when `markdown_text` is empty.
pub fn markdownBody(
    arena: std.mem.Allocator,
    markdown_text: []const u8,
) std.mem.Allocator.Error!Body {
    if (markdown_text.len == 0) return &.{};
    return arena.dupe(Part, &.{try markdownPart(arena, markdown_text)});
}

/// Builds a `Part` carrying `text/x-diff`.
pub fn diffPart(arena: std.mem.Allocator, diff_text: []const u8) std.mem.Allocator.Error!Part {
    const clean = try normalizeText(arena, diff_text);
    return single(arena, .{ .mime = mime_diff, .value = .{ .text = clean } });
}

fn single(arena: std.mem.Allocator, entry: Bundle.Entry) std.mem.Allocator.Error!Part {
    return .{ .bundle = .{ .entries = try arena.dupe(Bundle.Entry, &.{entry}) } };
}

/// An image payload for a model.
pub const Image = struct {
    /// Such as `image/png`.
    media_type: []const u8,
    /// The bytes of the image in base64.
    data: []const u8,
};

/// The most an image may hold. APIs take no more than 5 MB.
pub const max_image_bytes = 5 * 1024 * 1024;
/// Maximum images accepted on a single user prompt.
pub const max_prompt_images: usize = 8;

/// Whether `media_type` is one of the image MIME types models accept.
pub fn isSupportedImageType(media_type: []const u8) bool {
    return std.mem.eql(u8, media_type, "image/png") or
        std.mem.eql(u8, media_type, "image/jpeg") or
        std.mem.eql(u8, media_type, "image/gif") or
        std.mem.eql(u8, media_type, "image/webp");
}

/// Base MIME type (without parameters) and filename extension for a supported audio format.
pub const AudioFormat = struct {
    mime: []const u8,
    ext: []const u8,
};

/// Resolves a supported audio MIME type (ignoring parameters such as `;codecs=opus`)
/// to its normalized base type and filename extension. Rejects control characters.
pub fn audioFormat(media_type: []const u8) ?AudioFormat {
    for (media_type) |ch| {
        if (ch == '\r' or ch == '\n' or ch == 0) return null;
    }
    const semi = std.mem.findScalar(u8, media_type, ';') orelse media_type.len;
    const base = std.mem.trim(u8, media_type[0..semi], " \t");
    if (base.len == 0) return null;
    const table = [_]struct { match: []const u8, format: AudioFormat }{
        .{ .match = "audio/wav", .format = .{ .mime = "audio/wav", .ext = "wav" } },
        .{ .match = "audio/wave", .format = .{ .mime = "audio/wav", .ext = "wav" } },
        .{ .match = "audio/x-wav", .format = .{ .mime = "audio/wav", .ext = "wav" } },
        .{ .match = "audio/webm", .format = .{ .mime = "audio/webm", .ext = "webm" } },
        .{ .match = "audio/mp4", .format = .{ .mime = "audio/mp4", .ext = "m4a" } },
        .{ .match = "audio/m4a", .format = .{ .mime = "audio/mp4", .ext = "m4a" } },
        .{ .match = "audio/x-m4a", .format = .{ .mime = "audio/mp4", .ext = "m4a" } },
        .{ .match = "audio/ogg", .format = .{ .mime = "audio/ogg", .ext = "ogg" } },
        .{ .match = "audio/mpeg", .format = .{ .mime = "audio/mpeg", .ext = "mp3" } },
        .{ .match = "audio/mp3", .format = .{ .mime = "audio/mpeg", .ext = "mp3" } },
        .{ .match = "audio/flac", .format = .{ .mime = "audio/flac", .ext = "flac" } },
        .{ .match = "audio/x-flac", .format = .{ .mime = "audio/flac", .ext = "flac" } },
    };
    for (table) |entry| {
        if (std.ascii.eqlIgnoreCase(base, entry.match)) return entry.format;
    }
    return null;
}

/// An audio payload for transcription.
pub const Audio = struct {
    /// Audio MIME type, such as `audio/wav` or `audio/webm`.
    media_type: []const u8,
    /// Audio bytes encoded as standard base64.
    data: []const u8,
};

/// Maximum decoded audio size accepted over the protocol (16 MiB).
pub const max_audio_bytes: usize = 16 * 1024 * 1024;

/// Whether `media_type` is a safe, supported audio MIME type for transcription.
pub fn isSupportedAudioType(media_type: []const u8) bool {
    return audioFormat(media_type) != null;
}

/// Validates and decodes an audio payload into `gpa`.
pub fn decodeAudio(
    gpa: std.mem.Allocator,
    audio: Audio,
) error{ OutOfMemory, InvalidMediaType, EmptyAudio, TooLarge, InvalidBase64 }![]u8 {
    if (!isSupportedAudioType(audio.media_type)) return error.InvalidMediaType;
    const decoded_len = std.base64.standard.Decoder.calcSizeForSlice(audio.data) catch return error.InvalidBase64;
    if (decoded_len == 0) return error.EmptyAudio;
    if (decoded_len > max_audio_bytes) return error.TooLarge;
    const out = try gpa.alloc(u8, decoded_len);
    errdefer gpa.free(out);
    std.base64.standard.Decoder.decode(out, audio.data) catch return error.InvalidBase64;
    return out;
}
/// The media type of an image that starts with `bytes`, or null.
pub fn imageType(bytes: []const u8) ?[]const u8 {
    if (std.mem.startsWith(u8, bytes, "\x89PNG\r\n\x1a\n")) return "image/png";
    if (std.mem.startsWith(u8, bytes, "\xff\xd8\xff")) return "image/jpeg";
    if (std.mem.startsWith(u8, bytes, "GIF87a") or std.mem.startsWith(u8, bytes, "GIF89a")) return "image/gif";
    if (bytes.len >= 12 and std.mem.eql(
        u8,
        bytes[0..4],
        "RIFF",
    ) and std.mem.eql(u8, bytes[8..12], "WEBP")) return "image/webp";
    return null;
}

pub fn imagePart(
    arena: std.mem.Allocator,
    media_type: []const u8,
    base64_data: []const u8,
    caption: ?[]const u8,
) std.mem.Allocator.Error!Part {
    const image: Bundle.Entry = .{ .mime = media_type, .value = .{ .text = base64_data } };
    const text_caption = caption orelse return single(arena, image);
    if (text_caption.len == 0) return single(arena, image);
    if (std.mem.eql(u8, text_caption, try imagePlaceholder(arena, media_type))) return single(arena, image);
    return .{
        .bundle = .{
            .entries = try arena.dupe(Bundle.Entry, &.{
                image,
                .{ .mime = mime_plain, .value = .{ .text = try normalizeText(arena, text_caption) } },
            }),
        },
    };
}

fn imagePlaceholder(arena: std.mem.Allocator, media_type: []const u8) std.mem.Allocator.Error![]const u8 {
    const subtype = if (std.mem.startsWith(u8, media_type, "image/")) media_type["image/".len..] else media_type;
    if (subtype.len == 0) return "[image]";
    return arena.print("[image: {s}]", .{subtype});
}

const testing = std.testing;

test "a block keeps each span's text and style in order and drops empty spans" {
    const block: Block = try .init(testing.allocator, &.{
        .{ .text = "bash", .style = .{ .bold = true } },
        .{ .text = "" },
        .{ .text = " ls", .style = .{ .role = .accent } },
    });
    defer block.deinit(testing.allocator);

    try testing.expectEqualStrings("bash ls", block.text);
    try testing.expectEqual(@as(usize, 2), block.runs.len);
    try testing.expectEqualStrings("bash", block.slice(block.runs[0]));
    try testing.expect(block.runs[0].style.bold);
    try testing.expectEqualStrings(" ls", block.slice(block.runs[1]));
    try testing.expectEqual(Role.accent, block.runs[1].style.role);
}

test "a block breaks lines at a CR or a CRLF and replaces invalid UTF-8" {
    const block: Block = try .init(testing.allocator, &.{
        .{ .text = "one\rtwo\r\nthree" },
        .{ .text = "a\xffb" },
    });
    defer block.deinit(testing.allocator);

    try testing.expectEqualStrings("one\ntwo\nthree" ++ "a\u{FFFD}b", block.text);
    try testing.expectEqualStrings("a\u{FFFD}b", block.slice(block.runs[1]));
}

test "a run in JSON leaves out the fields of its style that have their default" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const block: Block = .{ .text = "abc", .runs = &.{
        .{ .start = 0, .len = 1, .style = .{} },
        .{ .start = 1, .len = 2, .style = .{ .bold = true, .role = .muted } },
    } };
    var out: std.Io.Writer.Allocating = .init(arena);
    var json: std.json.Stringify = .{ .writer = &out.writer };
    try json.write(block);
    try testing.expectEqualStrings(
        "{\"text\":\"abc\",\"runs\":[{\"start\":0,\"len\":1},{\"start\":1,\"len\":2,\"style\":{\"bold\":true," ++
            "\"role\":\"muted\"}}]}",
        out.written(),
    );
    const read = try std.json.parseFromSliceLeaky(Block, arena, out.written(), .{});
    try testing.expectEqualDeep(block, read);
}

test "each part builder stores only its canonical MIME type" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const file = try filePart(arena, .{ .path = "/r/a.zig", .start = 1 }, "const x = 1;\r\n");
    try testing.expectEqual(1, file.bundle.entries.len);
    try testing.expectEqualStrings("const x = 1;\n", file.bundle.plain().?);

    const script = try textPart(arena, "text/x-lua", "return 1\r\n");
    try testing.expectEqual(1, script.bundle.entries.len);
    try testing.expectEqualStrings("return 1\n", script.bundle.get("text/x-lua").?.text);

    const styled = (try segmentsPart(arena, &.{.{ .text = "ok", .style = .{ .bold = true } }})).?;
    try testing.expectEqual(1, styled.bundle.entries.len);
    try testing.expect(styled.bundle.segments().?.runs[0].style.bold);

    const markdown = try markdownPart(arena, "# title");
    try testing.expectEqual(1, markdown.bundle.entries.len);
    try testing.expectEqualStrings("# title", markdown.bundle.markdown().?);

    const diff = try diffPart(arena, "-a\n+b\n");
    try testing.expectEqual(1, diff.bundle.entries.len);
    try testing.expectEqualStrings("-a\n+b\n", diff.bundle.diff().?);

    const image = try imagePart(arena, "image/png", "AAAA", null);
    try testing.expectEqual(1, image.bundle.entries.len);
    const placeholder = try imagePart(arena, "image/png", "AAAA", "[image: png]");
    try testing.expectEqual(1, placeholder.bundle.entries.len);
    const captioned = try imagePart(arena, "image/png", "AAAA", "shot.png");
    try testing.expectEqual(2, captioned.bundle.entries.len);
    try testing.expectEqualStrings("shot.png", captioned.bundle.plain().?);
}

test "a segments part without styles is plain text" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const part = (try segmentsPart(arena, &.{ .{ .text = "out\n" }, .{ .text = "more" } })).?;
    try testing.expectEqual(1, part.bundle.entries.len);
    try testing.expectEqualStrings("out\nmore", part.bundle.plain().?);
    try testing.expectEqual(null, try segmentsPart(arena, &.{}));
}

test "negotiateBody keeps an accepted MIME type and turns the rest into plain text" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const parts = [_]Part{
        .{
            .title = try titleOf(arena, "file.zig"),
            .file = .{ .path = "/r/file.zig", .start = 4 },
            .bundle = (try plainPart(arena, "a\nb\n")).bundle,
        },
        (try segmentsPart(arena, &.{.{ .text = "ok", .style = .{ .bold = true } }})).?,
        try markdownPart(arena, "# md"),
        try diffPart(arena, "-a\n+b"),
        try imagePart(arena, "image/png", "AAAA", null),
        try imagePart(arena, "image/png", "BBBB", "shot.png"),
        .{ .bundle = .{ .entries = &.{.{ .mime = "application/x-only+json", .value = .{ .json = "{\"x\":1}" } }} } },
        try textPart(arena, "text/x-lua", "return 1"),
    };

    const plain_only = try negotiateBody(testing.allocator, &parts, &.{});
    defer deinitBody(testing.allocator, plain_only);
    const expected = [_][]const u8{
        "a\nb\n", "ok", "# md", "-a\n+b", "[image: png]", "shot.png", "{\"x\":1}", "return 1",
    };
    try testing.expectEqual(expected.len, plain_only.len);
    for (expected, plain_only) |value, part| {
        try testing.expectEqual(1, part.bundle.entries.len);
        try testing.expectEqualStrings(value, part.bundle.plain().?);
    }
    try testing.expectEqualStrings("file.zig", plain_only[0].title.?.text);
    try testing.expectEqualDeep(parts[0].file, plain_only[0].file);

    const rich = try negotiateBody(testing.allocator, &parts, &.{ mime_segments, "text/*", "image/*" });
    defer deinitBody(testing.allocator, rich);
    try testing.expectEqualDeep(parts[0].file, rich[0].file);
    try testing.expect(rich[1].bundle.segments().?.runs[0].style.bold);
    try testing.expectEqualStrings("# md", rich[2].bundle.markdown().?);
    try testing.expectEqualStrings("-a\n+b", rich[3].bundle.diff().?);
    try testing.expectEqual(1, rich[4].bundle.entries.len);
    try testing.expectEqualStrings("AAAA", rich[4].bundle.get("image/png").?.text);
    try testing.expectEqual(2, rich[5].bundle.entries.len);
    try testing.expectEqualStrings("shot.png", rich[5].bundle.plain().?);
    try testing.expectEqualStrings("{\"x\":1}", rich[6].bundle.plain().?);
    try testing.expectEqualStrings("return 1", rich[7].bundle.get("text/x-lua").?.text);

    const diff_only = try negotiateBody(testing.allocator, parts[2..4], &.{mime_diff});
    defer deinitBody(testing.allocator, diff_only);
    try testing.expectEqualStrings("# md", diff_only[0].bundle.plain().?);
    try testing.expectEqualStrings("-a\n+b", diff_only[1].bundle.diff().?);

    const html_parts = [_]Part{
        .{ .title = try titleOf(arena, "Chart"), .bundle = .{ .entries = &.{
            .{ .mime = mime_html, .value = .{ .text = "<h1>Hi</h1>" } },
            .{ .mime = mime_plain, .value = .{ .text = "Chart summary" } },
        } } },
        .{ .bundle = .{ .entries = &.{
            .{ .mime = mime_html, .value = .{ .text = "<svg/>" } },
        } } },
    };
    const html_plain = try negotiateBody(testing.allocator, &html_parts, &.{});
    defer deinitBody(testing.allocator, html_plain);
    try testing.expectEqualStrings("Chart summary", html_plain[0].bundle.plain().?);
    try testing.expectEqualStrings("[html]", html_plain[1].bundle.plain().?);

    const html_rich = try negotiateBody(testing.allocator, &html_parts, &.{mime_html});
    defer deinitBody(testing.allocator, html_rich);
    try testing.expectEqualStrings("<h1>Hi</h1>", html_rich[0].bundle.get(mime_html).?.text);
    try testing.expectEqualStrings("Chart summary", html_rich[0].bundle.plain().?);
    try testing.expectEqual(1, html_rich[1].bundle.entries.len);
    try testing.expectEqualStrings("<svg/>", html_rich[1].bundle.get(mime_html).?.text);
}

test "languageHint extracts lower-case extensions and extensionless basenames" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    try testing.expectEqualStrings("lua", try languageHint(arena, "scripts/init.lua"));
    try testing.expectEqualStrings("zig", try languageHint(arena, "SRC/MAIN.ZIG"));
    try testing.expectEqualStrings("gz", try languageHint(arena, "archive.tar.gz"));
    try testing.expectEqualStrings("Makefile", try languageHint(arena, "dir/Makefile"));
    try testing.expectEqualStrings(".bashrc", try languageHint(arena, "/home/u/.bashrc"));
    try testing.expectEqualStrings("", try languageHint(arena, ""));
    try testing.expectEqualStrings("", try languageHint(arena, "/"));
}

test "a part's audience is left out of JSON for both and lists its flags otherwise" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const plain_part = try plainPart(arena, "x");
    var model_part = plain_part;
    model_part.audience = .model_only;
    var ui_part = plain_part;
    ui_part.audience = .ui_only;
    const cases = [_]struct { Part, []const u8 }{
        .{ plain_part, "{\"bundle\":{\"text/plain\":\"x\"}}" },
        .{ model_part, "{\"audience\":[\"model\"],\"bundle\":{\"text/plain\":\"x\"}}" },
        .{ ui_part, "{\"audience\":[\"ui\"],\"bundle\":{\"text/plain\":\"x\"}}" },
    };
    for (cases) |case| {
        const encoded = try std.json.Stringify.valueAlloc(arena, case[0], .{});
        try testing.expectEqualStrings(case[1], encoded);
        const decoded = try std.json.parseFromSliceLeaky(Part, arena, encoded, .{});
        try testing.expectEqual(case[0].audience, decoded.audience);
        const value = try std.json.parseFromSliceLeaky(std.json.Value, arena, encoded, .{});
        const from_value = try std.json.parseFromValueLeaky(Part, arena, value, .{});
        try testing.expectEqual(case[0].audience, from_value.audience);
    }
}

test "a part's file is left out of JSON without one and keeps its path, first line and highlights" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const excerpt = try filePart(arena, .{
        .path = "/repo/src/a.zig",
        .start = 10,
        .highlights = &.{ .{ .start = 11, .end = 12, .note = "loop" }, .{ .start = 14 } },
    }, "a\nb");
    const diff_part = try filePart(arena, .{ .path = "/repo/b.lua" }, "");
    const cases = [_]struct { Part, []const u8 }{
        .{ try plainPart(arena, "x"), "{\"bundle\":{\"text/plain\":\"x\"}}" },
        .{
            excerpt,
            "{\"file\":{\"path\":\"/repo/src/a.zig\",\"start\":10,\"highlights\":[{\"start\":11,\"end\":12," ++
                "\"note\":\"loop\"},{\"start\":14}]},\"bundle\":{\"text/plain\":\"a\\nb\"}}",
        },
        .{ diff_part, "{\"file\":{\"path\":\"/repo/b.lua\"},\"bundle\":{\"text/plain\":\"\"}}" },
    };
    for (cases) |case| {
        const encoded = try std.json.Stringify.valueAlloc(arena, case[0], .{});
        try testing.expectEqualStrings(case[1], encoded);
        const decoded = try std.json.parseFromSliceLeaky(Part, arena, encoded, .{});
        try testing.expectEqualDeep(case[0].file, decoded.file);
    }
}

test "a part's title, fold, id and nested parts survive JSON and are left out at their defaults" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var child = try diffPart(arena, "+a");
    child.title = try .init(arena, &.{ .{ .text = "a.zig " }, .{ .text = "+1", .style = .{ .role = .added } } });
    child.fold = .collapsed;
    child.id = "a.zig";
    const parent: Part = .{
        .title = try titleOf(arena, "src"),
        .fold = .expanded,
        .parts = &.{child},
    };
    const cases = [_]struct { Part, []const u8 }{
        .{ try plainPart(arena, "x"), "{\"bundle\":{\"text/plain\":\"x\"}}" },
        .{
            parent,
            "{\"title\":{\"text\":\"src\",\"runs\":[{\"start\":0,\"len\":3}]},\"fold\":\"expanded\"," ++
                "\"bundle\":{},\"parts\":[{\"title\":{\"text\":\"a.zig +1\",\"runs\":[{\"start\":0,\"len\":6}," ++
                "{\"start\":6,\"len\":2,\"style\":{\"role\":\"added\"}}]},\"fold\":\"collapsed\"," ++
                "\"id\":\"a.zig\",\"bundle\":{\"text/x-diff\":\"+a\"}}]}",
        },
    };
    for (cases) |case| {
        const encoded = try std.json.Stringify.valueAlloc(arena, case[0], .{});
        try testing.expectEqualStrings(case[1], encoded);
        const decoded = try std.json.parseFromSliceLeaky(Part, arena, encoded, .{});
        try testing.expect(eqlBody(&.{case[0]}, &.{decoded}));
    }
}

test "negotiateBody recurses into nested parts, excludes model-only subtrees, and drops empty parts" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var child = try plainPart(arena, "x");
    child.title = try titleOf(arena, "wire.zig");
    child.fold = .collapsed;
    child.id = "wire";

    var model_child = try plainPart(arena, "secret");
    model_child.audience = .both;
    const model_group: Part = .{
        .title = try titleOf(arena, "hidden"),
        .audience = .model_only,
        .parts = &.{model_child},
    };

    const parts = [_]Part{
        .{ .title = try titleOf(arena, "src"), .fold = .expanded, .parts = &.{ child, .{} } },
        .{ .parts = &.{try plainPart(arena, "orphan-container")} },
        model_group,
        .{},
    };
    const negotiated = try negotiateBody(testing.allocator, &parts, &.{});
    defer deinitBody(testing.allocator, negotiated);
    try testing.expectEqual(@as(usize, 2), negotiated.len);
    try testing.expectEqualStrings("src", negotiated[0].title.?.text);
    try testing.expectEqual(@as(usize, 1), negotiated[0].parts.len);
    try testing.expect(eqlBody(&.{child}, negotiated[0].parts));
    try testing.expectEqual(@as(usize, 1), negotiated[1].parts.len);
    try testing.expectEqualStrings("orphan-container", negotiated[1].parts[0].bundle.plain().?);
    try testing.expectEqualStrings("xorphan-containersecret", (try projectForModel(arena, &parts)).text);
    try testing.expectEqualStrings("x\norphan-container\nsecret", try bodyText(arena, &parts));
}

test "negotiateBody leaves out parts for the model only and drops the audience" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var footer = try plainPart(arena, "[exit code 0]");
    footer.audience = .model_only;
    var shown = try plainPart(arena, "out");
    shown.audience = .ui_only;
    const parts = [_]Part{
        try plainPart(arena, "both"),
        footer,
        shown,
        try imagePart(arena, "image/png", "AAAA", null),
    };
    for ([_][]const []const u8{ &.{}, &.{"image/*"} }) |accept| {
        const negotiated = try negotiateBody(testing.allocator, &parts, accept);
        defer deinitBody(testing.allocator, negotiated);
        try testing.expectEqual(3, negotiated.len);
        try testing.expectEqualStrings("both", negotiated[0].bundle.plain().?);
        try testing.expectEqualStrings("out", negotiated[1].bundle.plain().?);
        for (negotiated) |part| try testing.expectEqual(Audience.both, part.audience);
        try testing.expectEqual(accept.len > 0, negotiated[2].bundle.get("image/png") != null);
    }
}

test "projectForModel numbers code lines and collects the images of parts the model sees" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var hidden = try diffPart(arena, "-a\n+b");
    hidden.audience = .ui_only;
    const parts = [_]Part{
        try filePart(arena, .{ .path = "/r/i.txt", .start = 9 }, "i\nj"),
        try filePart(arena, .{ .path = "/r/a.zig", .start = 3 }, "x\ny\n"),
        (try segmentsPart(arena, try role(arena, "[continue with offset=11]", .muted))).?,
        try plainPart(arena, "\n"),
        hidden,
        try textPart(arena, "text/x-shellscript", "ls\n"),
        try imagePart(arena, "image/png", "AAAA", "shot.png"),
    };
    const model = try projectForModel(arena, &parts);
    try testing.expectEqualStrings("9│ i\n10│ j\n3│ x\n4│ y\n[continue with offset=11]\nls\n", model.text);
    try testing.expectEqualDeep(@as([]const Image, &.{.{ .media_type = "image/png", .data = "AAAA" }}), model.images);
}

test "bodyText puts a line break between parts and leaves out images" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const parts = [_]Part{
        try diffPart(arena, "-a\n+b"),
        try imagePart(arena, "image/png", "AAAA", null),
        try plainPart(arena, "edited"),
    };
    try testing.expectEqualStrings("-a\n+b\nedited", try bodyText(arena, &parts));
}

test "splitForModel stores a body part once when the model text holds it" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const read_body = [_]Part{
        try filePart(arena, .{ .path = "/r/f.txt", .start = 9 }, "i\nj\n"),
        (try segmentsPart(arena, try role(arena, "[continue with offset=11]", .muted))).?,
    };
    const read_text = "9│ i\n10│ j\n[continue with offset=11]\n";
    const read_parts = try splitForModel(arena, read_text, &.{}, &read_body);
    try testing.expectEqual(3, read_parts.len);
    try testing.expectEqual(Audience.both, read_parts[0].audience);
    try testing.expectEqual(Audience.both, read_parts[1].audience);
    try testing.expectEqual(Audience.model_only, read_parts[2].audience);
    try testing.expectEqualStrings("\n", read_parts[2].bundle.plain().?);

    const bash_body = [_]Part{try plainPart(arena, "hi\n")};
    const bash_text = "hi\n[exit code 0, elapsed 0.01s]";
    const bash_parts = try splitForModel(arena, bash_text, &.{}, &bash_body);
    try testing.expectEqual(2, bash_parts.len);
    try testing.expectEqual(Audience.both, bash_parts[0].audience);
    try testing.expectEqualStrings("[exit code 0, elapsed 0.01s]", bash_parts[1].bundle.plain().?);
    try testing.expectEqual(Audience.model_only, bash_parts[1].audience);

    var edit_part = try diffPart(arena, "--- /r/f.txt\n+++ /r/f.txt\n@@ -1,1 +1,1 @@\n-a\n+b\n");
    edit_part.file = .{ .path = "/r/f.txt" };
    const edit_body = [_]Part{edit_part};
    const edit_parts = try splitForModel(arena, "edited f.txt", &.{}, &edit_body);
    try testing.expectEqual(2, edit_parts.len);
    try testing.expectEqual(Audience.ui_only, edit_parts[0].audience);
    try testing.expectEqual(Audience.model_only, edit_parts[1].audience);

    const images = [_]Image{.{ .media_type = "image/png", .data = "AAAA" }};
    const image_body = [_]Part{try imagePart(arena, "image/png", "AAAA", "a.png: image/png, 3 B")};
    const image_parts = try splitForModel(arena, "a.png: image/png, 3 B", &images, &image_body);
    try testing.expectEqual(2, image_parts.len);
    try testing.expectEqual(Audience.both, image_parts[0].audience);
    try testing.expectEqual(Audience.model_only, image_parts[1].audience);
    const lone_image = try splitForModel(arena, "", &images, &.{});
    try testing.expectEqual(1, lone_image.len);
    try testing.expectEqual(Audience.model_only, lone_image[0].audience);

    const cases = [_]struct { []const u8, []const Image, []const Part }{
        .{ read_text, &.{}, read_parts },
        .{ bash_text, &.{}, bash_parts },
        .{ "edited f.txt", &.{}, edit_parts },
        .{ "a.png: image/png, 3 B", &images, image_parts },
        .{ "", &images, lone_image },
    };
    for (cases) |case| {
        const model = try projectForModel(arena, case[2]);
        try testing.expectEqualStrings(case[0], model.text);
        try testing.expectEqualDeep(case[1], model.images);
    }

    const empty_code = [_]Part{try filePart(arena, .{ .path = "/r/a.zig", .start = 1 }, "")};
    const empty_proj = try projectForModel(arena, &empty_code);
    try testing.expectEqualStrings("", empty_proj.text);

    const nested_body = [_]Part{.{
        .title = try titleOf(arena, "src"),
        .parts = &.{
            try plainPart(arena, "one\n"),
            try plainPart(arena, "two\n"),
        },
    }};
    const nested_text = "one\nmiddle\ntwo\n";
    const nested_split = try splitForModel(arena, nested_text, &.{}, &nested_body);
    try testing.expectEqual(@as(usize, 1), nested_split.len);
    try testing.expectEqual(Audience.both, nested_split[0].audience);
    try testing.expectEqual(@as(usize, 3), nested_split[0].parts.len);
    try testing.expectEqual(Audience.both, nested_split[0].parts[0].audience);
    try testing.expectEqual(Audience.model_only, nested_split[0].parts[1].audience);
    try testing.expectEqualStrings("middle\n", nested_split[0].parts[1].bundle.plain().?);
    try testing.expectEqual(Audience.both, nested_split[0].parts[2].audience);
    const nested_proj = try projectForModel(arena, nested_split);
    try testing.expectEqualStrings(nested_text, nested_proj.text);
}

test "a part with deferred content keeps it through negotiation and JSON" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const body: Body = &.{.{ .deferred = .{
        .id = "c1",
        .mime = "image/png",
        .bytes = 12,
        .image_size = .{ .width = 200, .height = 100 },
    } }};
    const kept = try negotiateBody(arena, body, &.{"text/*"});
    try testing.expectEqualDeep(body, kept);
    const json = try std.json.Stringify.valueAlloc(arena, kept[0], .{});
    try testing.expectEqualStrings(
        "{\"bundle\":{},\"deferred\":{\"id\":\"c1\",\"mime\":\"image/png\",\"bytes\":12," ++
            "\"image_size\":{\"width\":200,\"height\":100}}}",
        json,
    );
    const value = try std.json.parseFromSliceLeaky(std.json.Value, arena, json, .{});
    try testing.expectEqualDeep(body[0], try std.json.parseFromSliceLeaky(Part, arena, json, .{}));
    try testing.expectEqualDeep(body[0], try std.json.parseFromValueLeaky(Part, arena, value, .{}));
}

test "acceptance prefers an exact type over a wildcard and never matches HTML with a wildcard" {
    const accept: []const []const u8 = &.{ "image/*", "image/png", "text/*" };
    try testing.expectEqual(.exact, acceptance(accept, "image/png"));
    try testing.expectEqual(.wildcard, acceptance(accept, "image/jpeg"));
    try testing.expectEqual(.wildcard, acceptance(accept, "text/vnd.graphviz"));
    try testing.expectEqual(.none, acceptance(accept, "application/json"));
    try testing.expectEqual(.none, acceptance(accept, mime_html));
    try testing.expectEqual(.none, acceptance(&.{"*/*"}, mime_html));
    try testing.expectEqual(.wildcard, acceptance(&.{"*/*"}, "application/json"));
    try testing.expectEqual(.exact, acceptance(&.{ "*/*", mime_html }, mime_html));
    try testing.expectEqual(.none, acceptance(&.{}, "image/png"));
}

test "negotiateBody skips text/html for wildcard text/* so TUI prefers image/png or caption" {
    const gpa = testing.allocator;
    const html_and_png: Body = &.{.{
        .title = .{ .text = "Chart" },
        .bundle = .{ .entries = &.{
            .{ .mime = mime_html, .value = .{ .text = "<h1>Chart</h1>" } },
            .{ .mime = "image/png", .value = .{ .text = "iVBORw==" } },
            .{ .mime = mime_plain, .value = .{ .text = "Chart caption" } },
        } },
    }};

    const tui_with_png = try negotiateBody(gpa, html_and_png, &.{ "text/*", "image/png" });
    defer deinitBody(gpa, tui_with_png);
    try testing.expectEqual(@as(usize, 1), tui_with_png.len);
    try testing.expectEqual(@as(usize, 2), tui_with_png[0].bundle.entries.len);
    try testing.expectEqualStrings("image/png", tui_with_png[0].bundle.entries[0].mime);
    try testing.expectEqualStrings(mime_plain, tui_with_png[0].bundle.entries[1].mime);

    const tui_text_only = try negotiateBody(gpa, html_and_png, &.{"text/*"});
    defer deinitBody(gpa, tui_text_only);
    try testing.expectEqual(@as(usize, 1), tui_text_only.len);
    try testing.expectEqual(@as(usize, 1), tui_text_only[0].bundle.entries.len);
    try testing.expectEqualStrings(mime_plain, tui_text_only[0].bundle.entries[0].mime);
    try testing.expectEqualStrings("Chart caption", tui_text_only[0].bundle.entries[0].value.text);

    const web_explicit = try negotiateBody(gpa, html_and_png, &.{ mime_html, "text/*", "image/*" });
    defer deinitBody(gpa, web_explicit);
    try testing.expectEqualStrings(mime_html, web_explicit[0].bundle.entries[0].mime);
}

test "negotiateBundle picks markdown for rich UIs and plain text for plain clients" {
    const gpa = testing.allocator;
    const notice: Bundle = .{ .entries = &.{
        .{ .mime = mime_markdown, .value = .{ .text = "Login: [Sign in](https://example.com/auth)" } },
        .{ .mime = mime_plain, .value = .{ .text = "Login: https://example.com/auth" } },
    } };

    const rich = try negotiateBundle(gpa, notice, &.{"text/*"});
    defer rich.deinit(gpa);
    try testing.expectEqual(@as(usize, 1), rich.entries.len);
    try testing.expectEqualStrings("Login: [Sign in](https://example.com/auth)", rich.markdown().?);

    const plain_only = try negotiateBundle(gpa, notice, &.{});
    defer plain_only.deinit(gpa);
    try testing.expectEqual(@as(usize, 1), plain_only.entries.len);
    try testing.expectEqualStrings("Login: https://example.com/auth", plain_only.plain().?);
}

test "Part.actions round-trips through JSON, omits defaults, and survives negotiateBody" {
    const gpa = testing.allocator;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const plain_part: Part = .{
        .bundle = .{ .entries = &.{.{ .mime = mime_plain, .value = .{ .text = "ok" } }} },
    };
    const plain_json = try std.json.Stringify.valueAlloc(arena, plain_part, .{});
    try testing.expect(std.mem.find(u8, plain_json, "\"actions\"") == null);

    const body: Body = &.{
        .{
            .title = .{ .text = "Deploy" },
            .actions = &.{
                .{ .name = "deploy.run" },
                .{
                    .name = "deploy.rollback",
                    .label = "Rollback",
                    .icon = "undo",
                    .args = .{ .text = "{\"rev\":42}" },
                },
            },
            .bundle = .{ .entries = &.{.{ .mime = mime_plain, .value = .{ .text = "ready" } }} },
        },
        .{
            .actions = &.{.{ .name = "retry", .label = "Retry" }},
        },
    };

    const encoded = try std.json.Stringify.valueAlloc(arena, body, .{});
    try testing.expect(std.mem.find(u8, encoded, "{\"name\":\"deploy.run\"}") != null);
    try testing.expect(std.mem.find(u8, encoded, "\"args\":{\"rev\":42}") != null);

    const parsed = try std.json.parseFromSliceLeaky(Body, arena, encoded, .{});
    const duped = try dupeBody(gpa, parsed);
    defer deinitBody(gpa, duped);
    try testing.expect(eqlBody(body, duped));

    const negotiated = try negotiateBody(gpa, duped, &.{});
    defer deinitBody(gpa, negotiated);
    try testing.expectEqual(@as(usize, 2), negotiated.len);
    try testing.expectEqual(@as(usize, 2), negotiated[0].actions.len);
    try testing.expectEqualStrings("deploy.rollback", negotiated[0].actions[1].name);
    try testing.expectEqualStrings("Rollback", negotiated[0].actions[1].label.?);
    try testing.expectEqualStrings("undo", negotiated[0].actions[1].icon.?);
    try testing.expectEqualStrings("{\"rev\":42}", negotiated[0].actions[1].args.text);
    try testing.expectEqual(@as(usize, 1), negotiated[1].actions.len);
    try testing.expectEqualStrings("retry", negotiated[1].actions[0].name);
}

test "mime_input round-trips through JSON and negotiates with fallback" {
    const gpa = testing.allocator;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    try testing.expectEqualStrings("application/vnd.jig.input+json", mime_input);

    const payload =
        "{\"action\":\"review.ask\",\"placeholder\":\"Ask...\",\"label\":\"Ask\"," ++
        "\"value\":\"\",\"field\":\"question\",\"args\":{\"id\":7}}";
    const body: Body = &.{.{
        .id = "ask",
        .bundle = .{ .entries = &.{
            .{ .mime = mime_input, .value = .{ .json = payload } },
            .{ .mime = mime_plain, .value = .{ .text = "Ask about #7" } },
        } },
    }};

    const encoded = try std.json.Stringify.valueAlloc(arena, body, .{});
    const parsed = try std.json.parseFromSliceLeaky(Body, arena, encoded, .{});
    const duped = try dupeBody(gpa, parsed);
    defer deinitBody(gpa, duped);
    try testing.expect(eqlBody(body, duped));

    const accepted = try negotiateBody(gpa, duped, &.{ mime_segments, mime_input, "text/*" });
    defer deinitBody(gpa, accepted);
    try testing.expectEqual(@as(usize, 1), accepted[0].bundle.entries.len);
    try testing.expectEqualStrings(mime_input, accepted[0].bundle.entries[0].mime);
    try testing.expectEqualStrings(payload, accepted[0].bundle.entries[0].value.json);

    const fallback = try negotiateBody(gpa, duped, &.{ mime_segments, "text/*" });
    defer deinitBody(gpa, fallback);
    try testing.expectEqual(@as(usize, 1), fallback[0].bundle.entries.len);
    try testing.expectEqualStrings(mime_plain, fallback[0].bundle.entries[0].mime);
    try testing.expectEqualStrings("Ask about #7", fallback[0].bundle.plain().?);
}
test "Part JSON decode rejects parts nested deeper than max_depth" {
    const gpa = testing.allocator;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const buildNested = struct {
        fn build(alloc: std.mem.Allocator, levels: usize) ![]const u8 {
            var buf: std.ArrayList(u8) = .empty;
            for (0..levels) |i| {
                if (i > 0) try buf.appendSlice(alloc, ",\"parts\":[");
                try buf.appendSlice(alloc, "{\"bundle\":{\"text/plain\":\"x\"}");
            }
            for (0..levels) |i| {
                if (i > 0) try buf.append(alloc, ']');
                try buf.append(alloc, '}');
            }
            return buf.items;
        }
    }.build;

    const ok_json = try buildNested(arena, max_depth);
    const parsed_ok = try std.json.parseFromSliceLeaky(Part, arena, ok_json, .{});
    try testing.expectEqualStrings("x", parsed_ok.bundle.plain().?);
    const val_ok = try std.json.parseFromSliceLeaky(std.json.Value, arena, ok_json, .{});
    const parsed_val_ok = try std.json.parseFromValueLeaky(Part, arena, val_ok, .{});
    try testing.expectEqualStrings("x", parsed_val_ok.bundle.plain().?);

    const deep_json = try buildNested(arena, max_depth + 1);
    try testing.expectError(
        error.UnexpectedToken,
        std.json.parseFromSliceLeaky(Part, arena, deep_json, .{}),
    );
    const val_deep = try std.json.parseFromSliceLeaky(std.json.Value, arena, deep_json, .{});
    try testing.expectError(
        error.UnexpectedToken,
        std.json.parseFromValueLeaky(Part, arena, val_deep, .{}),
    );
}

test "Part.layout omits default stack, round-trips tabs through JSON, and survives negotiateBody" {
    const gpa = testing.allocator;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const plain_part: Part = .{
        .bundle = .{ .entries = &.{.{ .mime = mime_plain, .value = .{ .text = "ok" } }} },
    };
    const plain_json = try std.json.Stringify.valueAlloc(arena, plain_part, .{});
    try testing.expect(std.mem.find(u8, plain_json, "\"layout\"") == null);

    const tabs_body: Body = &.{.{
        .id = "tabs",
        .layout = .tabs,
        .parts = &.{
            .{
                .id = "overview",
                .title = .{ .text = "Overview" },
                .bundle = .{ .entries = &.{.{ .mime = mime_markdown, .value = .{ .text = "# Hello" } }} },
            },
            .{
                .id = "hidden",
                .title = .{ .text = "Model only" },
                .audience = .model_only,
                .bundle = .{ .entries = &.{.{ .mime = mime_plain, .value = .{ .text = "secret" } }} },
            },
        },
    }};

    const encoded = try std.json.Stringify.valueAlloc(arena, tabs_body, .{});
    try testing.expect(std.mem.find(u8, encoded, "\"layout\":\"tabs\"") != null);
    const parsed = try std.json.parseFromSliceLeaky(Body, arena, encoded, .{});
    const duped = try dupeBody(gpa, parsed);
    defer deinitBody(gpa, duped);
    try testing.expect(eqlBody(tabs_body, duped));

    const negotiated = try negotiateBody(gpa, duped, &.{"text/*"});
    defer deinitBody(gpa, negotiated);
    try testing.expectEqual(@as(usize, 1), negotiated.len);
    try testing.expectEqual(Part.Layout.tabs, negotiated[0].layout);
    try testing.expectEqual(@as(usize, 1), negotiated[0].parts.len);
    try testing.expectEqualStrings("Overview", negotiated[0].parts[0].title.?.text);
}

test "decodeAudio allowlists MIME types and decodes base64" {
    try testing.expect(isSupportedAudioType("audio/wav"));
    try testing.expect(isSupportedAudioType("audio/webm;codecs=opus"));
    try testing.expect(isSupportedAudioType("AUDIO/MP4"));
    try testing.expect(isSupportedAudioType("audio/x-flac"));
    try testing.expect(!isSupportedAudioType(""));
    try testing.expect(!isSupportedAudioType("image/png"));
    try testing.expect(!isSupportedAudioType("audio/wav\r\nX-Injected: 1"));

    const wav_b64 = "UklGRg==";
    const decoded = try decodeAudio(testing.allocator, .{
        .media_type = "audio/webm;codecs=opus",
        .data = wav_b64,
    });
    defer testing.allocator.free(decoded);
    try testing.expectEqualStrings("RIFF", decoded);

    try testing.expectError(error.EmptyAudio, decodeAudio(testing.allocator, .{
        .media_type = "audio/wav",
        .data = "",
    }));
    try testing.expectError(error.InvalidMediaType, decodeAudio(testing.allocator, .{
        .media_type = "text/plain",
        .data = wav_b64,
    }));
    try testing.expectError(error.InvalidBase64, decodeAudio(testing.allocator, .{
        .media_type = "audio/wav",
        .data = "!!!",
    }));
}

test "a bundle entry that is listed exactly precedes one that a wildcard matches" {
    const Case = struct { accept: []const []const u8, wanted: []const u8 };
    const bundle: Bundle = .{ .entries = &.{
        .{ .mime = "text/csv", .value = .{ .text = "a,b" } },
        .{ .mime = mime_html, .value = .{ .text = "<table>" } },
        .{ .mime = "image/png", .value = .{ .text = "YQ==" } },
    } };
    for ([_]Case{
        .{ .accept = &.{ "text/*", "image/png" }, .wanted = "image/png" },
        .{ .accept = &.{ "image/*", "text/*" }, .wanted = "image/png" },
        .{ .accept = &.{"*/*"}, .wanted = "text/csv" },
        .{ .accept = &.{ "text/*", mime_html }, .wanted = mime_html },
    }) |case| {
        const chosen = try negotiateBundle(testing.allocator, bundle, case.accept);
        defer chosen.deinit(testing.allocator);
        try testing.expectEqualStrings(case.wanted, chosen.entries[0].mime);
    }
}
