//! Prompt editor model: a text buffer with a grapheme-aligned cursor and word wrapping.

const std = @import("std");

const vaxis = @import("vaxis");

const attachments = @import("../protocol/attachments.zig");
const ui_content = @import("../protocol/content.zig");
const completion = @import("completion.zig");

/// Maximum number of visible prompt rows.
pub const max_rows = 8;

/// Maximum number of pasted lines before using a paste marker.
pub const max_paste_lines = 10;

/// Maximum number of bytes in a paste before using a paste marker.
pub const max_paste_chars = 1000;

pub const Row = struct {
    /// Byte range of the row in the text buffer; the newline is not included.
    start: usize,
    end: usize,
};

pub const Paste = struct {
    id: usize,
    range: attachments.ByteRange,
    label: []const u8,
    /// The pasted text, or an image's bytes in base64.
    content: []const u8,
    /// The media type of an image, or empty for text.
    media_type: []const u8 = "",

    fn deinit(self: Paste, gpa: std.mem.Allocator) void {
        gpa.free(self.label);
        gpa.free(self.content);
        if (self.media_type.len > 0) gpa.free(self.media_type);
    }
};

pub const Editor = struct {
    gpa: std.mem.Allocator,
    /// Scratch space for the wrapping done while a key moves the cursor; reset per key.
    arena: std.heap.ArenaAllocator,
    text: std.ArrayList(u8) = .empty,
    pastes: std.ArrayList(Paste) = .empty,
    annotations: std.ArrayList(completion.Annotation) = .empty,
    next_paste_id: usize = 1,
    /// Byte offset of the cursor; always on a grapheme boundary.
    cursor: usize = 0,
    /// First visible row when the wrapped text is taller than `max_rows`.
    scroll: usize = 0,
    /// How the terminal measures the display width of a grapheme.
    width_method: vaxis.gwidth.Method = .wcwidth,

    pub fn init(gpa: std.mem.Allocator) Editor {
        return .{ .gpa = gpa, .arena = .init(gpa) };
    }

    pub fn deinit(self: *Editor) void {
        self.arena.deinit();
        self.text.deinit(self.gpa);
        for (self.pastes.items) |paste| {
            self.gpa.free(paste.label);
            self.gpa.free(paste.content);
            self.gpa.free(paste.media_type);
        }
        self.pastes.deinit(self.gpa);
        for (self.annotations.items) |ann| ann.deinit(self.gpa);
        self.annotations.deinit(self.gpa);
        self.* = undefined;
    }

    pub fn annotationAt(self: *const Editor, offset: usize) ?*const completion.Annotation {
        for (self.annotations.items) |*ann| {
            if (offset >= ann.range.start and offset < ann.range.end) return ann;
        }
        return null;
    }

    pub fn hasUnavailableAnnotation(self: *const Editor) ?[]const u8 {
        for (self.annotations.items) |ann| {
            if (!ann.available) return ann.provider;
        }
        return null;
    }

    pub fn replaceCompletionRange(
        self: *Editor,
        range: attachments.ByteRange,
        replacement: []const u8,
        annotation: ?completion.Annotation,
    ) !void {
        errdefer if (annotation) |ann| ann.deinit(self.gpa);
        const start: usize = range.start;
        const end: usize = range.end;
        std.debug.assert(start <= end);
        std.debug.assert(end <= self.text.items.len);
        if (annotation != null) try self.annotations.ensureUnusedCapacity(self.gpa, 1);
        if (end > start) self.deleteRange(start, end);
        self.cursor = start;
        try self.insert(replacement);
        if (annotation) |ann| self.insertAnnotationSorted(ann);
    }

    fn insertAnnotationSorted(self: *Editor, ann: completion.Annotation) void {
        var idx = self.annotations.items.len;
        while (idx > 0 and self.annotations.items[idx - 1].range.start > ann.range.start) : (idx -= 1) {}
        self.annotations.insertAssumeCapacity(idx, ann);
    }

    fn updateAnnotationsOnInsert(self: *Editor, at: usize, len: u32) void {
        if (len == 0) return;
        var index: usize = 0;
        while (index < self.annotations.items.len) {
            const ann = &self.annotations.items[index];
            if (ann.range.end <= at) {
                index += 1;
                continue;
            }
            if (ann.range.start >= at) {
                ann.range = attachments.rebaseRange(ann.range, len);
                index += 1;
                continue;
            }
            ann.deinit(self.gpa);
            _ = self.annotations.orderedRemove(index);
        }
    }

    fn updateAnnotationsOnDelete(self: *Editor, from: usize, to: usize) void {
        if (to <= from) return;
        const shift: u32 = @intCast(to - from);
        var index: usize = 0;
        while (index < self.annotations.items.len) {
            const ann = &self.annotations.items[index];
            if (ann.range.end <= from) {
                index += 1;
                continue;
            }
            if (ann.range.start >= to) {
                ann.range.start -= shift;
                ann.range.end -= shift;
                index += 1;
                continue;
            }
            ann.deinit(self.gpa);
            _ = self.annotations.orderedRemove(index);
        }
    }

    pub fn pasteCount(self: *const Editor) usize {
        return self.pastes.items.len;
    }

    pub fn cursorHome(self: *Editor, width: u16) !void {
        _ = self.arena.reset(.retain_capacity);
        try self.home(self.arena.allocator(), width);
    }

    pub fn cursorEnd(self: *Editor, width: u16) !void {
        _ = self.arena.reset(.retain_capacity);
        try self.endOfLine(self.arena.allocator(), width);
    }

    pub fn wordLeft(self: *Editor) void {
        self.cursor = wordStart(self.text.items, self.cursor);
        self.leavePaste(false);
    }

    pub fn wordRight(self: *Editor) void {
        self.cursor = wordEnd(self.text.items, self.cursor);
        self.leavePaste(true);
    }

    pub fn deleteWordBack(self: *Editor) void {
        self.deleteRange(spacedWordStart(self.text.items, self.cursor), self.cursor);
    }

    pub fn deleteWordForward(self: *Editor) void {
        self.deleteRange(self.cursor, wordEnd(self.text.items, self.cursor));
    }

    pub fn deleteToStart(self: *Editor) void {
        const start = lineStart(self.text.items, self.cursor);
        self.deleteRange(if (start == self.cursor) self.cursor -| 1 else start, self.cursor);
    }

    pub fn deleteToEnd(self: *Editor) void {
        const end = lineEnd(self.text.items, self.cursor);
        const joined = end == self.cursor and end < self.text.items.len;
        self.deleteRange(self.cursor, if (joined) end + 1 else end);
    }

    /// Applies `key` with the full built-in editor key set (used by dialogs
    /// and standalone editor instances).
    pub fn handleKey(self: *Editor, key: vaxis.Key, width: u16) !bool {
        if (try self.handleEmacsKey(key, width)) return true;
        return self.handleUnboundKey(key, width);
    }

    /// Applies hardware navigation, deletion, and printable input that are not
    /// bound as named TUI actions.
    pub fn handleUnboundKey(self: *Editor, key: vaxis.Key, width: u16) !bool {
        _ = self.arena.reset(.retain_capacity);
        const arena = self.arena.allocator();

        if (key.matches(vaxis.Key.backspace, .{})) {
            self.backspace();
            return true;
        }
        if (key.matches(vaxis.Key.delete, .{})) {
            self.delete();
            return true;
        }
        if (key.matches(vaxis.Key.left, .{})) {
            self.left();
            return true;
        }
        if (key.matches(vaxis.Key.right, .{})) {
            self.right();
            return true;
        }
        if (key.matches(vaxis.Key.home, .{})) {
            try self.home(arena, width);
            return true;
        }
        if (key.matches(vaxis.Key.end, .{})) {
            try self.endOfLine(arena, width);
            return true;
        }
        if (key.matches(vaxis.Key.left, .{ .alt = true }) or key.matches(vaxis.Key.left, .{ .ctrl = true })) {
            self.wordLeft();
            return true;
        }
        if (key.matches(vaxis.Key.right, .{ .alt = true }) or key.matches(vaxis.Key.right, .{ .ctrl = true })) {
            self.wordRight();
            return true;
        }
        if (key.matches(vaxis.Key.backspace, .{ .alt = true })) {
            self.deleteRange(wordStart(self.text.items, self.cursor), self.cursor);
            return true;
        }
        if (key.matches(vaxis.Key.up, .{})) {
            try self.up(arena, width);
            return true;
        }
        if (key.matches(vaxis.Key.down, .{})) {
            try self.down(arena, width);
            return true;
        }
        if (key.text) |text| if (!key.mods.ctrl) {
            try self.insert(text);
            return true;
        };
        return false;
    }

    fn handleEmacsKey(self: *Editor, key: vaxis.Key, width: u16) !bool {
        if (key.matches('a', .{ .ctrl = true })) {
            try self.cursorHome(width);
            return true;
        }
        if (key.matches('e', .{ .ctrl = true })) {
            try self.cursorEnd(width);
            return true;
        }
        const Bind = struct { u21, vaxis.Key.Modifiers, *const fn (*Editor) void };
        const bindings = [_]Bind{
            .{ 'd', .{ .ctrl = true }, delete },
            .{ 'b', .{ .ctrl = true }, left },
            .{ 'f', .{ .ctrl = true }, right },
            .{ 'b', .{ .alt = true }, wordLeft },
            .{ 'f', .{ .alt = true }, wordRight },
            .{ 'w', .{ .ctrl = true }, deleteWordBack },
            .{ 'd', .{ .alt = true }, deleteWordForward },
            .{ 'u', .{ .ctrl = true }, deleteToStart },
            .{ 'k', .{ .ctrl = true }, deleteToEnd },
        };
        for (bindings) |b| {
            if (key.matches(b[0], b[1])) {
                b[2](self);
                return true;
            }
        }
        return false;
    }

    /// Inserts pasted text, normalizing newlines/tabs and replacing large
    /// pastes with an atomic placeholder marker.
    pub fn insertPaste(self: *Editor, raw: []const u8) !void {
        var normalized: std.ArrayList(u8) = .empty;
        defer normalized.deinit(self.gpa);
        var index: usize = 0;
        while (index < raw.len) : (index += 1) {
            switch (raw[index]) {
                '\r' => {
                    try normalized.append(self.gpa, '\n');
                    if (index + 1 < raw.len and raw[index + 1] == '\n') {
                        index += 1;
                    }
                },
                '\t' => try normalized.appendSlice(self.gpa, "    "),
                else => try normalized.append(self.gpa, raw[index]),
            }
        }
        const text = normalized.items;
        const lines: usize = if (text.len == 0)
            0
        else
            std.mem.countScalar(u8, text, '\n') + @intFromBool(!std.mem.endsWith(u8, text, "\n"));
        const label = try self.pasteLabel(self.gpa, text.len, lines) orelse return self.insert(text);
        errdefer self.gpa.free(label);
        const content = try normalized.toOwnedSlice(self.gpa);
        errdefer self.gpa.free(content);
        try self.insertMarker(label, content, "");
    }

    pub fn insertImage(self: *Editor, media_type: []const u8, data: []const u8) !void {
        const slash = std.mem.findScalar(u8, media_type, '/') orelse return error.InvalidMediaType;
        const subtype = media_type[slash + 1 ..];
        const bytes = std.base64.standard.Decoder.calcSizeForSlice(data) catch return error.InvalidImage;
        const label = try self.gpa.print("[image #{d} {s} {d} KB]", .{
            self.next_paste_id,
            subtype,
            std.math.divCeil(usize, bytes, 1024) catch unreachable,
        });
        errdefer self.gpa.free(label);
        const kind = try self.gpa.dupe(u8, media_type);
        errdefer self.gpa.free(kind);
        const copy = try self.gpa.dupe(u8, data);
        errdefer self.gpa.free(copy);
        try self.insertMarker(label, copy, kind);
    }

    fn insertMarker(self: *Editor, label: []const u8, content: []const u8, media_type: []const u8) !void {
        const at = self.cursor;
        try self.pastes.ensureUnusedCapacity(self.gpa, 1);
        try self.text.insertSlice(self.gpa, at, label);
        const shift: u32 = @intCast(@min(label.len, std.math.maxInt(u32)));
        self.shiftMarkersAtOrAfter(at, shift);
        self.updateAnnotationsOnInsert(at, shift);
        const start: u32 = @intCast(at);
        const end: u32 = start + shift;
        self.insertPasteSorted(.{
            .id = self.next_paste_id,
            .range = .{ .start = start, .end = end },
            .label = label,
            .content = content,
            .media_type = media_type,
        });
        self.cursor = at + label.len;
        self.next_paste_id += 1;
    }

    fn insertPasteSorted(self: *Editor, item: Paste) void {
        var idx = self.pastes.items.len;
        while (idx > 0 and self.pastes.items[idx - 1].range.start > item.range.start) : (idx -= 1) {}
        self.pastes.insertAssumeCapacity(idx, item);
    }

    fn shiftMarkersAtOrAfter(self: *Editor, offset: usize, len: u32) void {
        if (len == 0) return;
        for (self.pastes.items) |*paste| {
            if (paste.range.start >= offset) {
                paste.range = attachments.rebaseRange(paste.range, len);
            }
        }
    }

    /// Replaces editor text with `text`, preserving existing image paste
    /// entries and reference annotations whose exact spans appear unambiguously
    /// once in `text` (used by `open_editor`). Never infers new annotations.
    pub fn replaceTextKeepingImages(self: *Editor, text: []const u8) !void {
        var kept: std.ArrayList(Paste) = .empty;
        errdefer {
            for (kept.items) |paste| paste.deinit(self.gpa);
            kept.deinit(self.gpa);
        }
        var old = self.pastes;
        self.pastes = .empty;
        for (old.items) |paste| {
            if (paste.media_type.len > 0) {
                if (findUniqueRange(text, paste.label)) |range| {
                    var copy = paste;
                    copy.range = range;
                    try kept.append(self.gpa, copy);
                    continue;
                }
            }
            paste.deinit(self.gpa);
        }
        old.deinit(self.gpa);
        sortPastes(kept.items);

        var kept_anns: std.ArrayList(completion.Annotation) = .empty;
        errdefer {
            for (kept_anns.items) |ann| ann.deinit(self.gpa);
            kept_anns.deinit(self.gpa);
        }
        var old_anns = self.annotations;
        self.annotations = .empty;
        for (old_anns.items) |ann| {
            if (ann.range.start < ann.range.end and ann.range.end <= self.text.items.len) {
                const slice_text = self.text.items[ann.range.start..ann.range.end];
                if (findUniqueRange(text, slice_text)) |range| {
                    if (!rangeOverlapsPastes(kept.items, range) and !rangeOverlapsAnnotations(kept_anns.items, range)) {
                        var copy = ann;
                        copy.range = range;
                        try kept_anns.append(self.gpa, copy);
                        continue;
                    }
                }
            }
            ann.deinit(self.gpa);
        }
        old_anns.deinit(self.gpa);
        sortAnnotations(kept_anns.items);

        self.pastes = kept;
        self.annotations = kept_anns;
        self.text.clearRetainingCapacity();
        if (text.len > 0) try self.text.appendSlice(self.gpa, text);
        self.cursor = self.text.items.len;
    }

    fn findUniqueRange(text: []const u8, needle: []const u8) ?attachments.ByteRange {
        if (needle.len == 0) return null;
        const first = std.mem.find(u8, text, needle) orelse return null;
        const second = std.mem.findPos(u8, text, first + needle.len, needle);
        if (second != null) return null;
        return .{ .start = @intCast(first), .end = @intCast(first + needle.len) };
    }

    fn rangeOverlapsPastes(items: []const Paste, range: attachments.ByteRange) bool {
        for (items) |item| {
            if (item.range.start < range.end and range.start < item.range.end) return true;
        }
        return false;
    }

    fn rangeOverlapsAnnotations(items: []const completion.Annotation, range: attachments.ByteRange) bool {
        for (items) |item| {
            if (item.range.start < range.end and range.start < item.range.end) return true;
        }
        return false;
    }

    fn sortAnnotations(items: []completion.Annotation) void {
        var i: usize = 1;
        while (i < items.len) : (i += 1) {
            const key = items[i];
            var j = i;
            while (j > 0 and items[j - 1].range.start > key.range.start) : (j -= 1) {
                items[j] = items[j - 1];
            }
            items[j] = key;
        }
    }

    fn sortPastes(items: []Paste) void {
        var i: usize = 1;
        while (i < items.len) : (i += 1) {
            const key = items[i];
            var j = i;
            while (j > 0 and items[j - 1].range.start > key.range.start) : (j -= 1) {
                items[j] = items[j - 1];
            }
            items[j] = key;
        }
    }

    /// Prepends returned `text` and installs `items` using their exact byte
    /// ranges (rebasing existing draft markers and annotations when prepending).
    /// Appends unpositioned images at the end.
    pub fn restoreAttachments(
        self: *Editor,
        text: []const u8,
        items: []const attachments.PromptAttachment,
        providers: []const attachments.AttachmentProvider,
    ) !void {
        const has_text = std.mem.trim(u8, text, &std.ascii.whitespace).len > 0;
        if (!has_text and items.len == 0) return;
        if (has_text) {
            const empty_draft = std.mem.trim(u8, self.slice(), &std.ascii.whitespace).len == 0;
            if (empty_draft and self.pastes.items.len == 0 and self.annotations.items.len == 0) {
                self.clear();
                try self.insert(text);
            } else {
                self.cursor = 0;
                try self.insert("\n\n");
                self.cursor = 0;
                try self.insert(text);
            }
        }
        for (items) |item| {
            const range = item.range orelse continue;
            if (!has_text) continue;
            if (!attachments.validateByteRange(self.text.items[0..text.len], range)) continue;
            switch (item.kind) {
                .paste, .image => try self.installReturnedMarker(range, item.kind),
                .reference => |ref| try self.installReturnedAnnotation(range, ref, providers),
            }
        }
        for (items) |item| {
            if (item.range != null) continue;
            switch (item.kind) {
                .image => |img| {
                    self.cursor = self.text.items.len;
                    if (self.text.items.len > 0 and !std.ascii.isWhitespace(self.text.items[self.text.items.len - 1])) {
                        try self.insert(" ");
                    }
                    try self.insertImage(img.media_type, img.data);
                },
                .paste, .reference => {},
            }
        }
        self.cursor = self.text.items.len;
    }

    fn installReturnedAnnotation(
        self: *Editor,
        range: attachments.ByteRange,
        ref: attachments.PromptAttachment.Reference,
        providers: []const attachments.AttachmentProvider,
    ) !void {
        if (rangeOverlapsPastes(self.pastes.items, range)) return;
        if (rangeOverlapsAnnotations(self.annotations.items, range)) return;
        const prov = try self.gpa.dupe(u8, ref.provider);
        errdefer self.gpa.free(prov);
        const val = try self.gpa.dupe(u8, ref.value);
        errdefer self.gpa.free(val);
        try self.annotations.ensureUnusedCapacity(self.gpa, 1);
        self.insertAnnotationSorted(.{
            .range = range,
            .provider = prov,
            .value = val,
            .available = completion.hasResolvableProvider(providers, ref.provider),
        });
    }

    fn installReturnedMarker(
        self: *Editor,
        range: attachments.ByteRange,
        kind: attachments.PromptAttachment.Kind,
    ) !void {
        if (rangeOverlapsPastes(self.pastes.items, range)) return;
        if (rangeOverlapsAnnotations(self.annotations.items, range)) return;
        const label = try self.gpa.dupe(u8, self.text.items[range.start..range.end]);
        errdefer self.gpa.free(label);
        const content: []const u8, const media_type: []const u8 = switch (kind) {
            .paste => |paste| .{ try self.gpa.dupe(u8, paste), "" },
            .image => |img| img_blk: {
                const copy = try self.gpa.dupe(u8, img.data);
                errdefer self.gpa.free(copy);
                break :img_blk .{ copy, try self.gpa.dupe(u8, img.media_type) };
            },
            .reference => {
                self.gpa.free(label);
                return;
            },
        };
        errdefer {
            self.gpa.free(content);
            if (media_type.len > 0) self.gpa.free(media_type);
        }
        try self.pastes.ensureUnusedCapacity(self.gpa, 1);
        self.insertPasteSorted(.{
            .id = self.next_paste_id,
            .range = range,
            .label = label,
            .content = content,
            .media_type = media_type,
        });
        self.next_paste_id += 1;
    }

    /// Snapshot of unexpanded text and ordered submitted attachments with exact
    /// UTF-8 byte ranges.
    pub const Submitted = struct {
        text: []const u8,
        items: []const attachments.PromptAttachment,

        pub fn deinit(self: Submitted, gpa: std.mem.Allocator) void {
            gpa.free(self.text);
            attachments.deinitSubmitted(gpa, self.items);
        }
    };

    /// Builds an owned unexpanded submission snapshot from the editor buffer
    /// and its live range-tracked markers and reference annotations.
    pub fn submit(self: *const Editor, gpa: std.mem.Allocator) !Submitted {
        const text = try gpa.dupe(u8, self.text.items);
        errdefer gpa.free(text);
        const total = self.pastes.items.len + self.annotations.items.len;
        if (total == 0) return .{ .text = text, .items = &.{} };
        const items = try gpa.alloc(attachments.PromptAttachment, total);
        var built: usize = 0;
        errdefer {
            for (items[0..built]) |item| item.deinit(gpa);
            gpa.free(items);
        }
        var pi: usize = 0;
        var ai: usize = 0;
        while (pi < self.pastes.items.len or ai < self.annotations.items.len) {
            const take_paste = if (pi >= self.pastes.items.len)
                false
            else if (ai >= self.annotations.items.len)
                true
            else
                self.pastes.items[pi].range.start <= self.annotations.items[ai].range.start;
            if (take_paste) {
                const paste = self.pastes.items[pi];
                pi += 1;
                const kind: attachments.PromptAttachment.Kind = if (paste.media_type.len > 0) blk: {
                    const mt = try gpa.dupe(u8, paste.media_type);
                    errdefer gpa.free(mt);
                    break :blk .{ .image = .{ .media_type = mt, .data = try gpa.dupe(u8, paste.content) } };
                } else .{ .paste = try gpa.dupe(u8, paste.content) };
                items[built] = .{ .range = paste.range, .kind = kind };
            } else {
                const ann = self.annotations.items[ai];
                ai += 1;
                const prov = try gpa.dupe(u8, ann.provider);
                errdefer gpa.free(prov);
                const val = try gpa.dupe(u8, ann.value);
                items[built] = .{
                    .range = ann.range,
                    .kind = .{ .reference = .{ .provider = prov, .value = val } },
                };
            }
            built += 1;
        }
        return .{ .text = text, .items = items };
    }

    /// Copies of the images with live markers in the text, in range order.
    /// The caller owns the slice and each image's strings.
    pub fn images(self: *const Editor, gpa: std.mem.Allocator) ![]ui_content.Image {
        var out: std.ArrayList(ui_content.Image) = .empty;
        errdefer {
            for (out.items) |image| {
                gpa.free(image.media_type);
                gpa.free(image.data);
            }
            out.deinit(gpa);
        }
        for (self.pastes.items) |paste| {
            if (paste.media_type.len == 0) continue;
            try out.ensureUnusedCapacity(gpa, 1);
            const media_type = try gpa.dupe(u8, paste.media_type);
            errdefer gpa.free(media_type);
            out.appendAssumeCapacity(.{ .media_type = media_type, .data = try gpa.dupe(u8, paste.content) });
        }
        return out.toOwnedSlice(gpa);
    }

    /// The marker that the next paste of `len` normalized bytes in `lines`
    /// lines gets, or null when the paste is inserted as text. The caller owns
    /// the marker.
    fn pasteLabel(self: *const Editor, gpa: std.mem.Allocator, len: usize, lines: usize) !?[]u8 {
        if (lines <= max_paste_lines and len <= max_paste_chars) return null;
        const id = self.next_paste_id;

        if (lines > max_paste_lines) {
            return try gpa.print("[paste #{d} +{d} lines]", .{ id, lines });
        }

        return try gpa.print("[paste #{d} {d} chars]", .{ id, len });
    }

    /// Returns the expanded text and clears the buffer. The caller owns the text.
    pub fn take(self: *Editor) ![]const u8 {
        const owned = try self.expand();
        self.clear();
        return owned;
    }

    /// The text with each paste marker replaced by its content. The caller owns it.
    pub fn expand(self: *const Editor) ![]const u8 {
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(self.gpa);
        const text = self.text.items;
        var offset: usize = 0;
        for (self.pastes.items) |paste| {
            const start: usize = paste.range.start;
            const end: usize = paste.range.end;
            if (start < offset or end > text.len) continue;
            try out.appendSlice(self.gpa, text[offset..start]);
            try out.appendSlice(self.gpa, if (paste.media_type.len > 0) paste.label else paste.content);
            offset = end;
        }
        try out.appendSlice(self.gpa, text[offset..]);
        return out.toOwnedSlice(self.gpa);
    }

    /// Deletes bytes `start..end` (expanded to cover whole paste markers),
    /// moves the cursor to `start`, drops any removed markers, and shifts
    /// subsequent marker ranges left.
    fn deleteRange(self: *Editor, start: usize, end: usize) void {
        var from = start;
        var to = end;
        for (self.pastes.items) |paste| {
            const pstart: usize = paste.range.start;
            const pend: usize = paste.range.end;
            if (from > pstart and from < pend) from = pstart;
            if (to > pstart and to < pend) to = pend;
            if (from < pend and to > pstart) {
                from = @min(from, pstart);
                to = @max(to, pend);
            }
        }
        const removed = to - from;
        self.text.replaceRangeAssumeCapacity(from, removed, &.{});
        self.cursor = from;
        self.updateAnnotationsOnDelete(from, to);
        const shift: u32 = @intCast(removed);
        var index: usize = 0;
        while (index < self.pastes.items.len) {
            const paste = &self.pastes.items[index];
            if (paste.range.start >= from and paste.range.end <= to) {
                paste.deinit(self.gpa);
                _ = self.pastes.orderedRemove(index);
                continue;
            }
            if (paste.range.start >= to) {
                paste.range.start -= shift;
                paste.range.end -= shift;
            }
            index += 1;
        }
    }

    pub fn slice(self: *const Editor) []const u8 {
        return self.text.items;
    }

    pub fn isEmpty(self: *const Editor) bool {
        return self.text.items.len == 0;
    }

    pub fn clear(self: *Editor) void {
        self.text.clearRetainingCapacity();
        for (self.pastes.items) |paste| {
            self.gpa.free(paste.label);
            self.gpa.free(paste.content);
            self.gpa.free(paste.media_type);
        }
        self.pastes.clearRetainingCapacity();
        for (self.annotations.items) |ann| ann.deinit(self.gpa);
        self.annotations.clearRetainingCapacity();
        self.next_paste_id = 1;
        self.cursor = 0;
        self.scroll = 0;
    }

    /// Inserts text at the cursor, shifts markers and annotations after it, and moves the cursor after it.
    pub fn insert(self: *Editor, bytes: []const u8) !void {
        const at = self.cursor;
        try self.text.insertSlice(self.gpa, at, bytes);
        const shift: u32 = @intCast(@min(bytes.len, std.math.maxInt(u32)));
        self.shiftMarkersAtOrAfter(at, shift);
        self.updateAnnotationsOnInsert(at, shift);
        self.cursor = at + bytes.len;
    }

    pub fn newline(self: *Editor) !void {
        try self.insert("\n");
    }

    pub fn backspace(self: *Editor) void {
        self.deleteRange(previousBoundary(self.text.items, self.cursor), self.cursor);
    }

    pub fn delete(self: *Editor) void {
        self.deleteRange(self.cursor, nextBoundary(self.text.items, self.cursor));
    }

    pub fn left(self: *Editor) void {
        self.cursor = previousBoundary(self.text.items, self.cursor);
        self.leavePaste(false);
    }

    pub fn right(self: *Editor) void {
        self.cursor = nextBoundary(self.text.items, self.cursor);
        self.leavePaste(true);
    }

    pub fn home(self: *Editor, arena: std.mem.Allocator, width: usize) !void {
        const wrapped = try self.rows(arena, width);
        const row = rowOf(wrapped, self.cursor);
        self.cursor = wrapped[row].start;
        self.leavePaste(false);
    }

    pub fn endOfLine(self: *Editor, arena: std.mem.Allocator, width: usize) !void {
        const wrapped = try self.rows(arena, width);
        const row = rowOf(wrapped, self.cursor);
        const line = wrapped[row];
        // A soft-wrapped row ends where the next row starts, so stop on its last grapheme.
        const soft = row + 1 < wrapped.len and wrapped[row + 1].start == line.end;
        self.cursor = if (soft) previousBoundary(self.text.items, line.end) else line.end;
        self.leavePaste(true);
    }

    pub fn up(self: *Editor, arena: std.mem.Allocator, width: usize) !void {
        try self.moveRow(arena, width, -1);
        self.leavePaste(false);
    }

    pub fn down(self: *Editor, arena: std.mem.Allocator, width: usize) !void {
        try self.moveRow(arena, width, 1);
        self.leavePaste(true);
    }

    /// Moves a cursor inside a live paste label to the label's end, or to its start when not `forward`.
    fn leavePaste(self: *Editor, forward: bool) void {
        const marker = self.markerAround(self.cursor) orelse return;
        self.cursor = if (forward) marker.end else marker.start;
    }

    const Range = struct { start: usize, end: usize };

    /// The live paste marker that has `offset` strictly inside it.
    fn markerAround(self: *const Editor, offset: usize) ?Range {
        for (self.pastes.items) |paste| {
            const start: usize = paste.range.start;
            const end: usize = paste.range.end;
            if (offset > start and offset < end) {
                return .{ .start = start, .end = end };
            }
        }
        return null;
    }

    /// Wrapped rows of the buffer at `width` columns.
    pub fn rows(self: *const Editor, arena: std.mem.Allocator, width: usize) ![]Row {
        return wrap(arena, self.text.items, width, self.width_method);
    }

    /// Visible height, 1 to `max_rows`, keeping the cursor row in view.
    pub fn height(self: *Editor, arena: std.mem.Allocator, width: usize) !usize {
        const wrapped = try self.rows(arena, width);
        const rows_count = wrapped.len;
        const cursor_row = rowOf(wrapped, self.cursor);
        if (cursor_row < self.scroll) {
            self.scroll = cursor_row;
        }
        if (cursor_row >= self.scroll + max_rows) {
            self.scroll = cursor_row + 1 - max_rows;
        }
        const visible = @min(rows_count, max_rows);
        if (self.scroll > rows_count -| visible) {
            self.scroll = rows_count -| visible;
        }
        return visible;
    }

    fn moveRow(self: *Editor, arena: std.mem.Allocator, width: usize, delta: i8) !void {
        const wrapped = try self.rows(arena, width);
        const current = rowOf(wrapped, self.cursor);
        const column = vaxis.gwidth.gwidth(self.text.items[wrapped[current].start..self.cursor], self.width_method);
        const target: isize = @as(isize, @intCast(current)) + delta;
        if (target < 0 or target >= @as(isize, @intCast(wrapped.len))) {
            return;
        }
        const row = wrapped[@intCast(target)];
        self.cursor = offsetAtColumn(self.text.items[row.start..row.end], column, self.width_method) + row.start;
    }
};

