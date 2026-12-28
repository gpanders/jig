//! Renders MIME-bundled tool bodies (`[]const content.Part`) into styled
//! `content.Block` values for the TUI.

const std = @import("std");
const Allocator = std.mem.Allocator;

const owned = @import("../../base/owned.zig");
const content = @import("../../protocol/content.zig");
const Block = content.Block;
const Role = content.Role;
const Span = content.Span;
const helpers = @import("../../testing.zig");
const folding = @import("../folds.zig");
const syntax = @import("../text/syntax.zig");

/// Styled `Block` plus optional per-run syntax highlight kinds (empty when unhighlighted).
pub const Rendered = struct {
    block: Block = .{},
    tokens: []const ?syntax.Kind = &.{},
    markdown: bool = false,
    /// The bytes of `block` before the notes that follow a typed part, such
    /// as a command.
    typed_len: usize = 0,
    /// The titles and contents of the parts that show. Empty for a body with
    /// one untitled part.
    sections: []const Section = &.{},

    pub fn deinit(self: Rendered, gpa: Allocator) void {
        self.block.deinit(gpa);
        Section.deinitSections(gpa, self.sections);
        if (self.tokens.len > 0) gpa.free(self.tokens);
    }
};

/// The runs of a block that hold a part's title or its content.
pub const Section = struct {
    kind: Kind,
    /// Identifies the part in its body.
    key: folding.Key,
    /// Index of the part in its body.
    part: u32 = 0,
    /// The number of parts that contain the part.
    depth: u16,
    fold: Fold,
    first_run: u32,
    end_run: u32,
    /// Declarative action buttons attached to this part's header or action strip.
    actions: []const content.Part.Action = &.{},
    /// Declarative single-line text input specification when `kind == .input`.
    input: ?content.PartInput = null,
    /// Tab entries shown in a horizontal tab bar when `kind == .tabs`.
    tabs: []const TabItem = &.{},
    /// Content that replaces this section once the core returns it.
    deferred: ?Deferred = null,

    /// Deferred content of a part.
    pub const Deferred = struct {
        id: []const u8,
        /// The type of the source.
        mime: []const u8,
        file: ?content.File = null,
        image_size: ?content.ImageSize = null,
        /// The text that shows below a picture.
        caption: []const u8 = "",
        /// The ID of the content to show until this content arrives.
        previous: []const u8 = "",
    };

    pub const Kind = enum { title, content, markdown, mermaid, actions, image, input, tabs };
    /// Whether the part folds, and its state.
    pub const Fold = enum { none, collapsed, expanded };

    /// One tab entry in a `.tabs` section.
    pub const TabItem = struct {
        key: folding.Key,
        title: Block,
        active: bool,

        pub fn dupe(self: TabItem, gpa: Allocator) Allocator.Error!TabItem {
            return .{
                .key = self.key,
                .title = try self.title.dupe(gpa),
                .active = self.active,
            };
        }

        pub fn deinit(self: TabItem, gpa: Allocator) void {
            self.title.deinit(gpa);
        }
    };

    /// Frees a slice of sections and any owned payloads inside it.
    pub fn deinitSections(gpa: Allocator, sections: []const Section) void {
        for (sections) |section| section.deinit(gpa);
        if (sections.len > 0) gpa.free(sections);
    }

    fn deinit(self: Section, gpa: Allocator) void {
        if (self.actions.len > 0) owned.deinit(gpa, self.actions);
        if (self.input) |input| input.deinit(gpa);
        if (self.tabs.len > 0) {
            for (self.tabs) |tab| tab.deinit(gpa);
            gpa.free(self.tabs);
        }
        owned.deinit(gpa, self.deferred);
    }

    /// The section's text and styles. Borrows from `block`.
    pub fn blockOf(self: Section, block: Block) Block {
        return .{ .text = block.text, .runs = block.runs[self.first_run..self.end_run] };
    }

    pub fn tokensOf(self: Section, tokens: []const ?syntax.Kind) []const ?syntax.Kind {
        if (tokens.len == 0) return tokens;
        return tokens[self.first_run..self.end_run];
    }
};

/// The user's folding and tab choices for a body, with keys that start from `root`.
pub const Folded = struct {
    folds: *const folding.Folds,
    tabs: ?*const folding.Tabs = null,
    root: folding.Key,
};

const Out = struct {
    spans: std.ArrayList(Span) = .empty,
    tokens: std.ArrayList(?syntax.Kind) = .empty,
    has_tokens: bool = false,

    fn append(self: *Out, arena: Allocator, span: Span, token: ?syntax.Kind) Allocator.Error!void {
        if (span.text.len == 0) return;
        try self.spans.append(arena, span);
        try self.tokens.append(arena, token);
        if (token != null) self.has_tokens = true;
    }

    fn ensureUnusedCapacity(self: *Out, arena: Allocator, count: usize) Allocator.Error!void {
        try self.spans.ensureUnusedCapacity(arena, count);
        try self.tokens.ensureUnusedCapacity(arena, count);
    }

    fn shrink(self: *Out, len: usize) void {
        self.spans.shrinkRetainingCapacity(len);
        self.tokens.shrinkRetainingCapacity(len);
    }
};

/// Reports whether `render` produces at least one displayable span for `body`.
pub fn hasContent(body: content.Body) bool {
    var walk: folding.Walk = .{ .body = body, .folds = null };
    while (walk.next()) |node| {
        const part = node.part;
        if (part.heading() != null or part.actions.len > 0 or part.deferred != null) return true;
        const bundle = part.bundle;
        if (bundle.diff()) |diff_text| {
            if (diff_text.len > 0) return true;
            continue;
        }
        if (bundle.segments()) |seg| {
            for (seg.runs) |run| if (run.len > 0) return true;
            continue;
        }
        for (bundle.entries) |entry| {
            if (std.mem.startsWith(u8, entry.mime, "image/") or
                std.mem.eql(u8, entry.mime, content.mime_html))
                return true;
            const len = switch (entry.value) {
                .text => |value| value.len,
                .segments => |block| block.text.len,
                .json => |raw| raw.len,
            };
            if (len > 0) return true;
        }
    }
    return false;
}

/// Renders `body` into one owned `Rendered` block with every part open. Returns
/// an empty block when `body` has no displayable content.
pub fn render(gpa: Allocator, languages: ?*syntax.Languages, body: content.Body) Allocator.Error!Rendered {
    return renderFolded(gpa, languages, body, null);
}

