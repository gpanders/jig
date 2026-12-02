//! Styled content produced by tool renderers and owned by protocol messages.

const std = @import("std");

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
    bold: bool = false,
    italic: bool = false,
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
    text: []const u8 = "",
    runs: []const Run = &.{},

    pub const Run = struct {
        start: u32,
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
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(gpa);
        var runs: std.ArrayList(Run) = try .initCapacity(gpa, content.len);
        defer runs.deinit(gpa);
        for (content) |span| {
            const start = out.items.len;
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
            if (write > start) {
                runs.appendAssumeCapacity(.{
                    .start = @intCast(start),
                    .len = @intCast(write - start),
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
        const copy = try gpa.dupe(u8, self.text);
        errdefer gpa.free(copy);
        return .{ .text = copy, .runs = try gpa.dupe(Run, self.runs) };
    }

    pub fn deinit(self: Block, gpa: std.mem.Allocator) void {
        gpa.free(self.text);
        gpa.free(self.runs);
    }

    pub fn slice(self: Block, run: Run) []const u8 {
        std.debug.assert(run.start <= self.text.len);
        std.debug.assert(run.len <= self.text.len - run.start);
        return self.text[run.start..][0..run.len];
    }
};

pub const mime_plain = "text/plain";
pub const mime_segments = "application/vnd.jig.segments+json";
pub const mime_code = "application/vnd.jig.code+json";
pub const mime_diff = "text/x-diff";
pub const mime_markdown = "text/markdown";

/// Structured code lines for `application/vnd.jig.code+json`.
pub const Code = struct {
    language: []const u8 = "",
    lines: []const Line = &.{},

    pub const Line = struct {
        number: ?u32 = null,
        text: []const u8 = "",
        change: ?Change = null,

        pub const Change = enum { added, removed };

        pub fn jsonStringify(self: Line, json: *std.json.Stringify) std.Io.Writer.Error!void {
            try json.beginObject();
            if (self.number) |number| {
                try json.objectField("number");
                try json.write(number);
            }
            try json.objectField("text");
            try json.write(self.text);
            if (self.change) |change| {
                try json.objectField("change");
                try json.write(change);
            }
            try json.endObject();
        }
    };

    pub fn dupe(self: Code, gpa: std.mem.Allocator) std.mem.Allocator.Error!Code {
        const language = try gpa.dupe(u8, self.language);
        errdefer gpa.free(language);
        const lines = try gpa.alloc(Line, self.lines.len);
        var built: usize = 0;
        errdefer {
            for (lines[0..built]) |line| gpa.free(line.text);
            gpa.free(lines);
        }
        for (self.lines, 0..) |line, i| {
            lines[i] = .{
                .number = line.number,
                .text = try gpa.dupe(u8, line.text),
                .change = line.change,
            };
            built = i + 1;
        }
        return .{ .language = language, .lines = lines };
    }

    pub fn deinit(self: Code, gpa: std.mem.Allocator) void {
        gpa.free(self.language);
        for (self.lines) |line| gpa.free(line.text);
        gpa.free(self.lines);
    }
};

/// A MIME-keyed bundle of representations for one body part.
pub const Bundle = struct {
    entries: []const Entry = &.{},

    pub const Entry = struct {
        mime: []const u8,
        value: Value,

        pub fn dupe(self: Entry, gpa: std.mem.Allocator) std.mem.Allocator.Error!Entry {
            const mime = try gpa.dupe(u8, self.mime);
            errdefer gpa.free(mime);
            return .{ .mime = mime, .value = try self.value.dupe(gpa) };
        }

        pub fn deinit(self: Entry, gpa: std.mem.Allocator) void {
            gpa.free(self.mime);
            self.value.deinit(gpa);
        }
    };

    pub const Value = union(enum) {
        /// Plain text, diff, markdown, base64 image data, or any string-valued MIME type.
        text: []const u8,
        /// Styled spans (`application/vnd.jig.segments+json`).
        segments: Block,
        /// Structured code lines (`application/vnd.jig.code+json`).
        code: Code,
        /// Raw JSON value for any other structured MIME type.
        json: []const u8,

        pub fn dupe(self: Value, gpa: std.mem.Allocator) std.mem.Allocator.Error!Value {
            return switch (self) {
                .text => |t| .{ .text = try gpa.dupe(u8, t) },
                .segments => |b| .{ .segments = try b.dupe(gpa) },
                .code => |c| .{ .code = try c.dupe(gpa) },
                .json => |j| .{ .json = try gpa.dupe(u8, j) },
            };
        }

        pub fn deinit(self: Value, gpa: std.mem.Allocator) void {
            switch (self) {
                .text => |t| gpa.free(t),
                .segments => |b| b.deinit(gpa),
                .code => |c| c.deinit(gpa),
                .json => |j| gpa.free(j),
            }
        }
    };

    pub fn jsonStringify(self: Bundle, json: *std.json.Stringify) std.Io.Writer.Error!void {
        try json.beginObject();
        for (self.entries) |entry| {
            try json.objectField(entry.mime);
            switch (entry.value) {
                .text => |t| try json.write(t),
                .segments => |b| try json.write(b),
                .code => |c| try json.write(c),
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
            } else if (std.mem.eql(u8, mime, mime_code))
                .{ .code = try std.json.innerParse(Code, arena, source, options) }
            else blk: {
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
                break :blk .{ .json = try std.json.Stringify.valueAlloc(arena, raw, .{}) };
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
            else if (std.mem.eql(u8, mime, mime_code))
                .{ .code = try std.json.innerParseFromValue(Code, arena, kv.value_ptr.*, options) }
            else switch (kv.value_ptr.*) {
                .string => |s| .{ .text = try arena.dupe(u8, s) },
                else => .{ .json = try std.json.Stringify.valueAlloc(arena, kv.value_ptr.*, .{}) },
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

    pub fn code(self: Bundle) ?Code {
        const value = self.get(mime_code) orelse return null;
        return switch (value) {
            .code => |c| c,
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

    pub fn dupe(self: Bundle, gpa: std.mem.Allocator) std.mem.Allocator.Error!Bundle {
        const entries = try gpa.alloc(Entry, self.entries.len);
        var built: usize = 0;
        errdefer {
            for (entries[0..built]) |entry| entry.deinit(gpa);
            gpa.free(entries);
        }
        for (self.entries, 0..) |entry, i| {
            entries[i] = try entry.dupe(gpa);
            built = i + 1;
        }
        return .{ .entries = entries };
    }

    pub fn deinit(self: Bundle, gpa: std.mem.Allocator) void {
        for (self.entries) |entry| entry.deinit(gpa);
        gpa.free(self.entries);
    }
};

/// One part of a tool call or result body: optional title plus MIME bundle.
pub const Part = struct {
    title: ?[]const u8 = null,
    bundle: Bundle = .{},

    pub fn jsonStringify(self: Part, json: *std.json.Stringify) std.Io.Writer.Error!void {
        try json.beginObject();
        if (self.title) |title| {
            try json.objectField("title");
            try json.write(title);
        }
        try json.objectField("bundle");
        try json.write(self.bundle);
        try json.endObject();
    }

    pub fn dupe(self: Part, gpa: std.mem.Allocator) std.mem.Allocator.Error!Part {
        const title = if (self.title) |t| try gpa.dupe(u8, t) else null;
        errdefer if (title) |t| gpa.free(t);
        return .{ .title = title, .bundle = try self.bundle.dupe(gpa) };
    }

    pub fn deinit(self: Part, gpa: std.mem.Allocator) void {
        if (self.title) |t| gpa.free(t);
        self.bundle.deinit(gpa);
    }
};

/// A tool call or tool result body: ordered list of MIME-bundled parts.
pub const Body = []const Part;

/// Duplicates a `Body` into `gpa`.
pub fn dupeBody(gpa: std.mem.Allocator, body: Body) std.mem.Allocator.Error!Body {
    const out = try gpa.alloc(Part, body.len);
    var built: usize = 0;
    errdefer {
        for (out[0..built]) |part| part.deinit(gpa);
        gpa.free(out);
    }
    for (body, 0..) |part, i| {
        out[i] = try part.dupe(gpa);
        built = i + 1;
    }
    return out;
}

/// Frees a `Body` owned by `gpa`.
pub fn deinitBody(gpa: std.mem.Allocator, body: Body) void {
    for (body) |part| part.deinit(gpa);
    gpa.free(body);
}

/// Returns whether `accept` permits `mime`. `text/plain` is always accepted.
/// Patterns ending in `/*` match any subtype with the same type prefix.
pub fn accepts(accept: []const []const u8, mime: []const u8) bool {
    if (std.mem.eql(u8, mime, mime_plain)) return true;
    for (accept) |pattern| {
        if (std.mem.eql(u8, pattern, mime)) return true;
        if (std.mem.endsWith(u8, pattern, "/*")) {
            const prefix = pattern[0 .. pattern.len - 1];
            if (std.mem.startsWith(u8, mime, prefix)) return true;
        }
    }
    return false;
}

/// Copies `body` into `gpa`, keeping only MIME entries allowed by `accept`
/// (plus `text/plain`). Parts whose filtered bundle is empty are omitted.
pub fn filterBody(
    gpa: std.mem.Allocator,
    body: Body,
    accept: []const []const u8,
) std.mem.Allocator.Error!Body {
    var parts: std.ArrayList(Part) = .empty;
    errdefer {
        for (parts.items) |part| part.deinit(gpa);
        parts.deinit(gpa);
    }
    for (body) |part| {
        var entries: std.ArrayList(Bundle.Entry) = .empty;
        errdefer {
            for (entries.items) |entry| entry.deinit(gpa);
            entries.deinit(gpa);
        }
        for (part.bundle.entries) |entry| {
            if (!accepts(accept, entry.mime)) continue;
            try entries.append(gpa, try entry.dupe(gpa));
        }
        if (entries.items.len == 0) {
            entries.deinit(gpa);
            continue;
        }
        const title = if (part.title) |t| try gpa.dupe(u8, t) else null;
        errdefer if (title) |t| gpa.free(t);
        const owned_entries = try entries.toOwnedSlice(gpa);
        errdefer {
            for (owned_entries) |entry| entry.deinit(gpa);
            gpa.free(owned_entries);
        }
        try parts.append(gpa, .{ .title = title, .bundle = .{ .entries = owned_entries } });
    }
    return parts.toOwnedSlice(gpa);
}

/// Joins the plain text across all parts of `body` (for tests and plain views).
pub fn bodyPlain(arena: std.mem.Allocator, body: Body) std.mem.Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (body) |part| {
        if (part.bundle.plain()) |t| try out.appendSlice(arena, t);
    }
    return out.items;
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

/// Builds a `Part` carrying `application/vnd.jig.segments+json` (when styled)
/// and `text/plain`. If all spans have the default style, keeps `text/plain` only.
pub fn segmentsPart(
    arena: std.mem.Allocator,
    items: Content,
    plain_override: ?[]const u8,
) std.mem.Allocator.Error!?Part {
    const block: Block = try .init(arena, items);
    const fallback = if (plain_override) |p| try normalizeText(arena, p) else block.text;
    if (block.runs.len == 0 and fallback.len == 0) return null;
    var styled = false;
    for (block.runs) |run| {
        if (!std.meta.eql(run.style, .{})) {
            styled = true;
            break;
        }
    }
    if (!styled and std.mem.eql(u8, fallback, block.text)) {
        return .{
            .bundle = .{
                .entries = try arena.dupe(Bundle.Entry, &.{
                    .{ .mime = mime_plain, .value = .{ .text = fallback } },
                }),
            },
        };
    }
    return .{
        .bundle = .{
            .entries = try arena.dupe(Bundle.Entry, &.{
                .{ .mime = mime_plain, .value = .{ .text = fallback } },
                .{ .mime = mime_segments, .value = .{ .segments = block } },
            }),
        },
    };
}

/// Builds a single-part body from `Content`, or empty body if empty.
pub fn segmentsBody(
    arena: std.mem.Allocator,
    items: Content,
    plain_override: ?[]const u8,
) std.mem.Allocator.Error!Body {
    const part = (try segmentsPart(arena, items, plain_override)) orelse return &.{};
    return arena.dupe(Part, &.{part});
}

/// Splits `source` into `Code.Line` entries, numbered from `first_line` when non-null.
pub fn codeLines(
    arena: std.mem.Allocator,
    source: []const u8,
    first_line: ?u32,
) std.mem.Allocator.Error![]const Code.Line {
    if (source.len == 0) return &.{};
    const clean = try normalizeText(arena, source);
    const trimmed = std.mem.cutSuffix(u8, clean, "\n") orelse clean;
    var list: std.ArrayList(Code.Line) = .empty;
    var it = std.mem.splitScalar(u8, trimmed, '\n');
    var line_no: ?u32 = first_line;
    while (it.next()) |line| {
        try list.append(arena, .{ .number = line_no, .text = line });
        if (line_no) |n| line_no = n +| 1;
    }
    return list.items;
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
            const ext = base[dot + 1 ..];
            const lower = try arena.alloc(u8, ext.len);
            for (ext, lower) |byte, *dst| dst.* = std.ascii.toLower(byte);
            return lower;
        }
    }
    return arena.dupe(u8, base);
}

/// Builds a `Part` carrying `application/vnd.jig.code+json` and, when
/// `plain_text` is non-empty, `text/plain`.
pub fn codePart(
    arena: std.mem.Allocator,
    code_value: Code,
    plain_text: []const u8,
) std.mem.Allocator.Error!Part {
    if (plain_text.len == 0) {
        return .{
            .bundle = .{
                .entries = try arena.dupe(Bundle.Entry, &.{
                    .{ .mime = mime_code, .value = .{ .code = code_value } },
                }),
            },
        };
    }
    const clean = try normalizeText(arena, plain_text);
    return .{
        .bundle = .{
            .entries = try arena.dupe(Bundle.Entry, &.{
                .{ .mime = mime_plain, .value = .{ .text = clean } },
                .{ .mime = mime_code, .value = .{ .code = code_value } },
            }),
        },
    };
}

/// Builds a `Part` carrying `text/markdown` and `text/plain`.
pub fn markdownPart(
    arena: std.mem.Allocator,
    markdown_text: []const u8,
) std.mem.Allocator.Error!Part {
    const clean = try normalizeText(arena, markdown_text);
    return .{
        .bundle = .{
            .entries = try arena.dupe(Bundle.Entry, &.{
                .{ .mime = mime_plain, .value = .{ .text = clean } },
                .{ .mime = mime_markdown, .value = .{ .text = clean } },
            }),
        },
    };
}

/// Builds a single-part `text/markdown` body, or empty body when `markdown_text` is empty.
pub fn markdownBody(
    arena: std.mem.Allocator,
    markdown_text: []const u8,
) std.mem.Allocator.Error!Body {
    if (markdown_text.len == 0) return &.{};
    return try arena.dupe(Part, &.{try markdownPart(arena, markdown_text)});
}

/// Builds a `Part` carrying `text/x-diff` and `text/plain`.
pub fn diffPart(
    arena: std.mem.Allocator,
    diff_text: []const u8,
    plain_text: []const u8,
) std.mem.Allocator.Error!Part {
    return .{
        .bundle = .{
            .entries = try arena.dupe(Bundle.Entry, &.{
                .{ .mime = mime_plain, .value = .{ .text = try normalizeText(arena, plain_text) } },
                .{ .mime = mime_diff, .value = .{ .text = try normalizeText(arena, diff_text) } },
            }),
        },
    };
}

/// Builds an image `Part` carrying `<media_type>` (base64 data) and a `text/plain`
/// fallback (the given `caption`, or a short `[image: <subtype>]` placeholder).
pub fn imagePart(
    arena: std.mem.Allocator,
    media_type: []const u8,
    base64_data: []const u8,
    caption: ?[]const u8,
) std.mem.Allocator.Error!Part {
    const fallback = if (caption) |text_caption|
        if (text_caption.len > 0) try normalizeText(arena, text_caption) else try imagePlaceholder(arena, media_type)
    else
        try imagePlaceholder(arena, media_type);
    return .{
        .bundle = .{
            .entries = try arena.dupe(Bundle.Entry, &.{
                .{ .mime = mime_plain, .value = .{ .text = fallback } },
                .{ .mime = media_type, .value = .{ .text = base64_data } },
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

test "Part and Bundle round-trip text, segments, code, diff, image, and custom JSON" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const seg: Block = try .init(arena, &.{
        .{ .text = "ok", .style = .{ .bold = true } },
    });
    const parts = [_]Part{
        .{
            .title = "file.zig",
            .bundle = .{ .entries = &.{
                .{ .mime = mime_plain, .value = .{ .text = "const x = 1;\n" } },
                .{
                    .mime = mime_code,
                    .value = .{ .code = .{
                        .language = "zig",
                        .lines = &.{
                            .{ .number = 1, .text = "const x = 1;" },
                            .{ .text = "added", .change = .added },
                        },
                    } },
                },
            } },
        },
        .{
            .bundle = .{ .entries = &.{
                .{ .mime = mime_plain, .value = .{ .text = "ok" } },
                .{ .mime = mime_segments, .value = .{ .segments = seg } },
                .{ .mime = "application/x-custom+json", .value = .{ .json = "{\"k\":1}" } },
            } },
        },
        try imagePart(arena, "image/png", "AAAA", null),
        .{
            .bundle = .{ .entries = &.{
                .{ .mime = "application/x-only+json", .value = .{ .json = "{\"x\":1}" } },
            } },
        },
    };

    var out: std.Io.Writer.Allocating = .init(arena);
    var json: std.json.Stringify = .{ .writer = &out.writer };
    try json.write(&parts);
    const parsed = try std.json.parseFromSliceLeaky([]const Part, arena, out.written(), .{});
    try testing.expectEqual(parts.len, parsed.len);
    try testing.expectEqualStrings("file.zig", parsed[0].title.?);
    try testing.expectEqualStrings("zig", parsed[0].bundle.code().?.language);
    try testing.expectEqual(@as(?u32, 1), parsed[0].bundle.code().?.lines[0].number);
    try testing.expectEqual(@as(?u32, null), parsed[0].bundle.code().?.lines[1].number);
    try testing.expectEqual(Code.Line.Change.added, parsed[0].bundle.code().?.lines[1].change.?);
    try testing.expectEqual(null, parsed[1].title);
    try testing.expect(parsed[1].bundle.segments().?.runs[0].style.bold);
    try testing.expectEqualStrings("{\"k\":1}", parsed[1].bundle.get("application/x-custom+json").?.json);
    try testing.expectEqualStrings("[image: png]", parsed[2].bundle.plain().?);
    try testing.expectEqualStrings("AAAA", parsed[2].bundle.get("image/png").?.text);

    // Filter with empty accept list keeps text/plain only (image keeps placeholder, custom-only part drops).
    const plain_only = try filterBody(testing.allocator, &parts, &.{});
    defer deinitBody(testing.allocator, plain_only);
    try testing.expectEqual(@as(usize, 3), plain_only.len);
    try testing.expectEqual(@as(usize, 1), plain_only[0].bundle.entries.len);
    try testing.expectEqualStrings(mime_plain, plain_only[0].bundle.entries[0].mime);
    try testing.expectEqualStrings("[image: png]", plain_only[2].bundle.plain().?);
    try testing.expectEqual(null, plain_only[2].bundle.get("image/png"));

    // Filter with exact type + image/* wildcard keeps code and image/png, drops segments and custom JSON.
    const filtered = try filterBody(testing.allocator, &parts, &.{ mime_code, "image/*" });
    defer deinitBody(testing.allocator, filtered);
    try testing.expectEqual(@as(usize, 3), filtered.len);
    try testing.expect(filtered[0].bundle.code() != null);
    try testing.expect(filtered[1].bundle.segments() == null);
    try testing.expect(filtered[1].bundle.get("application/x-custom+json") == null);
    try testing.expectEqualStrings("AAAA", filtered[2].bundle.get("image/png").?.text);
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

test "Code round-trips lines with number, change, and no number through JSON" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const original = [_]Part{
        .{
            .title = "@@ -1,2 +1,2 @@",
            .bundle = .{
                .entries = &.{
                    .{
                        .mime = mime_code,
                        .value = .{
                            .code = .{
                                .language = "lua",
                                .lines = &.{
                                    .{ .number = 1, .text = "local a = 1", .change = .removed },
                                    .{ .number = 1, .text = "local a = 2", .change = .added },
                                    .{ .text = "return a" },
                                },
                            },
                        },
                    },
                },
            },
        },
    };
    const encoded = try std.json.Stringify.valueAlloc(arena, original, .{});
    const decoded = try std.json.parseFromSliceLeaky(Body, arena, encoded, .{});
    try testing.expectEqual(@as(usize, 1), decoded.len);
    try testing.expectEqualStrings("@@ -1,2 +1,2 @@", decoded[0].title.?);
    const code = decoded[0].bundle.code().?;
    try testing.expectEqualStrings("lua", code.language);
    try testing.expectEqual(@as(usize, 3), code.lines.len);
    try testing.expectEqual(@as(?u32, 1), code.lines[0].number);
    try testing.expectEqual(Code.Line.Change.removed, code.lines[0].change.?);
    try testing.expectEqual(@as(?u32, 1), code.lines[1].number);
    try testing.expectEqual(Code.Line.Change.added, code.lines[1].change.?);
    try testing.expectEqual(@as(?u32, null), code.lines[2].number);
    try testing.expectEqual(@as(?Code.Line.Change, null), code.lines[2].change);
}