/// Wraps `text` to `width` columns across newlines, spaces and hard breaks.
pub fn wrap(arena: std.mem.Allocator, text: []const u8, width: usize, method: vaxis.gwidth.Method) ![]Row {
    var list: std.ArrayList(Row) = .empty;
    const columns = @max(width, 1);
    var start: usize = 0;
    while (true) {
        const limit = rowEnd(text, start, columns, method);
        try list.append(arena, .{ .start = start, .end = limit });
        if (limit >= text.len) {
            // The cursor after a full row would sit past the right edge.
            if (limit > start and vaxis.gwidth.gwidth(text[start..limit], method) >= columns) {
                try list.append(arena, .{ .start = text.len, .end = text.len });
            }
            break;
        }
        start = if (text[limit] == 0x0a) limit + 1 else limit;
        if (start >= text.len) {
            try list.append(arena, .{ .start = text.len, .end = text.len });
            break;
        }
    }
    return list.items;
}

pub fn rowOf(wrapped: []const Row, cursor: usize) usize {
    var index: usize = 0;
    for (wrapped, 0..) |row, i| {
        if (cursor >= row.start) {
            index = i;
        }
    }
    return index;
}

/// Byte offset in `text` whose column is closest to `column` without passing it.
fn offsetAtColumn(text: []const u8, column: usize, method: vaxis.gwidth.Method) usize {
    var columns: usize = 0;
    var offset: usize = 0;
    var iter = vaxis.unicode.graphemeIterator(text);
    while (iter.next()) |grapheme| {
        const bytes = grapheme.bytes(text);
        const width = vaxis.gwidth.gwidth(bytes, method);
        if (columns + width > column) {
            return offset;
        }
        columns += width;
        offset += bytes.len;
    }
    return offset;
}