/// Like `render`, without the parts that `folded` hides.
pub fn renderFolded(
    gpa: Allocator,
    languages: ?*syntax.Languages,
    body: content.Body,
    folded: ?Folded,
) Allocator.Error!Rendered {
    if (body.len == 0) return .{};
    if (body.len == 1 and
        body[0].parts.len == 0 and
        body[0].file == null and
        body[0].heading() == null and
        body[0].actions.len == 0 and
        body[0].deferred == null and
        body[0].bundle.entries.len == 1)
    {
        if (body[0].bundle.markdown()) |md| {
            if (md.len > 0) {
                return .{
                    .block = try .init(gpa, &.{.{ .text = md }}),
                    .markdown = true,
                    .typed_len = md.len,
                };
            }
        }
        if (body[0].bundle.plain()) |plain| {
            if (plain.len == 0) return .{};
            return .{ .block = try .init(gpa, &.{.{ .text = plain }}), .typed_len = plain.len };
        }
    }
    var stack_buf: [4096]u8 = undefined;
    var stack: std.heap.BufferFirstAllocator = .init(&stack_buf, gpa);
    var arena_state: std.heap.ArenaAllocator = .init(stack.allocator());
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var out: Out = .{};
    var wrote_any = false;
    var typed_spans: usize = 0;
    var sections: std.ArrayList(Section) = .empty;
    var walk: folding.Walk = .{
        .body = body,
        .folds = if (folded) |state| state.folds else null,
        .tabs = if (folded) |state| state.tabs else null,
        .root = if (folded) |state| state.root else 0,
    };
    while (walk.next()) |node| {
        if (!node.shown) continue;
        const part = node.part.*;
        const start_len = out.spans.items.len;
        if (wrote_any) try out.append(arena, .{ .text = "\n" }, null);
        const after_sep = out.spans.items.len;
        const shown_title = if (!node.is_tab_child) part.heading() else null;
        if (shown_title) |title| {
            const plain: Role = if (node.foldable) .normal else .muted;
            for (title.runs) |run| {
                var style = run.style;
                if (style.role == .normal) style.role = plain;
                try out.append(arena, .{ .text = title.slice(run), .style = style }, null);
            }
            if (title.runs.len == 0) try out.append(arena, .{ .text = title.text, .style = .{ .role = plain } }, null);
            try sections.append(arena, .{
                .kind = .title,
                .key = node.key,
                .part = @intCast(node.index),
                .depth = node.depth,
                .fold = if (!node.foldable) .none else if (node.open) .expanded else .collapsed,
                .first_run = @intCast(after_sep),
                .end_run = @intCast(out.spans.items.len),
                .actions = part.actions,
            });
        } else if (part.actions.len > 0) {
            try sections.append(arena, .{
                .kind = .actions,
                .key = node.key,
                .part = @intCast(node.index),
                .depth = node.depth,
                .fold = .none,
                .first_run = 0,
                .end_run = 0,
                .actions = part.actions,
            });
        }
        if (node.open) {
            try renderOpenPart(arena, languages, &out, &sections, part, node, after_sep);
            if (node.active_tab) |active_key| {
                const tab_items = try arena.alloc(Section.TabItem, part.parts.len);
                for (part.parts, 0..) |child, pos| {
                    const child_key = folding.keyOf(node.key, child.id, @intCast(pos));
                    tab_items[pos] = .{
                        .key = child_key,
                        .title = child.heading() orelse .{},
                        .active = child_key == active_key,
                    };
                }
                try sections.append(arena, .{
                    .kind = .tabs,
                    .key = node.key,
                    .part = @intCast(node.index),
                    .depth = node.depth + @intFromBool(node.foldable),
                    .fold = .none,
                    .first_run = 0,
                    .end_run = 0,
                    .tabs = tab_items,
                });
            }
        }
        if (out.spans.items.len == after_sep) {
            out.shrink(start_len);
        } else {
            wrote_any = true;
            if (part.bundle.segments() == null) typed_spans = out.spans.items.len;
        }
    }
    if (out.spans.items.len == 0 and sections.items.len == 0) return .{};
    const block: Block = try .init(gpa, out.spans.items);
    errdefer block.deinit(gpa);
    var typed_len: usize = 0;
    for (out.spans.items[0..typed_spans]) |span| typed_len += span.text.len;
    if (typed_len == 0) typed_len = block.text.len;
    std.debug.assert(block.runs.len == out.tokens.items.len);
    const single = sections.items.len == 1 and
        (sections.items[0].kind == .content or sections.items[0].kind == .image) and
        sections.items[0].deferred == null;
    const owned_sections: []const Section = if (single) &.{} else blk: {
        const copy = try gpa.alloc(Section, sections.items.len);
        var built: usize = 0;
        errdefer {
            for (copy[0..built]) |section| section.deinit(gpa);
            gpa.free(copy);
        }
        for (sections.items, 0..) |section, i| {
            copy[i] = section;
            copy[i].actions = &.{};
            copy[i].input = null;
            copy[i].tabs = &.{};
            copy[i].deferred = try owned.dupe(gpa, section.deferred);
            errdefer owned.deinit(gpa, copy[i].deferred);
            if (section.actions.len > 0) {
                copy[i].actions = try owned.dupe(gpa, section.actions);
            }
            errdefer if (copy[i].actions.len > 0) owned.deinit(gpa, copy[i].actions);
            if (section.input) |input| {
                copy[i].input = try input.dupe(gpa);
            }
            errdefer if (copy[i].input) |input| input.deinit(gpa);
            if (section.tabs.len > 0) {
                const dup_tabs = try gpa.alloc(Section.TabItem, section.tabs.len);
                var tabs_built: usize = 0;
                errdefer {
                    for (dup_tabs[0..tabs_built]) |tab| tab.deinit(gpa);
                    gpa.free(dup_tabs);
                }
                for (section.tabs, 0..) |tab, j| {
                    dup_tabs[j] = try tab.dupe(gpa);
                    tabs_built = j + 1;
                }
                copy[i].tabs = dup_tabs;
            }
            built = i + 1;
        }
        break :blk copy;
    };
    errdefer Section.deinitSections(gpa, owned_sections);
    if (!out.has_tokens) return .{ .block = block, .typed_len = typed_len, .sections = owned_sections };
    const tokens = try gpa.dupe(?syntax.Kind, out.tokens.items);
    return .{ .block = block, .tokens = tokens, .typed_len = typed_len, .sections = owned_sections };
}

fn renderOpenPart(
    arena: Allocator,
    languages: ?*syntax.Languages,
    out: *Out,
    sections: *std.ArrayList(Section),
    part: content.Part,
    node: folding.Node,
    after_sep: usize,
) Allocator.Error!void {
    const part_input: ?content.PartInput = if (part.file == null and
        part.bundle.diff() == null and
        part.bundle.segments() == null)
        if (part.bundle.input()) |raw| parsePartInput(arena, raw) else null
    else
        null;
    if (part_input) |input| {
        try sections.append(arena, .{
            .kind = .input,
            .key = node.key,
            .part = @intCast(node.index),
            .depth = node.depth + @intFromBool(node.foldable),
            .fold = .none,
            .first_run = 0,
            .end_run = 0,
            .input = input,
        });
        return;
    }
    const deferred: ?Section.Deferred = if (part.deferred) |source| .{
        .id = source.id,
        .mime = source.mime,
        .image_size = source.image_size,
        .file = part.file,
        .caption = if (part.bundle.plain()) |text| if (source.isPlaceholder(text)) "" else text else "",
    } else null;
    const before = out.spans.items.len;
    if (before > after_sep) try out.append(arena, .{ .text = "\n" }, null);
    const content_start = out.spans.items.len;
    const markdown = if (part.file == null) part.bundle.markdown() else null;
    const mermaid = if (part.file == null and markdown == null) part.bundle.mermaid() else null;
    if (markdown) |text| {
        try out.append(arena, .{ .text = text }, null);
    } else if (mermaid) |text| {
        try out.append(arena, .{ .text = text }, null);
    } else {
        try renderPart(arena, languages, out, part);
    }
    if (out.spans.items.len == content_start) {
        out.shrink(before);
        if (part.bundle.get("image/png") != null or deferred != null) {
            try sections.append(arena, .{
                .kind = .image,
                .key = node.key,
                .part = @intCast(node.index),
                .depth = node.depth + @intFromBool(node.foldable),
                .fold = .none,
                .first_run = 0,
                .end_run = 0,
                .deferred = deferred,
            });
        }
    } else {
        const kind: Section.Kind = if (markdown != null)
            .markdown
        else if (mermaid != null)
            .mermaid
        else
            .content;
        try sections.append(arena, .{
            .kind = kind,
            .key = node.key,
            .part = @intCast(node.index),
            .depth = node.depth + @intFromBool(node.foldable),
            .fold = .none,
            .first_run = @intCast(content_start),
            .end_run = @intCast(out.spans.items.len),
            .deferred = deferred,
        });
    }
}

