//! Text helpers that the Mermaid parsers share.

const std = @import("std");
const Allocator = std.mem.Allocator;

const Role = @import("../protocol/content.zig").Role;

pub const input_bytes_max: u32 = 64 * 1024;
pub const label_lines_max: u8 = 8;

/// Iterates over the statements of a diagram. Skips blank lines, comments, and
/// the front matter.
pub const Lines = struct {
    rest: std.mem.SplitIterator(u8, .scalar),

    pub fn init(source: []const u8) Lines {
        var rest = std.mem.splitScalar(u8, source, '\n');
        const first = rest.peek() orelse "";
        if (std.mem.eql(u8, trimSpace(first), "---")) {
            _ = rest.next();
            while (rest.next()) |line| {
                if (std.mem.eql(u8, trimSpace(line), "---")) break;
            }
        }
        return .{ .rest = rest };
    }

    pub fn next(self: *Lines) ?[]const u8 {
        while (self.rest.next()) |raw| {
            const line = trimSpace(stripComment(raw));
            if (line.len > 0) return line;
        }
        return null;
    }

    /// Returns the next line like `next`. The line continues while a double
    /// quote or the attributes of a node (`@{`) are open.
    pub fn nextOpen(self: *Lines) ?[]const u8 {
        while (self.rest.index) |start| {
            const text = self.rest.buffer[start..];
            const plain = isAccessibility(std.mem.trimStart(u8, text, " \t"));
            var in_quote = false;
            var in_attributes = false;
            var comment: ?usize = null;
            const end = for (text, 0..) |byte, i| {
                if (byte == '\n' and !in_quote and !in_attributes) break i;
                if (plain) continue;
                if (comment != null) {
                    if (byte == '\n') comment = null;
                } else if (byte == '"') {
                    in_quote = !in_quote;
                } else if (in_quote) {
                    continue;
                } else if (std.mem.startsWith(u8, text[i..], "%%")) {
                    comment = i;
                } else if (std.mem.startsWith(u8, text[i..], "@{")) {
                    in_attributes = true;
                } else if (byte == '}') {
                    in_attributes = false;
                }
            } else text.len;
            self.rest.index = if (end < text.len) start + end + 1 else null;
            const line = trimSpace(text[0 .. comment orelse end]);
            if (line.len > 0) return line;
        }
        return null;
    }
};

/// Reports whether `statement` is an accessible title or description. Its text
/// ends with the line.
pub fn isAccessibility(statement: []const u8) bool {
    return std.mem.startsWith(u8, statement, "accTitle:") or std.mem.startsWith(u8, statement, "accDescr:");
}

pub fn splitLabelLines(arena: Allocator, raw: []const u8) Allocator.Error![]const []const u8 {
    var inner = trimSpace(raw);
    if (inner.len >= 2 and ((inner[0] == '"' and inner[inner.len - 1] == '"') or
        (inner[0] == '\'' and inner[inner.len - 1] == '\'')))
    {
        inner = inner[1 .. inner.len - 1];
        if (inner.len >= 2 and inner[0] == '`' and inner[inner.len - 1] == '`') inner = inner[1 .. inner.len - 1];
    }

    var lines: std.ArrayList([]const u8) = .empty;
    var current: std.ArrayList(u8) = .empty;
    var i: usize = 0;

    while (i < inner.len) {
        if (matchLineBreak(inner, i)) |step| {
            try pushTrimmedLine(arena, &lines, current.items);
            current.clearRetainingCapacity();
            i += step;
            continue;
        }
        if (matchHtmlEntity(inner, i)) |entity| {
            try current.append(arena, entity.ch);
            i += entity.len;
            continue;
        }
        try current.append(arena, inner[i]);
        i += 1;
    }
    try pushTrimmedLine(arena, &lines, current.items);
    if (lines.items.len == 0) {
        try lines.append(arena, "");
    }
    return lines.items;
}

pub fn unescapeSingleLine(arena: Allocator, raw: []const u8) Allocator.Error![]const u8 {
    const lines = try splitLabelLines(arena, raw);
    if (lines.len == 0) return "";
    if (lines.len == 1) return lines[0];
    return std.mem.join(arena, " ", lines);
}

pub fn stripComment(raw: []const u8) []const u8 {
    var in_quote = false;
    var i: usize = 0;
    while (i + 1 < raw.len) : (i += 1) {
        const byte = raw[i];
        if (in_quote) {
            in_quote = byte != '"';
            continue;
        }
        if (byte == '"') {
            in_quote = true;
            continue;
        }
        if (byte == '%' and raw[i + 1] == '%') return raw[0..i];
    }
    return raw;
}