/// End of the row that starts at `start`: the next newline, the last space that
/// fits, or a hard break when a single grapheme is wider than the row.
fn rowEnd(text: []const u8, start: usize, width: usize, method: vaxis.gwidth.Method) usize {
    var columns: usize = 0;
    var offset = start;
    var break_at: ?usize = null;
    var iter = vaxis.unicode.graphemeIterator(text[start..]);
    while (iter.next()) |grapheme| {
        const bytes = grapheme.bytes(text[start..]);
        if (std.mem.eql(u8, bytes, "\n")) {
            return offset;
        }
        const glyph_width = vaxis.gwidth.gwidth(bytes, method);
        if (columns + glyph_width > width) {
            return break_at orelse if (offset == start) offset + bytes.len else offset;
        }
        columns += glyph_width;
        offset += bytes.len;
        if (std.mem.eql(u8, bytes, " ")) {
            break_at = offset;
        }
    }
    return offset;
}

/// Readline word characters. Every non-ASCII byte counts as part of a word.
fn isWordByte(byte: u8) bool {
    return byte == '_' or byte >= 0x80 or std.ascii.isAlphanumeric(byte);
}

/// Start of the word before `from`, as readline's backward-word finds it.
fn wordStart(text: []const u8, from: usize) usize {
    var index = from;
    while (index > 0 and !isWordByte(text[index - 1])) : (index -= 1) {}
    while (index > 0 and isWordByte(text[index - 1])) : (index -= 1) {}
    return alignToGrapheme(text, index, false);
}