fn parsePartInput(arena: Allocator, raw: []const u8) ?content.PartInput {
    const parsed = std.json.parseFromSlice(std.json.Value, arena, raw, .{}) catch return null;
    if (parsed.value != .object) return null;
    const obj = parsed.value.object;
    const action_val = obj.get("action") orelse return null;
    if (action_val != .string) return null;
    const action = std.mem.trim(u8, action_val.string, &std.ascii.whitespace);
    if (action.len == 0) return null;

    var spec: content.PartInput = .{ .action = action };
    if (obj.get("placeholder")) |v| if (v == .string and v.string.len > 0) {
        spec.placeholder = v.string;
    };
    if (obj.get("label")) |v| if (v == .string and v.string.len > 0) {
        spec.label = v.string;
    };
    if (obj.get("icon")) |v| if (v == .string and v.string.len > 0) {
        spec.icon = v.string;
    };
    if (obj.get("value")) |v| if (v == .string) {
        spec.value = v.string;
    };
    if (obj.get("field")) |v| if (v == .string) {
        const trimmed = std.mem.trim(u8, v.string, &std.ascii.whitespace);
        if (trimmed.len > 0) spec.field = trimmed;
    };
    if (obj.get("args")) |v| if (v == .object) {
        const text = std.json.Stringify.valueAlloc(arena, v, .{}) catch return null;
        spec.args = .{ .text = text };
    };
    return spec;
}

/// The titles and unrendered text of `body`, for a copy.
pub fn sourceText(arena: Allocator, body: content.Body) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var walk: folding.Walk = .{ .body = body, .folds = null };
    while (walk.next()) |node| {
        const part = node.part;
        const bundle = part.bundle;
        const text = bundle.diff() orelse bundle.markdown() orelse bundle.plain() orelse
            if (bundle.entries.len > 0) try content.toPlain(arena, bundle.entries[0]) else "";
        const title = if (part.heading()) |heading| heading.text else "";
        for ([_][]const u8{ title, std.mem.trimEnd(u8, text, "\n") }) |piece| {
            if (piece.len == 0) continue;
            if (out.items.len > 0) try out.append(arena, '\n');
            try out.appendSlice(arena, piece);
        }
    }
    return out.items;
}

fn renderPart(
    arena: Allocator,
    languages: ?*syntax.Languages,
    out: *Out,
    part: content.Part,
) Allocator.Error!void {
    const bundle = part.bundle;
    const file: content.File = part.file orelse .{ .path = "" };
    if (bundle.diff()) |diff_text| return renderDiff(arena, languages, out, diff_text, part.file);
    if (bundle.segments()) |seg| return appendBlock(arena, out, seg);
    for (bundle.entries) |entry| {
        if (entry.value != .text) continue;
        if (std.mem.eql(u8, entry.mime, content.mime_plain)) continue;
        if (std.mem.startsWith(u8, entry.mime, "image/")) continue;
        if (syntax.resolve(entry.mime)) |lang| {
            return renderCode(arena, languages, out, .{
                .language = lang,
                .start = file.start,
                .highlights = file.highlights,
                .text = entry.value.text,
            });
        }
    }
    if (part.file != null) {
        if (bundle.plain()) |text| {
            return renderCode(arena, languages, out, .{
                .language = try content.languageHint(arena, file.path),
                .start = file.start,
                .highlights = file.highlights,
                .text = text,
            });
        }
    }
    if (bundle.plain()) |plain_text| {
        if (plain_text.len > 0) try out.append(arena, .{ .text = plain_text }, null);
        return;
    }
    if (bundle.get("image/png") != null) return;
    if (bundle.entries.len == 0) return;
    const text = try content.toPlain(arena, bundle.entries[0]);
    if (text.len > 0) try out.append(arena, .{ .text = text }, null);
}

fn appendBlock(arena: Allocator, out: *Out, block: Block) Allocator.Error!void {
    for (block.runs) |run| {
        try out.append(arena, .{ .text = block.slice(run), .style = run.style }, null);
    }
}

/// Source text to show with optional line numbers and highlighted lines.
const Code = struct {
    language: []const u8 = "",
    start: ?u32 = null,
    highlights: []const content.File.Highlight = &.{},
    text: []const u8,
};

fn renderCode(
    arena: Allocator,
    languages: ?*syntax.Languages,
    out: *Out,
    code: Code,
) Allocator.Error!void {
    const lines = try codeLines(arena, code);
    if (lines.len == 0) return;
    const has_numbers = code.start != null;
    const width = if (code.start) |start| std.fmt.count("{d}", .{start +| @as(u32, @intCast(lines.len - 1))}) else 0;

    const bash_prompt = !has_numbers and std.mem.eql(u8, code.language, "bash");
    const ranges = try highlightLines(arena, languages, code.language, lines, null);
    try out.ensureUnusedCapacity(arena, lines.len * 3 + ranges.len * 2 + code.highlights.len * 4);
    const prefix_width = width + 2;
    const num_buf: []u8 = if (has_numbers) try arena.alloc(u8, lines.len * prefix_width) else &.{};
    var range_idx: usize = 0;
    var line_start: usize = 0;

    for (lines, 0..) |line, idx| {
        if (idx > 0) {
            try out.append(arena, .{ .text = "\n" }, null);
            line_start += 1;
        }
        const highlighted = isLineHighlighted(code.highlights, line.number);
        if (has_numbers) {
            const slot = num_buf[idx * prefix_width ..][0..prefix_width];
            @memset(slot, ' ');
            if (line.number) |n| formatRightAligned(slot[0..width], n);
            if (highlighted) {
                try out.append(arena, .{
                    .text = slot[0..width],
                    .style = .{ .role = .accent, .bold = true, .prefix = true },
                }, null);
                try out.append(arena, .{
                    .text = "\u{2503} ",
                    .style = .{ .role = .accent, .prefix = true },
                }, null);
            } else {
                try out.append(arena, .{ .text = slot, .style = .{ .role = .muted, .prefix = true } }, null);
            }
        } else if (highlighted) {
            try out.append(arena, .{ .text = "\u{2503} ", .style = .{ .role = .accent, .prefix = true } }, null);
        } else if (bash_prompt) {
            try out.append(arena, .{
                .text = if (idx == 0) "$ " else "  ",
                .style = .{ .role = .muted, .prefix = true },
            }, null);
        }
        const line_end = line_start + line.text.len;
        try appendHighlightedLine(arena, out, line.text, line_start, line_end, ranges, &range_idx, 0, 0);
        try appendHighlightNotes(arena, out, code.highlights, line.number, if (has_numbers) prefix_width else 2);
        line_start = line_end;
    }
}