pub fn consumeKeyword(line: []const u8, keyword: []const u8) ?[]const u8 {
    if (!std.mem.startsWith(u8, line, keyword)) return null;
    if (line.len == keyword.len) return "";
    const next = line[keyword.len];
    if (next == ' ' or next == '\t') return line[keyword.len..];
    return null;
}

pub fn firstWord(text: []const u8) []const u8 {
    return text[0 .. std.mem.findAny(u8, text, " \t\r") orelse text.len];
}

pub fn trimSpace(text: []const u8) []const u8 {
    return std.mem.trim(u8, text, " \t\r\n");
}

pub fn roleFromName(name: []const u8) ?Role {
    if (std.ascii.eqlIgnoreCase(name, "accent") or std.ascii.eqlIgnoreCase(name, "info") or
        std.ascii.eqlIgnoreCase(name, "primary")) return .accent;
    if (std.ascii.eqlIgnoreCase(name, "added") or std.ascii.eqlIgnoreCase(name, "success") or
        std.ascii.eqlIgnoreCase(name, "ok") or std.ascii.eqlIgnoreCase(name, "green")) return .added;
    if (std.ascii.eqlIgnoreCase(name, "warning") or std.ascii.eqlIgnoreCase(name, "warn") or
        std.ascii.eqlIgnoreCase(name, "amber") or std.ascii.eqlIgnoreCase(name, "yellow")) return .warning;
    if (std.ascii.eqlIgnoreCase(name, "removed") or std.ascii.eqlIgnoreCase(name, "error") or
        std.ascii.eqlIgnoreCase(name, "danger") or std.ascii.eqlIgnoreCase(name, "red")) return .removed;
    if (std.ascii.eqlIgnoreCase(name, "muted") or std.ascii.eqlIgnoreCase(name, "dim") or
        std.ascii.eqlIgnoreCase(name, "subtle")) return .muted;
    if (std.ascii.eqlIgnoreCase(name, "normal")) return .normal;
    return null;
}

fn containsIgnoreCase(haystack: []const u8, needle: []const u8) bool {
    return std.ascii.findIgnoreCase(haystack, needle) != null;
}

pub fn inferRoleFromStyle(style: []const u8) ?Role {
    if (containsIgnoreCase(style, "green") or containsIgnoreCase(style, "#a3be8c") or
        containsIgnoreCase(style, "#98c379")) return .added;
    if (containsIgnoreCase(style, "red") or containsIgnoreCase(style, "#bf616a") or
        containsIgnoreCase(style, "#e06c75")) return .removed;
    if (containsIgnoreCase(style, "yellow") or containsIgnoreCase(style, "orange") or
        containsIgnoreCase(style, "#ebcb8b") or containsIgnoreCase(style, "#e5c07b")) return .warning;
    if (containsIgnoreCase(style, "blue") or containsIgnoreCase(style, "cyan") or
        containsIgnoreCase(style, "#88c0d0") or containsIgnoreCase(style, "#61afef")) return .accent;
    return null;
}

const EntityMatch = struct {
    ch: u8,
    len: usize,
};

fn pushTrimmedLine(
    arena: Allocator,
    lines: *std.ArrayList([]const u8),
    buf: []const u8,
) Allocator.Error!void {
    if (lines.items.len >= label_lines_max) return;
    const trimmed = trimSpace(buf);
    if (trimmed.len == 0) return;
    try lines.append(arena, try arena.dupe(u8, trimmed));
}

fn matchLineBreak(s: []const u8, pos: usize) ?usize {
    const tail = s[pos..];
    if (tail[0] == '\n') return 1;
    if (std.mem.startsWith(u8, tail, "\\n")) return 2;
    if (tail[0] == '<') {
        const candidates = [_][]const u8{ "<br/>", "<br />", "<br>", "<BR/>", "<BR />", "<BR>" };
        for (candidates) |cand| {
            if (std.mem.startsWith(u8, tail, cand)) return cand.len;
        }
    }
    return null;
}

fn matchHtmlEntity(s: []const u8, pos: usize) ?EntityMatch {
    if (s[pos] != '&') return null;
    const tail = s[pos..];
    const entities = [_]struct { seq: []const u8, ch: u8 }{
        .{ .seq = "&lt;", .ch = '<' },
        .{ .seq = "&gt;", .ch = '>' },
        .{ .seq = "&amp;", .ch = '&' },
        .{ .seq = "&quot;", .ch = '"' },
    };
    for (entities) |entry| {
        if (std.mem.startsWith(u8, tail, entry.seq)) return .{ .ch = entry.ch, .len = entry.seq.len };
    }
    return null;
}