/// End of the word after `from`, as readline's forward-word finds it.
fn wordEnd(text: []const u8, from: usize) usize {
    var index = from;
    while (index < text.len and !isWordByte(text[index])) : (index += 1) {}
    while (index < text.len and isWordByte(text[index])) : (index += 1) {}
    return alignToGrapheme(text, index, true);
}

/// Start of the whitespace-delimited word before `from`, as readline's unix-word-rubout finds it.
fn spacedWordStart(text: []const u8, from: usize) usize {
    var index = from;
    while (index > 0 and std.ascii.isWhitespace(text[index - 1])) : (index -= 1) {}
    while (index > 0 and !std.ascii.isWhitespace(text[index - 1])) : (index -= 1) {}
    return alignToGrapheme(text, index, false);
}

/// Moves `offset` to the start of the grapheme that contains it, or to its end when `forward`.
fn alignToGrapheme(text: []const u8, offset: usize, forward: bool) usize {
    var iter = vaxis.unicode.graphemeIterator(text);
    while (iter.next()) |grapheme| {
        const end = grapheme.start + grapheme.len;
        if (offset < end) {
            return if (forward and offset > grapheme.start) end else grapheme.start;
        }
    }
    return text.len;
}

fn lineStart(text: []const u8, from: usize) usize {
    const newline = std.mem.findScalarLast(u8, text[0..from], '\n') orelse return 0;
    return newline + 1;
}