fn isLineHighlighted(highlights: []const content.File.Highlight, line_number: ?u32) bool {
    const n = line_number orelse return false;
    for (highlights) |h| {
        const end = h.end orelse h.start;
        if (n >= h.start and n <= end) return true;
    }
    return false;
}

fn appendHighlightNotes(
    arena: Allocator,
    out: *Out,
    highlights: []const content.File.Highlight,
    line_number: ?u32,
    indent: usize,
) Allocator.Error!void {
    const n = line_number orelse return;
    const pad = try arena.alloc(u8, indent);
    @memset(pad, ' ');
    for (highlights) |h| {
        const end = h.end orelse h.start;
        if (end != n) continue;
        const note = h.note orelse continue;
        if (note.len == 0) continue;
        try out.append(arena, .{ .text = "\n" }, null);
        try out.append(arena, .{ .text = pad, .style = .{ .prefix = true } }, null);
        try out.append(arena, .{ .text = "\u{21b3} ", .style = .{ .role = .accent, .prefix = true } }, null);
        try out.append(arena, .{ .text = note, .style = .{ .role = .accent, .italic = true } }, null);
    }
}

fn formatRightAligned(dst: []u8, number: u32) void {
    std.debug.assert(dst.len > 0);
    var n = number;
    var at = dst.len;
    while (true) {
        at -= 1;
        dst[at] = '0' + @as(u8, @intCast(n % 10));
        n /= 10;
        if (n == 0) break;
    }
}

/// One line of code, with its number and its change in a diff.
const Line = struct {
    number: ?u32 = null,
    text: []const u8,
    change: ?Change = null,

    const Change = enum { added, removed };
};

/// Splits `code.text` into lines. A final newline ends the last line.
fn codeLines(arena: Allocator, code: Code) Allocator.Error![]const Line {
    if (code.text.len == 0) return &.{};
    const trimmed = std.mem.cutSuffix(u8, code.text, "\n") orelse code.text;
    const count = std.mem.count(u8, trimmed, "\n") + 1;
    var lines: std.ArrayList(Line) = try .initCapacity(arena, count);
    var it = std.mem.splitScalar(u8, trimmed, '\n');
    var number = code.start;
    while (it.next()) |text| {
        lines.appendAssumeCapacity(.{ .number = number, .text = text });
        if (number) |n| number = n +| 1;
    }
    return lines.items;
}

fn highlightLines(
    arena: Allocator,
    languages: ?*syntax.Languages,
    language: []const u8,
    lines: []const Line,
    skip: ?Line.Change,
) Allocator.Error![]const syntax.Range {
    const langs = languages orelse return &.{};
    if (language.len == 0) return &.{};

    var total: usize = 0;
    var count: usize = 0;
    for (lines) |line| {
        if (skip != null and line.change == skip) continue;
        if (count > 0) total += 1;
        total += line.text.len;
        count += 1;
    }
    if (total == 0) return &.{};

    const joined = try arena.alloc(u8, total);
    var pos: usize = 0;
    var written: usize = 0;
    for (lines) |line| {
        if (skip != null and line.change == skip) continue;
        if (written > 0) {
            joined[pos] = '\n';
            pos += 1;
        }
        @memcpy(joined[pos .. pos + line.text.len], line.text);
        pos += line.text.len;
        written += 1;
    }
    return langs.highlight(arena, language, joined) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.InvalidQuery, error.ParserLanguage => return &.{},
    };
}

fn renderCodeDiff(
    arena: Allocator,
    languages: ?*syntax.Languages,
    out: *Out,
    language: []const u8,
    lines: []const Line,
    has_numbers: bool,
    width: usize,
) Allocator.Error!void {
    const raw = try arena.alloc([]const u8, lines.len);
    for (lines, raw) |line, *dst| {
        const sign: u8 = if (line.change) |ch| switch (ch) {
            .added => '+',
            .removed => '-',
        } else ' ';
        dst.* = try arena.print("{c}{s}", .{ sign, line.text });
    }
    const partners = try partnersOf(arena, raw);
    const old_ranges = try highlightLines(arena, languages, language, lines, .added);
    const new_ranges = try highlightLines(arena, languages, language, lines, .removed);
    const highlighted = old_ranges.len > 0 or new_ranges.len > 0;

    var old_pos: usize = 0;
    var old_seen: usize = 0;
    var old_ridx: usize = 0;
    var new_pos: usize = 0;
    var new_seen: usize = 0;
    var new_ridx: usize = 0;

    for (lines, partners, 0..) |line, partner, idx| {
        if (idx > 0) try out.append(arena, .{ .text = "\n" }, null);
        const role: Role, const sign: u8 = if (line.change) |ch| switch (ch) {
            .added => .{ .added, '+' },
            .removed => .{ .removed, '-' },
        } else .{ .normal, ' ' };
        if (has_numbers) {
            const num = if (line.number) |n|
                try arena.print("{d: >[1]} ", .{ n, width })
            else
                try spaces(arena, width + 1);
            try out.append(arena, .{ .text = num, .style = .{ .role = .muted, .prefix = true } }, null);
        }
        try out.append(arena, .{
            .text = try arena.print("{c} ", .{sign}),
            .style = .{ .role = role, .prefix = true },
        }, null);

        var old_start: usize = 0;
        var new_start: usize = 0;
        if (line.change != .added) {
            if (old_seen > 0) old_pos += 1;
            old_start = old_pos;
            old_pos += line.text.len;
            old_seen += 1;
        }
        if (line.change != .removed) {
            if (new_seen > 0) new_pos += 1;
            new_start = new_pos;
            new_pos += line.text.len;
            new_seen += 1;
        }

        const other = if (partner) |at| lines[at].text else "";
        if (!highlighted) {
            try appendDiffText(arena, out, line.text, other, partner != null, role);
            continue;
        }
        const same = if (partner != null) shared(line.text, other) else .{ 0, 0 };
        const bold_start = same[0];
        const bold_end = if (same[0] + same[1] > 0) line.text.len - same[1] else 0;
        const side_start = if (line.change == .removed) old_start else new_start;
        const side_ranges = if (line.change == .removed) old_ranges else new_ranges;
        const side_ridx = if (line.change == .removed) &old_ridx else &new_ridx;
        try appendHighlightedLine(
            arena,
            out,
            line.text,
            side_start,
            side_start + line.text.len,
            side_ranges,
            side_ridx,
            bold_start,
            bold_end,
        );
    }
}

fn appendHighlightedLine(
    arena: Allocator,
    out: *Out,
    text: []const u8,
    line_start: usize,
    line_end: usize,
    ranges: []const syntax.Range,
    range_idx: *usize,
    bold_start: usize,
    bold_end: usize,
) Allocator.Error!void {
    if (text.len == 0) return;
    while (range_idx.* < ranges.len and ranges[range_idx.*].end <= line_start) {
        range_idx.* += 1;
    }
    var cursor = line_start;
    while (range_idx.* < ranges.len and ranges[range_idx.*].start < line_end) {
        const r = ranges[range_idx.*];
        const seg_start = @max(r.start, cursor);
        const seg_end = @min(r.end, line_end);
        if (seg_start > cursor) {
            try emitBoldSplit(
                arena,
                out,
                text,
                cursor - line_start,
                seg_start - line_start,
                null,
                bold_start,
                bold_end,
            );
        }
        if (seg_end > seg_start) {
            try emitBoldSplit(
                arena,
                out,
                text,
                seg_start - line_start,
                seg_end - line_start,
                r.kind,
                bold_start,
                bold_end,
            );
            cursor = seg_end;
        }
        if (r.end <= line_end) {
            range_idx.* += 1;
        } else {
            break;
        }
    }
    if (cursor < line_end) {
        try emitBoldSplit(arena, out, text, cursor - line_start, text.len, null, bold_start, bold_end);
    }
}

fn emitBoldSplit(
    arena: Allocator,
    out: *Out,
    text: []const u8,
    start: usize,
    end: usize,
    token: ?syntax.Kind,
    bold_start: usize,
    bold_end: usize,
) Allocator.Error!void {
    if (start >= end) return;
    if (bold_end <= bold_start or end <= bold_start or start >= bold_end) {
        try out.append(arena, .{ .text = text[start..end] }, token);
        return;
    }
    const b0 = @max(start, bold_start);
    const b1 = @min(end, bold_end);
    if (b0 > start) try out.append(arena, .{ .text = text[start..b0] }, token);
    if (b1 > b0) try out.append(arena, .{ .text = text[b0..b1], .style = .{ .bold = true } }, token);
    if (end > b1) try out.append(arena, .{ .text = text[b1..end] }, token);
}

const DiffHunk = struct {
    header: []const u8,
    path: []const u8,
    range: HunkRange,
    lines: []const Line,
};

fn renderDiff(
    arena: Allocator,
    languages: ?*syntax.Languages,
    out: *Out,
    diff_text: []const u8,
    file: ?content.File,
) Allocator.Error!void {
    const hunks = try parseDiffHunks(arena, diff_text);
    if (hunks.len == 0) {
        if (diff_text.len > 0) try out.append(arena, .{ .text = diff_text }, null);
        return;
    }
    var last_line: usize = 0;
    var several_files = false;
    for (hunks) |hunk| {
        const range = hunk.range;
        last_line = @max(last_line, range.old_start + range.old_lines -| 1, range.new_start + range.new_lines -| 1);
        if (!std.mem.eql(u8, hunk.path, hunks[0].path)) several_files = true;
    }
    const width = std.fmt.count("{d}", .{last_line});
    for (hunks, 0..) |hunk, index| {
        if (index > 0) try out.append(arena, .{ .text = "\n\n" }, null);
        const new_file = index == 0 or !std.mem.eql(u8, hunk.path, hunks[index - 1].path);
        if (several_files and new_file) {
            try out.append(arena, .{ .text = hunk.path, .style = .{ .role = .muted } }, null);
            try out.append(arena, .{ .text = "\n" }, null);
        }
        try out.append(arena, .{ .text = hunk.header, .style = .{ .role = .muted } }, null);
        if (hunk.lines.len == 0) continue;
        try out.append(arena, .{ .text = "\n" }, null);
        const path = if (hunk.path.len > 0) hunk.path else if (file) |f| f.path else "";
        const language = if (path.len > 0) try content.languageHint(arena, path) else "";
        try renderCodeDiff(arena, languages, out, language, hunk.lines, true, width);
    }
}

fn appendDiffText(
    arena: Allocator,
    out: *Out,
    text: []const u8,
    other: []const u8,
    paired: bool,
    role: Role,
) Allocator.Error!void {
    const same = if (paired) shared(text, other) else .{ 0, 0 };
    if (same[0] + same[1] == 0) {
        try out.append(arena, .{ .text = text, .style = .{ .role = role } }, null);
        return;
    }
    const parts = [_]Span{
        .{ .text = text[0..same[0]], .style = .{ .role = role } },
        .{ .text = text[same[0] .. text.len - same[1]], .style = .{ .role = role, .bold = true } },
        .{ .text = text[text.len - same[1] ..], .style = .{ .role = role } },
    };
    for (parts) |part| if (part.text.len > 0) try out.append(arena, part, null);
}

/// Splits a unified diff into hunks. Each hunk ends after the line counts
/// of its header, so a removed line that starts with "--" stays in it.
fn parseDiffHunks(arena: Allocator, diff_text: []const u8) Allocator.Error![]const DiffHunk {
    var hunks: std.ArrayList(DiffHunk) = .empty;
    var lines: std.ArrayList(Line) = .empty;
    var header: ?[]const u8 = null;
    var range: HunkRange = undefined;
    var path: []const u8 = "";
    var old_path: []const u8 = "";
    var hunk_path: []const u8 = "";
    var old_left: usize = 0;
    var new_left: usize = 0;
    var old_number: u32 = 0;
    var new_number: u32 = 0;

    var it = std.mem.splitScalar(u8, diff_text, '\n');
    while (it.next()) |raw_line| {
        const line = std.mem.trimEnd(u8, raw_line, "\r");
        if (old_left == 0 and new_left == 0) {
            if (parseHunkHeader(line)) |parsed| {
                if (header) |h| try hunks.append(arena, .{
                    .header = h,
                    .path = hunk_path,
                    .range = range,
                    .lines = try lines.toOwnedSlice(arena),
                });
                header = line;
                range = parsed;
                hunk_path = path;
                old_left = parsed.old_lines;
                new_left = parsed.new_lines;
                old_number = std.math.lossyCast(u32, parsed.old_start);
                new_number = std.math.lossyCast(u32, parsed.new_start);
                continue;
            }
            if (std.mem.cutPrefix(u8, line, "--- ")) |rest| {
                old_path = diffPath(rest, "a/");
                continue;
            }
            if (std.mem.cutPrefix(u8, line, "+++ ")) |rest| {
                const new_path = diffPath(rest, "b/");
                path = if (std.mem.eql(u8, new_path, "/dev/null")) old_path else new_path;
                continue;
            }
            if (header == null or line.len == 0) continue;
            if (line[0] != ' ' and line[0] != '+' and line[0] != '-') continue;
        }
        if (line.len > 0 and line[0] == '\\') continue;
        const kind: u8 = if (line.len > 0) line[0] else ' ';
        const change: ?Line.Change, const number: u32 = switch (kind) {
            '-' => .{ .removed, old_number },
            '+' => .{ .added, new_number },
            else => .{ null, new_number },
        };
        if (kind != '+') {
            old_number +|= 1;
            old_left -|= 1;
        }
        if (kind != '-') {
            new_number +|= 1;
            new_left -|= 1;
        }
        try lines.append(arena, .{ .number = number, .text = if (line.len > 0) line[1..] else line, .change = change });
    }
    if (header) |h| try hunks.append(arena, .{
        .header = h,
        .path = hunk_path,
        .range = range,
        .lines = lines.items,
    });
    return hunks.items;
}

/// A path from a `---` or `+++` line without its timestamp or `prefix`.
fn diffPath(rest: []const u8, prefix: []const u8) []const u8 {
    const name = if (std.mem.findScalar(u8, rest, '\t')) |tab| rest[0..tab] else rest;
    return std.mem.cutPrefix(u8, name, prefix) orelse name;
}

const HunkRange = struct { old_start: usize, old_lines: usize, new_start: usize, new_lines: usize };

fn parseHunkHeader(line: []const u8) ?HunkRange {
    const rest = std.mem.cutPrefix(u8, line, "@@ -") orelse return null;
    const plus_idx = std.mem.find(u8, rest, " +") orelse return null;
    const old_part = rest[0..plus_idx];
    const after_plus = rest[plus_idx + 2 ..];
    const end_idx = std.mem.find(u8, after_plus, " @@") orelse return null;
    const new_part = after_plus[0..end_idx];
    const old_s, const old_l = parseRangePair(old_part) orelse return null;
    const new_s, const new_l = parseRangePair(new_part) orelse return null;
    return .{ .old_start = old_s, .old_lines = old_l, .new_start = new_s, .new_lines = new_l };
}