fn lineEnd(text: []const u8, from: usize) usize {
    return std.mem.findScalarPos(u8, text, from, '\n') orelse text.len;
}

fn previousBoundary(text: []const u8, from: usize) usize {
    if (from == 0) {
        return 0;
    }
    var last_start: usize = 0;
    var offset: usize = 0;
    var iter = vaxis.unicode.graphemeIterator(text[0..from]);
    while (iter.next()) |grapheme| {
        last_start = offset;
        offset += grapheme.bytes(text[0..from]).len;
    }
    return last_start;
}

fn nextBoundary(text: []const u8, from: usize) usize {
    if (from >= text.len) {
        return text.len;
    }
    var iter = vaxis.unicode.graphemeIterator(text[from..]);
    const grapheme = iter.next() orelse return text.len;
    return from + grapheme.bytes(text[from..]).len;
}

const testing = std.testing;

test "typing inserts at the cursor" {
    var editor: Editor = .init(testing.allocator);
    defer editor.deinit();

    try editor.insert("ab");
    try editor.insert("c");
    try testing.expectEqualStrings("abc", editor.slice());
    try testing.expectEqual(@as(usize, 3), editor.cursor);
    try editor.newline();
    try editor.insert("d");
    try testing.expectEqualStrings("abc\nd", editor.slice());
}

test "backspace and delete remove one grapheme" {
    var editor: Editor = .init(testing.allocator);
    defer editor.deinit();

    try editor.insert("a\u{e9}b");
    editor.backspace();
    try testing.expectEqualStrings("a\u{e9}", editor.slice());
    editor.backspace();
    try testing.expectEqualStrings("a", editor.slice());
    try testing.expectEqual(@as(usize, 1), editor.cursor);

    editor.cursor = 0;
    editor.delete();
    try testing.expectEqualStrings("", editor.slice());
}

test "arrow keys move by grapheme" {
    var editor: Editor = .init(testing.allocator);
    defer editor.deinit();
    try editor.insert("a\u{e9}b");

    editor.left();
    try testing.expectEqual(@as(usize, 3), editor.cursor);
    editor.left();
    try testing.expectEqual(@as(usize, 1), editor.cursor);
    editor.right();
    try testing.expectEqual(@as(usize, 3), editor.cursor);
    editor.left();
    editor.left();
    editor.left();
    try testing.expectEqual(@as(usize, 0), editor.cursor);
}

fn press(editor: *Editor, codepoint: u21, mods: vaxis.Key.Modifiers) !void {
    _ = try editor.handleKey(.{ .codepoint = codepoint, .mods = mods }, 80);
}

test "alt+b and alt+f move by word, as do alt+left and alt+right" {
    var editor: Editor = .init(testing.allocator);
    defer editor.deinit();
    try editor.insert("foo bar_baz, qux");

    try press(&editor, 'b', .{ .alt = true });
    try testing.expectEqual(@as(usize, 13), editor.cursor);
    try press(&editor, vaxis.Key.left, .{ .alt = true });
    try testing.expectEqual(@as(usize, 4), editor.cursor);
    try press(&editor, 'f', .{ .alt = true });
    try testing.expectEqual(@as(usize, 11), editor.cursor);
    try press(&editor, vaxis.Key.right, .{ .alt = true });
    try testing.expectEqual(@as(usize, 16), editor.cursor);
}