fn parseRangePair(part: []const u8) ?struct { usize, usize } {
    if (std.mem.findScalar(u8, part, ',')) |comma| {
        const start = std.fmt.parseInt(usize, part[0..comma], 10) catch return null;
        const count = std.fmt.parseInt(usize, part[comma + 1 ..], 10) catch return null;
        return .{ start, count };
    }
    const start = std.fmt.parseInt(usize, part, 10) catch return null;
    return .{ start, 1 };
}

fn spaces(arena: Allocator, count: usize) Allocator.Error![]const u8 {
    const buf = try arena.alloc(u8, count);
    @memset(buf, ' ');
    return buf;
}

/// For each line, the line it pairs with: in a run of removed lines that
/// the same count of added lines follows, each removed line and the added
/// line at its place.
fn partnersOf(arena: Allocator, lines: []const []const u8) Allocator.Error![]const ?usize {
    const out = try arena.alloc(?usize, lines.len);
    @memset(out, null);
    var at: usize = 0;
    while (at < lines.len) {
        const removed = signRun(lines, at, '-');
        const added = signRun(lines, at + removed, '+');
        if (removed > 0 and removed == added) {
            for (0..removed) |offset| {
                out[at + offset] = at + removed + offset;
                out[at + removed + offset] = at + offset;
            }
        }
        at += @max(removed + added, 1);
    }
    return out;
}

fn signRun(lines: []const []const u8, start: usize, sign: u8) usize {
    var end = start;
    while (end < lines.len and lines[end].len > 0 and lines[end][0] == sign) end += 1;
    return end - start;
}

/// How many bytes `a` and `b` share at their start and at their end, at
/// whole characters, without overlap.
fn shared(a: []const u8, b: []const u8) [2]usize {
    const shortest = @min(a.len, b.len);
    var start: usize = 0;
    while (start < shortest and a[start] == b[start]) start += 1;
    while (start > 0 and start < a.len and isContinuation(a[start])) start -= 1;
    var end: usize = 0;
    while (end < shortest - start and a[a.len - 1 - end] == b[b.len - 1 - end]) end += 1;
    while (end > 0 and isContinuation(a[a.len - end])) end -= 1;
    return .{ start, end };
}

fn isContinuation(byte: u8) bool {
    return byte & 0xc0 == 0x80;
}

const testing = std.testing;

test "body.render mutes a title unless the part folds" {
    const span: content.Style = .{ .role = .added };
    const title: Block = .{
        .text = "a +1",
        .runs = &.{ .{ .start = 0, .len = 2 }, .{ .start = 2, .len = 2, .style = span } },
    };
    const bundle: content.Bundle = .{ .entries = &.{.{ .mime = content.mime_plain, .value = .{ .text = "x" } }} };
    for ([_]?content.Part.Fold{ null, .expanded }, [_]Role{ .muted, .normal }) |fold, role| {
        const rendered = try render(testing.allocator, null, &.{.{ .title = title, .fold = fold, .bundle = bundle }});
        defer rendered.deinit(testing.allocator);
        try testing.expectEqual(role, rendered.block.runs[0].style.role);
        try testing.expectEqual(Role.added, rendered.block.runs[1].style.role);
    }
}

test "body.render formats code lines with right-aligned muted prefixes and trailing note" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const parts = [_]content.Part{
        try content.filePart(arena, .{ .path = "/r/f.txt", .start = 9 }, "i\nj\nk\n"),
        (try content.segmentsPart(arena, try content.role(arena, "[continue with offset=12]", .muted))).?,
    };
    const rendered = try render(testing.allocator, null, &parts);
    defer rendered.deinit(testing.allocator);
    const block = rendered.block;

    try testing.expectEqualStrings(" 9  i\n10  j\n11  k\n[continue with offset=12]", block.text);
    try testing.expectEqual(Role.muted, block.runs[0].style.role);
    try testing.expect(block.runs[0].style.prefix);
    try testing.expectEqualStrings(" 9  ", block.slice(block.runs[0]));
    try testing.expectEqual(Role.muted, block.runs[block.runs.len - 1].style.role);
    try testing.expectEqual(@as(usize, 0), rendered.tokens.len);
}

test "body.render shows an image part as its text" {
    var languages: syntax.Languages = try .init(testing.allocator, testing.io, &.{helpers.grammars_dir});
    defer languages.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const part = try content.imagePart(arena_state.allocator(), "image/png", "iVBORw0KGgo=", "shot.png");
    const rendered = try render(testing.allocator, &languages, &.{part});
    defer rendered.deinit(testing.allocator);
    try testing.expectEqualStrings("shot.png", rendered.block.text);
}

test "body.render highlights lua code parts and keeps line-number prefixes uncolored" {
    var languages: syntax.Languages = try .init(testing.allocator, testing.io, &.{helpers.grammars_dir});
    defer languages.deinit();

    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const source = "local x = \"hi\" -- note\nreturn x";
    const parts = [_]content.Part{
        try content.filePart(arena, .{ .path = "/r/init.lua", .start = 1 }, source),
    };
    const rendered = try render(testing.allocator, &languages, &parts);
    defer rendered.deinit(testing.allocator);

    try testing.expectEqualStrings("1  local x = \"hi\" -- note\n2  return x", rendered.block.text);
    try testing.expectEqual(rendered.block.runs.len, rendered.tokens.len);
    try testing.expect(rendered.block.runs[0].style.prefix);
    try testing.expectEqual(null, rendered.tokens[0]);

    var saw_keyword = false;
    var saw_string = false;
    var saw_comment = false;
    for (rendered.block.runs, rendered.tokens) |run, token| {
        const text = rendered.block.slice(run);
        if (std.mem.eql(u8, text, "local") and token == .keyword) saw_keyword = true;
        if (std.mem.eql(u8, text, "\"hi\"") and token == .string) saw_string = true;
        if (std.mem.eql(u8, text, "-- note") and token == .comment) saw_comment = true;
    }
    try testing.expect(saw_keyword);
    try testing.expect(saw_string);
    try testing.expect(saw_comment);
}

test "body.render hides a single file's diff headers and highlights lines in the file's language" {
    var languages: syntax.Languages = try .init(testing.allocator, testing.io, &.{helpers.grammars_dir});
    defer languages.deinit();

    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var part = try content.diffPart(
        arena,
        "--- /r/a.lua\n+++ /r/a.lua\n@@ -1,3 +1,3 @@\n local s = [[hello\n-old line]]\n+new line]]\n" ++
            "--- x = 1\n+local y = 2\n",
    );
    part.file = .{ .path = "/r/a.lua" };
    const rendered = try render(testing.allocator, &languages, &.{part});
    defer rendered.deinit(testing.allocator);
    try testing.expectEqualStrings(
        "@@ -1,3 +1,3 @@\n1   local s = [[hello\n2 - old line]]\n2 + new line]]\n3 - -- x = 1\n3 + local y = 2",
        rendered.block.text,
    );

    var saw_removed_sign = false;
    var saw_added_sign = false;
    var saw_context_str = false;
    var saw_added_str = false;
    var saw_removed_local = false;
    for (rendered.block.runs, rendered.tokens) |run, token| {
        const text = rendered.block.slice(run);
        if (std.mem.eql(u8, text, "- ") and run.style.prefix and run.style.role == .removed and token == null) {
            saw_removed_sign = true;
        }
        if (std.mem.eql(u8, text, "+ ") and run.style.prefix and run.style.role == .added and token == null) {
            saw_added_sign = true;
        }
        if (std.mem.eql(u8, text, "[[hello") and token == .string) saw_context_str = true;
        if (std.mem.find(u8, text, "new") != null and token == .string) saw_added_str = true;
        if (std.mem.eql(u8, text, "-- x = 1") and token == .comment) saw_removed_local = true;
    }
    try testing.expect(saw_removed_sign);
    try testing.expect(saw_added_sign);
    try testing.expect(saw_context_str);
    try testing.expect(saw_added_str);
    try testing.expect(saw_removed_local);
}

test "body.render prefixes unnumbered bash code part with $ and highlights bash tokens" {
    var languages: syntax.Languages = try .init(testing.allocator, testing.io, &.{helpers.grammars_dir});
    defer languages.deinit();

    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const parts = [_]content.Part{
        try content.textPart(arena, "text/x-shellscript", "if true; then echo \"hi\"; fi"),
    };
    const rendered = try render(testing.allocator, &languages, &parts);
    defer rendered.deinit(testing.allocator);

    try testing.expectEqualStrings("$ ", rendered.block.slice(rendered.block.runs[0]));
    try testing.expect(rendered.block.runs[0].style.prefix);
    try testing.expectEqual(null, rendered.tokens[0]);
    var saw_if = false;
    var saw_str = false;
    for (rendered.block.runs, rendered.tokens) |run, token| {
        const text = rendered.block.slice(run);
        if (std.mem.eql(u8, text, "if") and token == .keyword) saw_if = true;
        if (std.mem.eql(u8, text, "\"hi\"") and token == .string) saw_str = true;
    }
    try testing.expect(saw_if);
    try testing.expect(saw_str);
}

test "body.render highlights markdown read preserving text and coloring headings" {
    var languages: syntax.Languages = try .init(testing.allocator, testing.io, &.{helpers.grammars_dir});
    defer languages.deinit();

    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const parts = [_]content.Part{
        try content.filePart(arena, .{ .path = "/r/README.md", .start = 1 }, "# Hello\n\nUse `zig`."),
    };
    const rendered = try render(testing.allocator, &languages, &parts);
    defer rendered.deinit(testing.allocator);

    var saw_heading = false;
    var saw_code = false;
    for (rendered.block.runs, rendered.tokens) |run, token| {
        const text = rendered.block.slice(run);
        if (std.mem.eql(u8, text, "# Hello") and token == .keyword) saw_heading = true;
        if (std.mem.eql(u8, text, "`zig`") and token == .string) saw_code = true;
    }
    try testing.expect(saw_heading);
    try testing.expect(saw_code);
}

test "body.render formats text/x-diff with aligned numbers, signs, and intra-line bold" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const diff =
        \\@@ -9,2 +9,2 @@
        \\ keep
        \\-hello world
        \\+hello there
    ;
    const parts = [_]content.Part{try content.diffPart(arena, diff)};
    const rendered = try render(testing.allocator, null, &parts);
    defer rendered.deinit(testing.allocator);
    const block = rendered.block;

    try testing.expectEqualStrings(
        "@@ -9,2 +9,2 @@\n 9   keep\n10 - hello world\n10 + hello there",
        block.text,
    );
    var bolds: std.ArrayList([]const u8) = .empty;
    for (block.runs) |run| if (run.style.bold) try bolds.append(arena, block.slice(run));
    try testing.expectEqual(@as(usize, 2), bolds.items.len);
    try testing.expectEqualStrings("world", bolds.items[0]);
    try testing.expectEqualStrings("there", bolds.items[1]);
}

test "body.render names each file of a diff with several files" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const diff =
        \\diff --git a/x.zig b/x.zig
        \\--- a/x.zig
        \\+++ b/x.zig
        \\@@ -1,1 +1,1 @@
        \\-a
        \\+b
        \\--- a/y.zig
        \\+++ b/y.zig
        \\@@ -4,1 +4,1 @@
        \\-c
        \\+d
    ;
    const rendered = try render(testing.allocator, null, &.{try content.diffPart(arena, diff)});
    defer rendered.deinit(testing.allocator);
    try testing.expectEqualStrings(
        "x.zig\n@@ -1,1 +1,1 @@\n1 - a\n1 + b\n\ny.zig\n@@ -4,1 +4,1 @@\n4 - c\n4 + d",
        rendered.block.text,
    );
}

test "body.render keeps UTF-8 boundaries valid in intra-line diff emphasis" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const bolds = struct {
        fn of(a: Allocator, diff: []const u8) ![]const []const u8 {
            const parts = [_]content.Part{try content.diffPart(a, diff)};
            const rendered = try render(testing.allocator, null, &parts);
            defer rendered.deinit(testing.allocator);
            const block = rendered.block;
            var out: std.ArrayList([]const u8) = .empty;
            for (block.runs) |run| {
                try testing.expect(std.unicode.utf8ValidateSlice(block.slice(run)));
                if (run.style.bold) try out.append(a, try a.dupe(u8, block.slice(run)));
            }
            return out.items;
        }
    }.of;

    // Multi-byte UTF-8 pairs stay valid UTF-8.
    try testing.expectEqualDeep(
        @as([]const []const u8, &.{ "é a→", "è a⇒" }),
        try bolds(arena, "@@ -1,1 +1,1 @@\n-café a→b\n+cafè a⇒b"),
    );
    // Unpaired run (1 removed, 2 added) gets no intra-line bold.
    try testing.expectEqual(
        @as(usize, 0),
        (try bolds(arena, "@@ -1,1 +1,2 @@\n-a red dog\n+a tan dog\n+more")).len,
    );
    // Equal-length multi-line paired run highlights each pair.
    try testing.expectEqualDeep(
        @as([]const []const u8, &.{ "o", "a", "X", "Y" }),
        try bolds(arena, "@@ -1,2 +1,2 @@\n-foo\n-bar\n+fXo\n+bYr"),
    );
    // Pure mid-line insertion highlights the inserted text on the added line only.
    try testing.expectEqualDeep(
        @as([]const []const u8, &.{"X"}),
        try bolds(arena, "@@ -1,1 +1,1 @@\n-fXo\n+fXXo"),
    );
}

test "single untitled text/markdown part marks Rendered.markdown" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const body = try content.markdownBody(arena, "**Answer:** `ok`\n");
    const rendered = try render(testing.allocator, null, body);
    defer rendered.deinit(testing.allocator);
    try testing.expect(rendered.markdown);
    try testing.expectEqualStrings("**Answer:** `ok`\n", rendered.block.text);
}

test "body.render marks highlighted lines of a file and appends their notes" {
    const part: content.Part = .{
        .file = .{
            .path = "/r/a.zig",
            .start = 10,
            .highlights = &.{.{ .start = 11, .end = 11, .note = "Drain loop" }},
        },
        .bundle = .{ .entries = &.{.{
            .mime = content.mime_plain,
            .value = .{ .text = "const a = 1;\nconst b = 2;\nconst c = 3;\n" },
        }} },
    };
    const rendered = try render(testing.allocator, null, &.{part});
    defer rendered.deinit(testing.allocator);
    try testing.expect(std.mem.find(u8, rendered.block.text, "11\u{2503} const b = 2;") != null);
    try testing.expect(std.mem.find(u8, rendered.block.text, "\u{21b3} Drain loop") != null);
}