test "word keys never split a grapheme" {
    var editor: Editor = .init(testing.allocator);
    defer editor.deinit();
    try editor.insert("a #\u{fe0f}\u{20e3}");

    try press(&editor, 'b', .{ .alt = true });
    try testing.expectEqual(@as(usize, 2), editor.cursor);
    try press(&editor, 'd', .{ .alt = true });
    try testing.expectEqualStrings("a ", editor.slice());

    try editor.insert("#\u{fe0f}\u{20e3}");
    try press(&editor, vaxis.Key.backspace, .{ .alt = true });
    try testing.expectEqualStrings("a ", editor.slice());
}

test "word and line keys change nothing at the buffer edges" {
    var editor: Editor = .init(testing.allocator);
    defer editor.deinit();
    try editor.insert("ab");

    try press(&editor, 'f', .{ .alt = true });
    try press(&editor, 'd', .{ .alt = true });
    try press(&editor, 'k', .{ .ctrl = true });
    try testing.expectEqualStrings("ab", editor.slice());
    try testing.expectEqual(@as(usize, 2), editor.cursor);

    editor.cursor = 0;
    try press(&editor, 'b', .{ .alt = true });
    try press(&editor, 'u', .{ .ctrl = true });
    try press(&editor, 'w', .{ .ctrl = true });
    try testing.expectEqualStrings("ab", editor.slice());
    try testing.expectEqual(@as(usize, 0), editor.cursor);
}

test "ctrl+a, ctrl+e, ctrl+b, ctrl+f and ctrl+d act as home, end, left, right and delete" {
    var editor: Editor = .init(testing.allocator);
    defer editor.deinit();
    try editor.insert("abc");

    try press(&editor, 'a', .{ .ctrl = true });
    try testing.expectEqual(@as(usize, 0), editor.cursor);
    try press(&editor, 'f', .{ .ctrl = true });
    try testing.expectEqual(@as(usize, 1), editor.cursor);
    try press(&editor, 'd', .{ .ctrl = true });
    try testing.expectEqualStrings("ac", editor.slice());
    try press(&editor, 'e', .{ .ctrl = true });
    try testing.expectEqual(@as(usize, 2), editor.cursor);
    try press(&editor, 'b', .{ .ctrl = true });
    try testing.expectEqual(@as(usize, 1), editor.cursor);
}

test "ctrl+w deletes back to a space, alt+backspace and alt+d delete a word" {
    var editor: Editor = .init(testing.allocator);
    defer editor.deinit();

    try editor.insert("foo bar.baz ");
    try press(&editor, 'w', .{ .ctrl = true });
    try testing.expectEqualStrings("foo ", editor.slice());

    try editor.insert("bar.baz");
    try press(&editor, vaxis.Key.backspace, .{ .alt = true });
    try testing.expectEqualStrings("foo bar.", editor.slice());
    try testing.expectEqual(@as(usize, 8), editor.cursor);

    editor.cursor = 3;
    try press(&editor, 'd', .{ .alt = true });
    try testing.expectEqualStrings("foo.", editor.slice());
    try testing.expectEqual(@as(usize, 3), editor.cursor);
}

test "ctrl+k and ctrl+u delete to line edge or join lines at edge" {
    var editor: Editor = .init(testing.allocator);
    defer editor.deinit();
    try editor.insert("one\ntwo three\nfour");

    editor.cursor = 8;
    try press(&editor, 'k', .{ .ctrl = true });
    try testing.expectEqualStrings("one\ntwo \nfour", editor.slice());
    try press(&editor, 'k', .{ .ctrl = true });
    try testing.expectEqualStrings("one\ntwo four", editor.slice());
    try testing.expectEqual(@as(usize, 8), editor.cursor);

    try press(&editor, 'u', .{ .ctrl = true });
    try testing.expectEqualStrings("one\nfour", editor.slice());
    try testing.expectEqual(@as(usize, 4), editor.cursor);
    try press(&editor, 'u', .{ .ctrl = true });
    try testing.expectEqualStrings("onefour", editor.slice());
    try testing.expectEqual(@as(usize, 3), editor.cursor);
}

test "word and line keys treat a marker as one word" {
    var editor: Editor = .init(testing.allocator);
    defer editor.deinit();
    try editor.insert("ab ");
    try editor.insertPaste("a\nb\nc\nd\ne\nf\ng\nh\ni\nj\nk");
    try editor.insert(" cd");
    const marker_end = editor.slice().len - 3;

    try press(&editor, 'b', .{ .alt = true });
    try press(&editor, 'b', .{ .alt = true });
    try testing.expectEqual(@as(usize, 3), editor.cursor);
    try press(&editor, 'f', .{ .alt = true });
    try testing.expectEqual(marker_end, editor.cursor);

    try press(&editor, 'w', .{ .ctrl = true });
    try testing.expectEqualStrings("ab  cd", editor.slice());
    try testing.expectEqual(@as(usize, 0), editor.pasteCount());

    try editor.insertPaste("a\nb\nc\nd\ne\nf\ng\nh\ni\nj\nk");
    editor.cursor = 3;
    try press(&editor, 'd', .{ .alt = true });
    try testing.expectEqualStrings("ab  cd", editor.slice());
    try testing.expectEqual(@as(usize, 0), editor.pasteCount());

    try editor.insertPaste("a\nb\nc\nd\ne\nf\ng\nh\ni\nj\nk");
    try press(&editor, 'u', .{ .ctrl = true });
    try testing.expectEqualStrings(" cd", editor.slice());
    try testing.expectEqual(@as(usize, 0), editor.pasteCount());
}

test "a deletion next to a marker keeps its paste" {
    var editor: Editor = .init(testing.allocator);
    defer editor.deinit();
    try editor.insertPaste("a\nb\nc\nd\ne\nf\ng\nh\ni\nj\nk");
    try editor.insert(" cd");

    try press(&editor, 'w', .{ .ctrl = true });
    editor.backspace();
    try testing.expectEqual(@as(usize, 1), editor.pasteCount());

    const taken = try editor.take();
    defer testing.allocator.free(taken);
    try testing.expectEqualStrings("a\nb\nc\nd\ne\nf\ng\nh\ni\nj\nk", taken);
}

test "home and end move within the wrapped row" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var editor: Editor = .init(testing.allocator);
    defer editor.deinit();
    try editor.insert("one two three");

    try editor.home(arena, 7);
    try testing.expectEqual(@as(usize, 8), editor.cursor);
    try editor.endOfLine(arena, 7);
    try testing.expectEqual(@as(usize, 13), editor.cursor);
}

test "up and down move between wrapped rows" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var editor: Editor = .init(testing.allocator);
    defer editor.deinit();
    try editor.insert("one two three");

    editor.cursor = 2;
    try editor.down(arena, 7);
    try testing.expectEqual(@as(usize, 6), editor.cursor);
    try editor.up(arena, 7);
    try testing.expectEqual(@as(usize, 2), editor.cursor);
}

test "the editor wraps by display width and grows to eight rows" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var editor: Editor = .init(testing.allocator);
    defer editor.deinit();
    try editor.insert("aaaa bbbb cccc");

    try testing.expectEqual(@as(usize, 2), (try editor.rows(arena, 10)).len);
    try testing.expectEqual(@as(usize, 2), try editor.height(arena, 10));

    try editor.insert("\n1\n2\n3\n4\n5\n6\n7");
    try testing.expectEqual(@as(usize, 8), try editor.height(arena, 10));
    try testing.expect(editor.scroll > 0);
}

test "take returns the text and clears the buffer" {
    var editor: Editor = .init(testing.allocator);
    defer editor.deinit();
    try editor.insert("hello");
    const taken = try editor.take();
    defer testing.allocator.free(taken);

    try testing.expectEqualStrings("hello", taken);
    try testing.expect(editor.isEmpty());
    try testing.expectEqual(@as(usize, 0), editor.cursor);
}

test "take expands the paste markers so the agent and the user see the same text" {
    var editor: Editor = .init(testing.allocator);
    defer editor.deinit();

    try editor.insertPaste("a\nb\nc\nd\ne\nf\ng\nh\ni\nj\nk\nl");
    try editor.insert("!");

    const taken = try editor.take();
    defer testing.allocator.free(taken);

    try testing.expectEqualStrings("a\nb\nc\nd\ne\nf\ng\nh\ni\nj\nk\nl!", taken);
    try testing.expect(editor.isEmpty());
    try testing.expectEqual(@as(usize, 0), editor.pasteCount());
}