test "body.render prefers language entries over file plain caption and preserves bash prefix without grammars" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const bash = try content.textPart(arena, "text/x-shellscript", "echo hi");
    const bash_rendered = try render(testing.allocator, null, &.{bash});
    defer bash_rendered.deinit(testing.allocator);
    try testing.expectEqualStrings("$ echo hi", bash_rendered.block.text);

    const mixed: content.Part = .{
        .file = .{
            .path = "/r/a.zig",
            .start = 5,
            .highlights = &.{.{ .start = 5, .note = "entry" }},
        },
        .bundle = .{ .entries = &.{
            .{ .mime = "text/x-zig", .value = .{ .text = "const x = 1;\n" } },
            .{ .mime = content.mime_plain, .value = .{ .text = "fallback caption" } },
        } },
    };
    const mixed_rendered = try render(testing.allocator, null, &.{mixed});
    defer mixed_rendered.deinit(testing.allocator);
    try testing.expect(std.mem.find(u8, mixed_rendered.block.text, "const x = 1;") != null);
    try testing.expect(std.mem.find(u8, mixed_rendered.block.text, "fallback caption") == null);
    try testing.expect(std.mem.find(u8, mixed_rendered.block.text, "entry") != null);
}

test "body.render parses application/vnd.jig.input+json into an input section and falls back on invalid JSON" {
    const payload =
        "{\"action\":\"review.ask\",\"placeholder\":\"Ask...\"," ++
        "\"label\":\"Ask\",\"value\":\"hi\",\"field\":\"question\",\"args\":{\"id\":7}}";
    const part: content.Part = .{
        .bundle = .{ .entries = &.{
            .{ .mime = content.mime_input, .value = .{ .json = payload } },
            .{ .mime = content.mime_plain, .value = .{ .text = "plain fallback" } },
        } },
    };
    const rendered = try render(testing.allocator, null, &.{part});
    defer rendered.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 1), rendered.sections.len);
    try testing.expectEqual(Section.Kind.input, rendered.sections[0].kind);
    const spec = rendered.sections[0].input orelse return error.TestUnexpectedResult;
    try testing.expectEqualStrings("review.ask", spec.action);
    try testing.expectEqualStrings("Ask...", spec.placeholder orelse "");
    try testing.expectEqualStrings("Ask", spec.label orelse "");
    try testing.expectEqualStrings("hi", spec.value orelse "");
    try testing.expectEqualStrings("question", spec.field orelse "");
    try testing.expectEqualStrings("{\"id\":7}", spec.args.text);

    const invalid: content.Part = .{
        .bundle = .{ .entries = &.{
            .{ .mime = content.mime_input, .value = .{ .json = "{\"action\":\"\"}" } },
            .{ .mime = content.mime_plain, .value = .{ .text = "plain fallback" } },
        } },
    };
    const fallback = try render(testing.allocator, null, &.{invalid});
    defer fallback.deinit(testing.allocator);
    try testing.expectEqualStrings("plain fallback", fallback.block.text);

    const with_markdown: content.Part = .{
        .bundle = .{ .entries = &.{
            .{
                .mime = content.mime_input,
                .value = .{ .json = "{\"action\":\"review.ask\",\"field\":\"   \"}" },
            },
            .{ .mime = content.mime_markdown, .value = .{ .text = "**markdown fallback**" } },
        } },
    };
    const md_input = try render(testing.allocator, null, &.{with_markdown});
    defer md_input.deinit(testing.allocator);
    try testing.expect(!md_input.markdown);
    try testing.expectEqual(@as(usize, 1), md_input.sections.len);
    try testing.expectEqual(Section.Kind.input, md_input.sections[0].kind);
    const md_spec = md_input.sections[0].input orelse return error.TestUnexpectedResult;
    try testing.expectEqual(@as(?[]const u8, null), md_spec.field);
}

test "renderFolded emits a tabs bar section and only active tab content" {
    const gpa = testing.allocator;
    const nested = [_]content.Part{.{
        .id = "notes",
        .title = .{ .text = "Notes" },
        .fold = .collapsed,
        .bundle = .{ .entries = &.{.{ .mime = content.mime_plain, .value = .{ .text = "Secret note" } }} },
    }};
    const children = [_]content.Part{
        .{
            .id = "ov",
            .title = .{ .text = "Overview" },
            .bundle = .{ .entries = &.{.{ .mime = content.mime_plain, .value = .{ .text = "Alpha panel" } }} },
            .parts = &nested,
        },
        .{
            .id = "arch",
            .title = .{ .text = "Architecture" },
            .bundle = .{ .entries = &.{.{ .mime = content.mime_plain, .value = .{ .text = "Beta panel" } }} },
        },
    };
    const body = [_]content.Part{.{
        .id = "views",
        .layout = .tabs,
        .parts = &children,
    }};

    var folds: folding.Folds = .empty;
    defer folds.deinit(gpa);
    var tabs: folding.Tabs = .empty;
    defer tabs.deinit(gpa);

    const first = try renderFolded(gpa, null, &body, .{ .folds = &folds, .tabs = &tabs, .root = 0 });
    defer first.deinit(gpa);
    try testing.expect(first.sections.len >= 3);
    try testing.expectEqual(Section.Kind.tabs, first.sections[0].kind);
    try testing.expectEqual(@as(usize, 2), first.sections[0].tabs.len);
    try testing.expect(first.sections[0].tabs[0].active);
    try testing.expect(!first.sections[0].tabs[1].active);
    try testing.expect(std.mem.find(u8, first.block.text, "Alpha panel") != null);
    try testing.expect(std.mem.find(u8, first.block.text, "Beta panel") == null);
    try testing.expect(std.mem.find(u8, first.block.text, "Overview") == null);

    try tabs.set(gpa, first.sections[0].key, first.sections[0].tabs[1].key);
    const second = try renderFolded(gpa, null, &body, .{ .folds = &folds, .tabs = &tabs, .root = 0 });
    defer second.deinit(gpa);
    try testing.expectEqual(Section.Kind.tabs, second.sections[0].kind);
    try testing.expect(!second.sections[0].tabs[0].active);
    try testing.expect(second.sections[0].tabs[1].active);
    try testing.expect(std.mem.find(u8, second.block.text, "Alpha panel") == null);
    try testing.expect(std.mem.find(u8, second.block.text, "Beta panel") != null);
}

test "text/vnd.mermaid bundle emits a mermaid section ahead of text/plain fallback" {
    const gpa = testing.allocator;
    const body = [_]content.Part{.{
        .id = "diag",
        .bundle = .{ .entries = &.{
            .{ .mime = content.mime_mermaid, .value = .{ .text = "flowchart LR\n  A --> B" } },
            .{ .mime = content.mime_plain, .value = .{ .text = "Plain fallback" } },
        } },
    }};

    const rendered = try render(gpa, null, &body);
    defer rendered.deinit(gpa);
    try testing.expectEqual(@as(usize, 1), rendered.sections.len);
    try testing.expectEqual(Section.Kind.mermaid, rendered.sections[0].kind);
    try testing.expectEqualStrings("flowchart LR\n  A --> B", rendered.block.text);
}