test "end stops at the last grapheme of a soft-wrapped row" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var editor: Editor = .init(testing.allocator);
    defer editor.deinit();
    try editor.insert("one two three");

    editor.cursor = 2;
    try editor.endOfLine(arena, 7);
    try testing.expectEqual(@as(usize, 3), editor.cursor);

    editor.clear();
    try editor.insert("abcd");
    editor.cursor = 0;
    try editor.endOfLine(arena, 4);
    try testing.expectEqual(@as(usize, 3), editor.cursor);
}

test "a twenty line prompt keeps eight visible rows and follows the cursor" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var editor: Editor = .init(testing.allocator);
    defer editor.deinit();
    for (0..20) |line| {
        try editor.insert("l");
        try editor.insert(try arena.print("{d}", .{line}));
        if (line < 19) {
            try editor.newline();
        }
    }

    try testing.expectEqual(@as(usize, 8), try editor.height(arena, 20));
    // The cursor sits on the last row, so the window shows the last eight rows.
    try testing.expectEqual(@as(usize, 12), editor.scroll);

    editor.cursor = 0;
    try testing.expectEqual(@as(usize, 8), try editor.height(arena, 20));
    try testing.expectEqual(@as(usize, 0), editor.scroll);
}

test "take expands adjacent markers" {
    var editor: Editor = .init(testing.allocator);
    defer editor.deinit();

    try editor.insertPaste("a\nb\nc\nd\ne\nf\ng\nh\ni\nj\nk");
    try editor.insertPaste("0\n1\n2\n3\n4\n5\n6\n7\n8\n9\nX");

    const taken = try editor.take();
    defer testing.allocator.free(taken);
    try testing.expectEqualStrings("a\nb\nc\nd\ne\nf\ng\nh\ni\nj\nk0\n1\n2\n3\n4\n5\n6\n7\n8\n9\nX", taken);
}

test "take keeps marker look-alikes that are not live pastes" {
    var editor: Editor = .init(testing.allocator);
    defer editor.deinit();

    try editor.insertPaste("a\nb\nc\nd\ne\nf\ng\nh\ni\nj\nk");
    try editor.insert("[paste #9 +11 lines]");

    const taken = try editor.take();
    defer testing.allocator.free(taken);
    try testing.expectEqualStrings("a\nb\nc\nd\ne\nf\ng\nh\ni\nj\nk[paste #9 +11 lines]", taken);
}

test "a large paste becomes one marker and expands on submit" {
    var editor: Editor = .init(testing.allocator);
    defer editor.deinit();

    try editor.insertPaste("a\nb\nc\nd\ne\nf\ng\nh\ni\nj\nk\nl");
    try testing.expectEqualStrings("[paste #1 +12 lines]", editor.slice());
    try testing.expectEqual(@as(usize, 1), editor.pasteCount());

    const taken = try editor.take();
    defer testing.allocator.free(taken);
    try testing.expectEqualStrings("a\nb\nc\nd\ne\nf\ng\nh\ni\nj\nk\nl", taken);
    try testing.expectEqual(@as(usize, 0), editor.pasteCount());
}

test "a trailing newline does not count as a pasted line" {
    var editor: Editor = .init(testing.allocator);
    defer editor.deinit();

    try editor.insertPaste("a\nb\nc\nd\ne\nf\ng\nh\ni\nj\nk\nl\n");
    try testing.expectEqualStrings("[paste #1 +12 lines]", editor.slice());
}

test "a small paste is inserted literally with normalized newlines and tabs" {
    var editor: Editor = .init(testing.allocator);
    defer editor.deinit();

    try editor.insertPaste("a\r\nb\rc\td");
    try testing.expectEqualStrings("a\nb\nc    d", editor.slice());
    try testing.expectEqual(@as(usize, 0), editor.pasteCount());
}

test "a long single line paste uses a character marker" {
    var editor: Editor = .init(testing.allocator);
    defer editor.deinit();

    const long = try testing.allocator.alloc(u8, 1001);
    defer testing.allocator.free(long);
    @memset(long, 'x');
    try editor.insertPaste(long);
    try testing.expectEqualStrings("[paste #1 1001 chars]", editor.slice());
}

test "backspace removes a marker and its paste as one unit" {
    var editor: Editor = .init(testing.allocator);
    defer editor.deinit();

    try editor.insertPaste("a\nb\nc\nd\ne\nf\ng\nh\ni\nj\nk");
    editor.backspace();
    try testing.expectEqualStrings("", editor.slice());
    try testing.expectEqual(@as(usize, 0), editor.pasteCount());

    const taken = try editor.take();
    defer testing.allocator.free(taken);
    try testing.expectEqualStrings("", taken);
}

test "an image becomes a marker that stays in the text and gives its image on submit" {
    var editor: Editor = .init(testing.allocator);
    defer editor.deinit();

    const data: [4096]u8 = @splat('A');
    try editor.insert("see ");
    try editor.insertImage("image/png", &data);
    try editor.insert(" and ");
    try editor.insertImage("image/jpeg", "eA==");
    try testing.expectEqualStrings("see [image #1 png 3 KB] and [image #2 jpeg 1 KB]", editor.slice());

    const shown = try editor.images(testing.allocator);
    defer {
        for (shown) |image| {
            testing.allocator.free(image.media_type);
            testing.allocator.free(image.data);
        }
        testing.allocator.free(shown);
    }
    try testing.expectEqual(2, shown.len);
    try testing.expectEqualStrings("image/png", shown[0].media_type);
    try testing.expectEqualStrings("eA==", shown[1].data);

    const taken = try editor.take();
    defer testing.allocator.free(taken);
    try testing.expectEqualStrings("see [image #1 png 3 KB] and [image #2 jpeg 1 KB]", taken);
}

test "backspace removes an image marker and its image" {
    var editor: Editor = .init(testing.allocator);
    defer editor.deinit();

    try editor.insertImage("image/png", "aGk=");
    try editor.insertImage("image/png", "aGk=");
    editor.backspace();
    try testing.expectEqualStrings("[image #1 png 1 KB]", editor.slice());
    const shown = try editor.images(testing.allocator);
    defer {
        for (shown) |image| {
            testing.allocator.free(image.media_type);
            testing.allocator.free(image.data);
        }
        testing.allocator.free(shown);
    }
    try testing.expectEqual(1, shown.len);
}

test "the cursor jumps over a marker" {
    var editor: Editor = .init(testing.allocator);
    defer editor.deinit();

    try editor.insertPaste("a\nb\nc\nd\ne\nf\ng\nh\ni\nj\nk");
    editor.left();
    try testing.expectEqual(@as(usize, 0), editor.cursor);
    editor.right();
    try testing.expectEqualStrings("[paste #1 +11 lines]", editor.slice());
    try testing.expectEqual(@as(usize, 20), editor.cursor);
}

test "home, end, up and down never stop inside a marker" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var editor: Editor = .init(testing.allocator);
    defer editor.deinit();
    try editor.insert("ab");
    try editor.insertPaste("a\nb\nc\nd\ne\nf\ng\nh\ni\nj\nk");
    // At ten columns the marker wraps over three rows: "ab[paste ", "#1 +11 ", "lines]".
    const start = 2;
    const end = editor.slice().len;

    try editor.home(arena, 10);
    try testing.expectEqual(@as(usize, start), editor.cursor);

    editor.cursor = end;
    try editor.up(arena, 10);
    try testing.expectEqual(@as(usize, start), editor.cursor);

    editor.cursor = 0;
    try editor.endOfLine(arena, 10);
    try testing.expectEqual(end, editor.cursor);

    editor.cursor = 0;
    try editor.down(arena, 10);
    try testing.expectEqual(end, editor.cursor);

    try editor.insert("!");
    const taken = try editor.take();
    defer testing.allocator.free(taken);
    try testing.expectEqualStrings("aba\nb\nc\nd\ne\nf\ng\nh\ni\nj\nk!", taken);
}

test "paste ids count up and restart after submit" {
    var editor: Editor = .init(testing.allocator);
    defer editor.deinit();

    try editor.insertPaste("a\nb\nc\nd\ne\nf\ng\nh\ni\nj\nk");
    const second = try testing.allocator.dupe(u8, "[paste #2 +11 lines]");
    defer testing.allocator.free(second);
    try editor.insertPaste("0\n1\n2\n3\n4\n5\n6\n7\n8\n9\nX");
    try testing.expect(std.mem.find(u8, editor.slice(), "[paste #1 +11 lines]") != null);
    try testing.expect(std.mem.find(u8, editor.slice(), second) != null);

    const display = try editor.take();
    testing.allocator.free(display);
    try editor.insertPaste("a\nb\nc\nd\ne\nf\ng\nh\ni\nj\nk");
    try testing.expectEqualStrings("[paste #1 +11 lines]", editor.slice());
}

fn pasteTwice(gpa: std.mem.Allocator) !void {
    var editor: Editor = .init(gpa);
    defer editor.deinit();
    try editor.insertPaste("a\nb");
    try editor.insertPaste("a\nb\nc\nd\ne\nf\ng\nh\ni\nj\nk");
}

test "a paste that runs out of memory frees what it allocated" {
    try testing.checkAllAllocationFailures(testing.allocator, pasteTwice, .{});
}

test "paste threshold is strictly 10 lines or 1000 UTF-8 bytes" {
    var editor: Editor = .init(testing.allocator);
    defer editor.deinit();

    const ten_lines = "1\n2\n3\n4\n5\n6\n7\n8\n9\n10\n";
    try editor.insertPaste(ten_lines);
    try testing.expectEqual(@as(usize, 0), editor.pasteCount());
    try testing.expectEqualStrings(ten_lines, editor.slice());
    editor.clear();

    const eleven_lines = "1\n2\n3\n4\n5\n6\n7\n8\n9\n10\n11";
    try editor.insertPaste(eleven_lines);
    try testing.expectEqual(@as(usize, 1), editor.pasteCount());
    try testing.expectEqualStrings("[paste #1 +11 lines]", editor.slice());
    editor.clear();

    var utf8_buf: [1001]u8 = undefined;
    var pos: usize = 0;
    while (pos < 1000) : (pos += 2) {
        @memcpy(utf8_buf[pos .. pos + 2], "é");
    }
    utf8_buf[1000] = 'x';
    try editor.insertPaste(utf8_buf[0..1000]);
    try testing.expectEqual(@as(usize, 0), editor.pasteCount());
    editor.clear();

    try editor.insertPaste(&utf8_buf);
    try testing.expectEqual(@as(usize, 1), editor.pasteCount());
    try testing.expectEqualStrings("[paste #1 1001 chars]", editor.slice());
}

test "literal image lookalikes never acquire content and restore rebases existing markers" {
    var editor: Editor = .init(testing.allocator);
    defer editor.deinit();

    try editor.insert("draft ");
    try editor.insertImage("image/png", "ZHI=");
    const returned_text = "[image #1 png 1 KB] and [paste #1 +11 lines]";
    const returned_items = [_]attachments.PromptAttachment{
        .{
            .range = .{ .start = 24, .end = 44 },
            .kind = .{ .paste = "big @foo" },
        },
    };
    try editor.restoreAttachments(returned_text, &returned_items, &.{});
    const submitted = try editor.submit(testing.allocator);
    defer submitted.deinit(testing.allocator);
    try testing.expectEqualStrings(
        "[image #1 png 1 KB] and [paste #1 +11 lines]\n\ndraft [image #1 png 1 KB]",
        submitted.text,
    );
    try testing.expectEqual(@as(usize, 2), submitted.items.len);
    try testing.expectEqual(attachments.ByteRange{ .start = 24, .end = 44 }, submitted.items[0].range.?);
    try testing.expectEqualStrings("big @foo", submitted.items[0].kind.paste);
    try testing.expectEqual(attachments.ByteRange{ .start = 52, .end = 71 }, submitted.items[1].range.?);
    try testing.expectEqualStrings("ZHI=", submitted.items[1].kind.image.data);
}

test "editor tracks annotations across edits, pastes, external edits, recall, and mixed submits" {
    const gpa = testing.allocator;
    const providers = [_]attachments.AttachmentProvider{
        .{ .name = "file", .prefix = "@", .can_complete = true, .can_resolve = true },
    };
    var editor: Editor = .init(gpa);
    defer editor.deinit();

    try editor.insert("see @src");
    try editor.replaceCompletionRange(
        .{ .start = 4, .end = 8 },
        "@a.zig",
        .{
            .range = .{ .start = 4, .end = 10 },
            .provider = try gpa.dupe(u8, "file"),
            .value = try gpa.dupe(u8, "a.zig"),
            .available = true,
        },
    );
    try testing.expectEqualStrings("see @a.zig", editor.slice());
    try testing.expectEqual(@as(usize, 1), editor.annotations.items.len);
    try testing.expectEqual(attachments.ByteRange{ .start = 4, .end = 10 }, editor.annotations.items[0].range);

    editor.cursor = 4;
    try editor.insert("xx");
    try testing.expectEqual(attachments.ByteRange{ .start = 6, .end = 12 }, editor.annotations.items[0].range);

    editor.cursor = 12;
    try editor.insert("!");
    try testing.expectEqual(attachments.ByteRange{ .start = 6, .end = 12 }, editor.annotations.items[0].range);

    editor.cursor = 0;
    try editor.insert("🚀 ");
    try testing.expectEqual(attachments.ByteRange{ .start = 11, .end = 17 }, editor.annotations.items[0].range);

    try editor.replaceTextKeepingImages("edited @a.zig and @b.zig");
    try testing.expectEqual(@as(usize, 1), editor.annotations.items.len);
    try testing.expectEqual(attachments.ByteRange{ .start = 7, .end = 13 }, editor.annotations.items[0].range);

    try editor.replaceTextKeepingImages("@a.zig @a.zig");
    try testing.expectEqual(@as(usize, 0), editor.annotations.items.len);

    editor.clear();
    try editor.insert("draft ");
    try editor.replaceCompletionRange(
        .{ .start = 6, .end = 6 },
        "@draft.zig",
        .{
            .range = .{ .start = 6, .end = 16 },
            .provider = try gpa.dupe(u8, "file"),
            .value = try gpa.dupe(u8, "draft.zig"),
            .available = true,
        },
    );
    const returned_text = "@old.zig [paste #1 +11 lines]";
    const returned_items = [_]attachments.PromptAttachment{
        .{ .range = .{ .start = 0, .end = 8 }, .kind = .{ .reference = .{ .provider = "task", .value = "old.zig" } } },
        .{ .range = .{ .start = 9, .end = 29 }, .kind = .{ .paste = "pasted" } },
    };
    try editor.restoreAttachments(returned_text, &returned_items, &providers);
    try testing.expectEqualStrings("task", editor.hasUnavailableAnnotation().?);

    const submitted = try editor.submit(gpa);
    defer submitted.deinit(gpa);
    try testing.expectEqual(@as(usize, 3), submitted.items.len);
    try testing.expectEqual(attachments.ByteRange{ .start = 0, .end = 8 }, submitted.items[0].range.?);
    try testing.expectEqualStrings("task", submitted.items[0].kind.reference.provider);
    try testing.expectEqual(attachments.ByteRange{ .start = 9, .end = 29 }, submitted.items[1].range.?);
    try testing.expectEqualStrings("pasted", submitted.items[1].kind.paste);
    try testing.expectEqual(attachments.ByteRange{ .start = 37, .end = 47 }, submitted.items[2].range.?);
    try testing.expectEqualStrings("file", submitted.items[2].kind.reference.provider);

    editor.cursor = 40;
    editor.delete();
    try testing.expectEqual(@as(usize, 1), editor.annotations.items.len);
}
