//! Transcript model owned by the UI thread.

const std = @import("std");

const owned = @import("../base/owned.zig");
const tripwire = @import("../base/tripwire.zig");
const attachments = @import("../protocol/attachments.zig");
const ui_content = @import("../protocol/content.zig");
const protocol = @import("../protocol/protocol.zig");
const Conversions = @import("Conversions.zig");
const editors = @import("editor.zig");
const folding = @import("folds.zig");
const images = @import("images.zig");
const syntax = @import("text/syntax.zig");
const body_view = @import("view/body.zig");
const CopyButton = @import("view/copy_button.zig");

pub const State = enum { running, ok, failed };

/// A prompt with its content.
pub const Prompt = struct {
    text: []const u8,
    occurrences: []const attachments.AttachmentOccurrence = &.{},
    payloads: []const attachments.AttachmentPayload = &.{},
    id: ?u32 = null,
    /// When it was recorded, in Unix milliseconds, or 0.
    time: i64 = 0,

    pub fn imageCount(self: Prompt) usize {
        return attachments.countImages(self.payloads);
    }
};

/// A post with its content.
pub const Post = struct {
    name: []const u8 = "",
    text: []const u8,
    origin: protocol.PostOrigin = .jig,
    from_agent: []const u8 = "",
    id: ?u32 = null,
    /// When it was recorded, in Unix milliseconds, or 0.
    time: i64 = 0,

    /// The name or the sender.
    pub fn label(self: Post) []const u8 {
        if (self.name.len > 0) return self.name;
        if (self.from_agent.len > 0) return self.from_agent;
        return @tagName(self.origin);
    }
};

pub const UserAttachment = struct {
    provider: []const u8,
    display: []const u8,
    icon: ?[]const u8 = null,
    summary: ui_content.Block = .{},
    mime: ?[]const u8 = null,
    file: ?ui_content.File = null,
    path_only: bool = false,
    raw_text: []const u8 = "",
    is_image: bool = false,
    picture: ?images.Picture = null,
    body_source: ui_content.Body = &.{},
    rendered: body_view.Rendered = .{},
    has_rendered: bool = false,
    highlight_gen: ?u32 = null,
    open: bool = false,
    show_raw: bool = false,
    scroll: u32 = 0,
    full: bool = false,
    copied: CopyButton.Feedback = .{},

    pub fn deinit(self: UserAttachment, gpa: std.mem.Allocator) void {
        gpa.free(self.provider);
        gpa.free(self.display);
        if (self.icon) |icon| gpa.free(icon);
        self.summary.deinit(gpa);
        if (self.mime) |mime| gpa.free(mime);
        owned.deinit(gpa, self.file);
        if (self.raw_text.len > 0) gpa.free(self.raw_text);
        ui_content.deinitBody(gpa, self.body_source);
        self.rendered.deinit(gpa);
    }

    fn byteSize(self: UserAttachment) usize {
        return self.provider.len + self.display.len + self.summary.text.len +
            self.raw_text.len + self.rendered.block.text.len;
    }
};

pub const User = struct {
    text: []const u8,
    id: ?u32 = null,
    /// When it was recorded, in Unix milliseconds, or 0.
    time: i64 = 0,
    /// The id of the agent that sent the text, or empty for the user.
    from: []const u8 = "",
    open: bool = false,
    pictures: []const ?images.Picture = &.{},
    /// Byte range of each image in `pictures`, matching its index when positioned.
    image_ranges: []const ?attachments.ByteRange = &.{},
    /// Number of images attached to the prompt (preserved after freeing raw image data).
    image_count: usize = 0,
    /// Resolved reference attachments captured with this prompt.
    attachments: []UserAttachment = &.{},
    /// Incremented whenever an attachment row toggles open, raw inspection, or copy state.
    attachment_revision: u32 = 0,
};

pub const ToolResult = struct {
    id: []const u8,
    /// The call that this call runs inside. Null for a call of the model.
    parent: ?[]const u8 = null,
    /// The id of the transcript entry that holds the call.
    entry: ?u32 = null,
    /// The name of the tool.
    name: []const u8,
    /// Opaque UI icon name for this tool call, or null when unset.
    icon: ?[]const u8 = null,
    state: State = .running,
    /// True while the model is still streaming the call's arguments.
    streaming: bool = false,
    /// The arguments, as the tool shows them in one line.
    call: protocol.Block,
    call_expanded: protocol.Block = .{},
    call_tokens: []const ?syntax.Kind = &.{},
    /// True when `call_expanded.text` should be rendered as Markdown.
    call_markdown: bool = false,
    /// The bytes of `call_expanded.text` before the notes that follow it.
    call_typed_len: usize = 0,
    call_sections: []const body_view.Section = &.{},
    call_folds: folding.Folds = .empty,
    call_tabs: folding.Tabs = .empty,
    summary: protocol.Block = .{},
    /// When the call started to run, in Unix milliseconds. Null until it starts.
    started_ms: ?i64 = null,
    /// When the call's result was recorded, in Unix milliseconds. Null until
    /// it ends.
    ended_ms: ?i64 = null,
    /// Duration of the call in milliseconds, when recorded on the result.
    elapsed_ms: ?u64 = null,
    /// Interactive actions available while the call runs (empty once finished).
    actions: []const protocol.Action = &.{},
    expanded: protocol.Block = .{},
    tokens: []const ?syntax.Kind = &.{},
    sections: []const body_view.Section = &.{},
    folds: folding.Folds = .empty,
    tabs: folding.Tabs = .empty,
    /// The PNG images in the result, which show after `expanded`.
    pictures: []const images.Picture = &.{},
    /// Whether the user opened the call to see its expanded result.
    open: bool = false,
    /// Whether the group of calls that this call heads is open.
    group_open: bool = false,
    /// The rows of the open body above the rows it shows. The largest
    /// value follows the end of the body as it grows.
    scroll: u32 = 0,
    full: bool = false,
    output: std.ArrayList(u8) = .empty,
    progress: []const u8 = "",
    progress_display: ui_content.Block = .{},
    agent_line: []const u8 = "",
    action_hints: []const ActionHint = &.{},
    job_running: bool = false,
    job_started_ms: ?i64 = null,
    job_status: ?protocol.Job.Status = null,
    markdown: bool = false,
    /// Counts the changes of `output` and of the highlighting.
    revision: u32 = 0,
    /// The confirmation animation of each part's copy button.
    copied: std.EnumArray(Part, CopyButton.Feedback) = .initFill(.{}),
    /// Bodies of the call and its result that wait to be rendered (and
    /// highlighted) when the call first shows open. A body with parts that fold
    /// stays, to render it again.
    call_source: ui_content.Body = &.{},
    source: ui_content.Body = &.{},
    /// Grammar generation at which pending sources were last rendered.
    highlight_gen: ?u32 = null,
    /// When `Transcript.present` first saw the call, on the awake clock.
    seen_ms: ?i64 = null,
    /// When `Transcript.present` first saw the call's result.
    done_ms: ?i64 = null,
    held: Held = .none,

    /// A part of an open call that has a copy button.
    pub const Part = enum { call, output };

    /// How long a running call shows nothing, in milliseconds.
    pub const show_delay_ms = 200;
    /// How long a call that showed as running keeps that look at least.
    pub const min_running_ms = 400;

    /// How the call's look differs from its state.
    pub const Held = enum {
        none,
        /// The call shows no row.
        hidden,
        /// The call has ended but still looks as if it runs.
        running,
    };

    pub const Presentation = struct {
        held: Held,
        /// When the presentation changes next, unless the call ends first.
        next: ?i64,
    };

    /// Returns how a call that was seen at `seen` and ended at `done`
    /// shows at `now`. A call that ends within the show delay never looks
    /// as if it runs.
    pub fn presentation(seen: i64, done: ?i64, now: i64, tools: ToolsDisplay) Presentation {
        const shown = seen + show_delay_ms;
        const end = done orelse return if (now < shown)
            .{ .held = .hidden, .next = shown }
        else
            .{ .held = .none, .next = null };

        if (end < shown or tools == .coalesced) return .{ .held = .none, .next = null };
        const until = @max(end, shown + min_running_ms);
        return if (now < until) .{ .held = .running, .next = until } else .{ .held = .none, .next = null };
    }

    /// Bytes of streaming output kept after trimming; trims on a line boundary once `output` exceeds twice this.
    const max_kept = 50 * 1024;

    pub const ActionHint = struct {
        name: []const u8,
        label: []const u8,
        key: []const u8 = "",
    };

    /// Effective display state combining tool call state and background job lifecycle.
    pub const VisualState = enum {
        pending,
        running,
        background,
        ok,
        failed,
    };

    /// Returns when this call or its running background job started, in Unix milliseconds.
    pub fn runningStartedMs(self: *const ToolResult) ?i64 {
        if (self.job_running) return self.started_ms orelse self.job_started_ms;
        return self.started_ms;
    }

    /// Returns whether this call displays as running, including while held after completion.
    pub fn showsRunning(self: *const ToolResult) bool {
        return self.state == .running or self.held == .running;
    }

    /// Returns the effective display state of this call.
    pub fn visualState(self: *const ToolResult) VisualState {
        if (self.state == .running and (self.streaming or self.started_ms == null)) return .pending;
        if (self.job_running) return .background;
        if (self.showsRunning()) return .running;
        if (self.state == .failed) return .failed;
        if (self.job_status) |status| {
            if (status == .failed)
                return .failed;
        }
        return .ok;
    }

    /// Whether the open body shows `output` in place of `expanded`.
    pub fn streams(self: *const ToolResult) bool {
        return (self.showsRunning() or self.job_running) and self.output.items.len > 0;
    }

    /// Where the keys of the call's parts and the result's parts start.
    const call_root: folding.Key = 1;
    const result_root: folding.Key = 2;

    /// An open call's output: the streamed output while it streams, nothing
    /// while it shows as running, and its result otherwise.
    pub fn shownOutput(self: *const ToolResult) []const u8 {
        if (self.streams()) return self.output.items;
        if (self.held == .running) return "";
        return self.expanded.text;
    }
};

/// How thinking blocks show: not at all, as one label each, or in full.
pub const ThinkingDisplay = enum { hidden, collapsed, expanded };

/// Controls the icon and name on individual tool rows.
pub const ToolPresentation = enum {
    icon,
    name,
    both,
    neither,

    pub fn label(self: ToolPresentation, full: []const u8, icon: bool) []const u8 {
        if (self == .neither) return "";
        if (self != .icon or !icon) return full;
        const dot = std.mem.findScalar(u8, full, '.') orelse return "";
        return full[dot + 1 ..];
    }
};

/// A message that waits for the agent.
pub const Queued = struct {
    ref: u32,
    message: Message,
    pictures: []const ?images.Picture = &.{},

    pub const Message = union(enum) {
        prompt: Prompt,
        post: Post,
    };
};

pub const ToolsDisplay = enum { coalesced, collapsed, expanded };

pub const default_tool_group_min: u16 = 4;

/// Where an item shows.
pub const Place = struct {
    /// How many rows it nests under.
    depth: u8 = 0,
    /// It takes no rows.
    hidden: bool = false,
    /// Direct nested calls under this tool call.
    children: u32 = 0,
    /// The group header at this item, if any.
    group: ?Group = null,
};

/// Calls of the root that show as one row while the group is closed.
pub const Group = struct {
    /// The index of the group's last call.
    last: usize,
    open: bool = false,
};

pub const Transcript = struct {
    gpa: std.mem.Allocator,
    items: std.ArrayList(Item) = .empty,
    /// How tool calls show. A new call starts open while this is `expanded`.
    tools: ToolsDisplay = .coalesced,
    tool_group_min: u16 = default_tool_group_min,
    /// How thinking blocks show. A new block starts open while this is
    /// `expanded`.
    thinking: ThinkingDisplay = .hidden,
    /// Whether the agent runs, so the text at the end may still grow.
    running: bool = false,
    /// Events and notices that came while the text at the end grew. They
    /// show when the next item starts or the turn ends, so a reply is not cut.
    held: std.ArrayList(Item) = .empty,
    /// Memory pool storing the `ToolResult` entries referenced by `items`.
    tool_pool: std.heap.MemoryPool(ToolResult) = .empty,
    /// The tool calls in `items` by call id.
    tools_by_id: std.StringHashMapUnmanaged(*ToolResult) = .empty,
    /// Running tool calls and calls with a running background job.
    running_tools: std.ArrayList(*ToolResult) = .empty,
    /// Calls that `present` saw whose look may still change.
    presented_tools: std.ArrayList(*ToolResult) = .empty,
    /// Number of tool calls currently stored in `items`.
    tool_count: usize = 0,
    /// True while the messages of a replayed page are staged in `items`.
    staging: bool = false,
    saved_items: std.ArrayList(Item) = .empty,
    saved_held: std.ArrayList(Item) = .empty,
    saved_running: std.ArrayList(*ToolResult) = .empty,
    saved_tool_count: usize = 0,
    saved_reply_start: ?usize = null,
    saved_reply_time: i64 = 0,
    saved_open_kind: ?TextKind = null,
    /// Optional syntax highlighter owned by the TUI.
    languages: ?*syntax.Languages = null,
    /// The time of the latest `reply_started`, in Unix milliseconds. The
    /// reply's text and thinking items get it.
    reply_time: i64 = 0,
    /// Kind of the currently open streaming block, cleared at reply boundaries.
    open_kind: ?TextKind = null,
    /// Where the items of the open reply start. Null between replies.
    reply_start: ?usize = null,
    /// The data of the images in the items.
    images: images.Images = .{},
    /// Whether the items show one document, which starts at its top, instead of
    /// a log that grows at its end.
    document: bool = false,
    display_revision: u32 = 0,
    /// The prompt whose sender a click asked to show.
    opened: ?usize = null,
    tool_action_click: ?ToolActionClick = null,
    part_action_click: ?PartActionClick = null,
    part_input_click: ?PartInputClick = null,
    tab_click: ?TabClick = null,
    tab_scroll: std.AutoHashMapUnmanaged(folding.Key, u32) = .empty,
    part_input: ?PartInput = null,
    part_input_hover: ?PartInputHover = null,
    part_input_feedback: ?PartInputFeedback = null,
    tool_action_hover: ?ToolActionHover = null,
    /// Monotonic counter incremented on every transcript mutation so views can
    /// reuse cached layout across unchanged frames.
    generation: u64 = 0,
    /// Increments whenever item storage or rendered sections are added, removed, moved, or replaced.
    structure_generation: u64 = 0,
    /// The generation at which each item last changed, parallel to `items`.
    changed_generation: std.ArrayList(u64) = .empty,
    /// The generation at which a change affected every item.
    all_changed_generation: u64 = 0,
    saved_changed_generation: std.ArrayList(u64) = .empty,
    /// When each block of `seen_ids` ids last showed, as a count of `noteSeen` calls.
    seen: std.AutoHashMapUnmanaged(u32, u64) = .empty,
    seen_count: u64 = 0,
    /// The ids of compactions that are known not to be loaded, in ascending order.
    compactions: std.ArrayList(u32) = .empty,
    /// How the user opened or closed the items that are not loaded.
    opened_states: std.AutoHashMapUnmanaged(u64, OpenState) = .empty,

    pub const ToolActionClick = struct {
        call_id: []const u8,
        action: []const u8,
    };

    pub const PartActionClick = struct {
        name: []const u8,
        args: []const u8,
    };

    pub const PartInputClick = struct {
        index: usize,
        key: folding.Key,
        submit: bool,
    };

    pub const TabClick = struct {
        index: usize,
        container: folding.Key,
        child: folding.Key,
    };

    pub const TabSwitch = struct {
        prev_tab: folding.Key,
        next_tab: folding.Key,
    };

    pub const PartInput = struct {
        index: usize,
        key: folding.Key,
        editor: editors.Editor,
        focused: bool = false,
        synced_value: []const u8 = &.{},
        wrap_width: u16 = 0,

        pub fn deinit(self: *PartInput, gpa: std.mem.Allocator) void {
            self.editor.deinit();
            if (self.synced_value.len > 0) gpa.free(self.synced_value);
            self.* = undefined;
        }
    };

    pub const PartInputHover = struct {
        index: usize,
        key: folding.Key,

        pub fn eql(self: PartInputHover, other: PartInputHover) bool {
            return self.index == other.index and self.key == other.key;
        }
    };

    pub const PartInputFeedback = struct {
        index: usize,
        key: folding.Key,
        feedback: CopyButton.Feedback = .{},
    };

    pub const ToolActionHover = struct {
        index: usize,
        action_index: usize,

        pub fn eql(self: ToolActionHover, other: ToolActionHover) bool {
            return self.index == other.index and self.action_index == other.action_index;
        }
    };

    pub const insert_tool_tw = tripwire.Module(enum {
        items,
        index,
        running,
        pool,
    }, std.mem.Allocator.Error);

    pub const finish_page_tw = tripwire.Module(enum {
        items,
        index,
        running,
    }, std.mem.Allocator.Error);

    pub fn init(gpa: std.mem.Allocator) Transcript {
        return .{ .gpa = gpa };
    }

    pub fn deinit(self: *Transcript) void {
        self.discardPage();
        for (self.items.items) |item| item.deinit(self.gpa);
        self.items.deinit(self.gpa);
        self.changed_generation.deinit(self.gpa);
        for (self.held.items) |item| item.deinit(self.gpa);
        self.held.deinit(self.gpa);
        self.tools_by_id.deinit(self.gpa);
        self.running_tools.deinit(self.gpa);
        self.presented_tools.deinit(self.gpa);
        self.tool_pool.deinit(self.gpa);
        self.images.deinit(self.gpa);
        self.tab_scroll.deinit(self.gpa);
        self.seen.deinit(self.gpa);
        self.compactions.deinit(self.gpa);
        self.opened_states.deinit(self.gpa);
        if (self.part_input) |*pi| pi.deinit(self.gpa);
        self.* = undefined;
    }

    /// Saves the current items and stages the items of a replayed page.
    pub fn beginPage(self: *Transcript) void {
        self.discardPage();
        self.markAllChanged();
        self.structure_generation +%= 1;
        self.saved_items = self.items;
        self.saved_changed_generation = self.changed_generation;
        self.changed_generation = .empty;
        self.saved_held = self.held;
        self.saved_running = self.running_tools;
        self.saved_tool_count = self.tool_count;
        self.saved_reply_start = self.reply_start;
        self.saved_reply_time = self.reply_time;
        self.saved_open_kind = self.open_kind;
        self.reply_start = null;
        self.items = .empty;
        self.held = .empty;
        self.running_tools = .empty;
        self.tool_count = 0;
        self.tools_by_id.clearRetainingCapacity();
        self.running = false;
        self.open_kind = null;
        self.staging = true;
    }

    /// Puts the staged items in place of the gaps that `page` overlaps. Drops
    /// staged items that are loaded already. On allocation failure, discards the saved items.
    pub fn finishPage(self: *Transcript, page: protocol.ReplayPage, running: bool) std.mem.Allocator.Error!Splice {
        std.debug.assert(self.staging);
        self.release();
        errdefer self.discardPage();
        const saved = self.saved_items.items;
        const hole = self.holeOf(page);
        self.keepStaged(hole);
        for (self.items.items) |*item| self.restoreOpen(item);

        var gaps: std.ArrayList(Item) = .empty;
        defer gaps.deinit(self.gpa);
        var before: usize = 0;
        if (hole) |found| {
            if (found.page_from > found.from) try self.appendGaps(&gaps, found.from, found.page_from - 1);
            before = gaps.items.len;
            if (found.page_to < found.to) try self.appendGaps(&gaps, found.page_to + 1, found.to);
        }
        const splice: Splice = if (hole) |found| .{
            .index = found.index,
            .removed = found.len,
            .inserted = gaps.items.len + self.items.items.len,
        } else .{ .index = 0, .removed = 0, .inserted = 0 };
        const tail = splice.index + splice.removed;

        try finish_page_tw.check(.items);
        const total = saved.len - splice.removed + splice.inserted;
        var items: std.ArrayList(Item) = try .initCapacity(self.gpa, total);
        errdefer items.deinit(self.gpa);
        try finish_page_tw.check(.index);
        try self.tools_by_id.ensureUnusedCapacity(self.gpa, @intCast(self.saved_tool_count));
        try finish_page_tw.check(.running);
        try self.running_tools.ensureTotalCapacity(self.gpa, self.tool_count + self.saved_tool_count);

        items.appendSliceAssumeCapacity(saved[0..splice.index]);
        items.appendSliceAssumeCapacity(gaps.items[0..before]);
        items.appendSliceAssumeCapacity(self.items.items);
        items.appendSliceAssumeCapacity(gaps.items[before..]);
        items.appendSliceAssumeCapacity(saved[tail..]);
        std.debug.assert(items.items.len == total);
        self.items.deinit(self.gpa);
        self.items = items;
        self.restoreSaved(splice, running);
        return splice;
    }

    /// Makes the saved state current again around the items of `splice`.
    fn restoreSaved(self: *Transcript, splice: Splice, running: bool) void {
        const saved = self.saved_items.items;
        const tail = splice.index + splice.removed;
        self.staging = false;
        self.changed_generation.clearRetainingCapacity();
        self.markChangedFrom(0);
        const kept = self.saved_changed_generation.items;
        const generations = self.changed_generation.items;
        if (kept.len == saved.len and generations.len == self.items.items.len) {
            @memcpy(generations[0..splice.index], kept[0..splice.index]);
            @memcpy(generations[splice.index + splice.inserted ..], kept[tail..]);
        }
        for (saved) |item| switch (item) {
            .tool => |tool| {
                const entry = self.tools_by_id.getOrPutAssumeCapacity(tool.id);
                entry.key_ptr.* = tool.id;
                entry.value_ptr.* = tool;
            },
            else => {},
        };
        self.running_tools.appendSliceAssumeCapacity(self.saved_running.items);
        self.tool_count += self.saved_tool_count;
        self.held.deinit(self.gpa);
        self.held = self.saved_held;
        self.saved_held = .empty;
        self.reply_start = self.saved_reply_start;
        self.reply_time = self.saved_reply_time;
        self.open_kind = self.saved_open_kind;
        self.running = running;
        self.saved_items.clearRetainingCapacity();
        self.discardPage();
        self.shiftIndexes(splice);
    }

    fn shiftIndexes(self: *Transcript, splice: Splice) void {
        shiftField(&self.reply_start, splice);
        shiftField(&self.opened, splice);
        if (self.part_input) |*input| {
            if (shifted(input.index, splice)) |index| input.index = index else self.clearPartInput();
        }
        const held_names = .{
            "tool_action_hover",
            "tool_action_click",
            "part_action_click",
            "part_input_click",
            "part_input_hover",
            "part_input_feedback",
            "tab_click",
        };
        inline for (held_names) |name| {
            if (@field(self, name)) |*held| if (@hasField(@TypeOf(held.*), "index")) {
                if (shifted(held.index, splice)) |index| held.index = index else @field(self, name) = null;
            };
        }
    }

    fn shiftField(field: *?usize, splice: Splice) void {
        if (field.*) |index| field.* = shifted(index, splice);
    }

    /// Where the item at `index` is after `splice`, or null when it is gone.
    pub fn shifted(index: usize, splice: Splice) ?usize {
        if (index < splice.index) return index;
        if (index < splice.index + splice.removed) return null;
        return index - splice.removed + splice.inserted;
    }

    const Hole = struct { index: usize, len: usize, from: u32, to: u32, page_from: u32, page_to: u32 };

    /// The adjacent saved gaps that `page` overlaps.
    fn holeOf(self: *Transcript, page: protocol.ReplayPage) ?Hole {
        const from = page.from orelse return null;
        const to = page.to orelse return null;
        var hole: ?Hole = null;
        for (self.saved_items.items, 0..) |item, index| {
            if (item != .gap or item.gap.to < from or item.gap.from > to) {
                if (hole != null) break;
                continue;
            }
            if (hole) |*found| {
                found.len += 1;
                found.to = item.gap.to;
            } else hole = .{
                .index = index,
                .len = 1,
                .from = item.gap.from,
                .to = item.gap.to,
                .page_from = from,
                .page_to = to,
            };
        }
        return hole;
    }

    /// Drops the staged items whose entries `hole` does not hold.
    fn keepStaged(self: *Transcript, hole: ?Hole) void {
        var kept: usize = 0;
        for (self.items.items) |item| {
            const keep = if (hole) |found| blk: {
                const id = item.entryId() orelse break :blk true;
                break :blk id >= found.from and id <= found.to;
            } else false;
            if (keep) {
                self.items.items[kept] = item;
                kept += 1;
            } else {
                if (item == .tool) self.tool_count -= 1;
                self.dropItem(item);
            }
        }
        self.items.shrinkRetainingCapacity(kept);
    }

    /// Adds gaps for the ids from `from` to `to`. A gap ends before each known compaction.
    fn appendGaps(self: *const Transcript, gaps: *std.ArrayList(Item), from: u32, to: u32) !void {
        std.debug.assert(from <= to);
        const known = self.compactions.items;
        var next = from;
        while (true) {
            const compaction = std.sort.upperBound(u32, known, next, orderIds);
            const last = if (compaction < known.len) known[compaction] - 1 else to;
            const end = @min(to, last, next / Gap.max_ids * Gap.max_ids + Gap.max_ids - 1);
            try gaps.append(self.gpa, .{ .gap = .{ .from = next, .to = end, .rows = @intCast(end - next + 1) } });
            if (end == to) return;
            next = end + 1;
        }
    }

    fn orderIds(wanted: u32, id: u32) std.math.Order {
        return std.math.order(wanted, id);
    }

    /// Whether the first entry of `gap` is a compaction.
    pub fn startsWithCompaction(self: *const Transcript, gap: Gap) bool {
        return std.sort.binarySearch(u32, self.compactions.items, gap.from, orderIds) != null;
    }

    /// Records that the entry `id` is a compaction.
    pub fn noteCompaction(self: *Transcript, id: u32) std.mem.Allocator.Error!void {
        const at = std.sort.lowerBound(u32, self.compactions.items, id, orderIds);
        if (at < self.compactions.items.len and self.compactions.items[at] == id) return;
        try self.compactions.insert(self.gpa, at, id);
        self.generation +%= 1;
    }

    /// Splits the gap at `index` before each known compaction. Returns null when it has none.
    pub fn splitGap(self: *Transcript, index: usize) std.mem.Allocator.Error!?Splice {
        const whole = switch (self.items.items[index]) {
            .gap => |gap| gap,
            else => return null,
        };
        var gaps: std.ArrayList(Item) = .empty;
        defer gaps.deinit(self.gpa);
        try self.appendGaps(&gaps, whole.from, whole.to);
        if (gaps.items.len == 1) return null;
        for (gaps.items) |*item| {
            item.gap.rows = @max(1, whole.rowOf(item.gap.to + 1) - whole.rowOf(item.gap.from));
            item.gap.failed = whole.failed;
        }
        try self.items.replaceRange(self.gpa, index, 1, gaps.items);
        self.markChangedFrom(index);
        const splice: Splice = .{ .index = index, .removed = 1, .inserted = gaps.items.len };
        self.shiftIndexes(splice);
        return splice;
    }

    /// The last gap that can load, or null when there is none.
    pub fn lastGap(self: *const Transcript) ?Gap {
        var index = self.items.items.len;
        while (index > 0) {
            index -= 1;
            const item = self.items.items[index];
            if (item == .gap and !item.gap.failed) return item.gap;
        }
        return null;
    }

    /// How many ids share one entry of `seen`.
    const seen_ids = 64;
    /// The entries at the end that always stay loaded.
    const live_ids = 256;
    /// The most entries that one `Segment` holds before it ends.
    const segment_ids = 128;

    /// Loaded items whose entries the core can send again. Ids are inclusive.
    pub const Segment = struct { index: usize, len: usize, from: u32, to: u32 };

    /// Item indexes, both inclusive.
    pub const Span = struct { first: usize, last: usize };

    const TextKind = enum { assistant, thinking };

    const OpenState = struct { open: bool, full: bool = false, group_open: bool = false };

    /// Records that the items of `span` are on screen.
    pub fn noteSeen(self: *Transcript, span: Span) std.mem.Allocator.Error!void {
        self.seen_count += 1;
        if (self.items.items.len == 0) return;
        for (self.items.items[span.first .. @min(span.last, self.items.items.len - 1) + 1]) |item| {
            const id = item.entryId() orelse continue;
            try self.seen.put(self.gpa, id / seen_ids, self.seen_count);
        }
    }

    /// About how many bytes the loaded items hold.
    pub fn loadedBytes(self: *const Transcript) usize {
        var total: usize = self.imageBytes();
        for (self.items.items) |item| total += @sizeOf(Item) + switch (item) {
            .user => |user| blk: {
                var size = user.text.len;
                for (user.attachments) |att| size += att.byteSize() + bodyBytes(att.body_source);
                break :blk size;
            },
            .assistant => |reply| reply.text.capacity,
            .thinking => |thinking| thinking.text.capacity,
            .tool => |tool| @sizeOf(ToolResult) + tool.output.capacity + tool.expanded.text.len +
                tool.call_expanded.text.len + bodyBytes(tool.source) + bodyBytes(tool.call_source),
            .aside => |aside| aside.text.len,
            .display => |disp| disp.expanded.text.len + bodyBytes(disp.source),
            .notice, .compaction, .gap => 0,
        };
        return total;
    }

    fn imageBytes(self: *const Transcript) usize {
        var total: usize = 0;
        var it = self.images.entries.valueIterator();
        while (it.next()) |entry| total += entry.data.len;
        return total;
    }

    fn bodyBytes(body: ui_content.Body) usize {
        var total: usize = 0;
        var walk: folding.Walk = .{ .body = body, .folds = null };
        while (walk.next()) |node| for (node.part.bundle.entries) |entry| {
            total += switch (entry.value) {
                .text, .json => |text| text.len,
                .segments => |block| block.text.len,
            };
        };
        return total;
    }

    /// Finds the loaded entries that were on screen least recently. Leaves out
    /// the items of `keep`, the end of the transcript, running calls, and
    /// items that the core cannot send again.
    pub fn coldest(
        self: *const Transcript,
        arena: std.mem.Allocator,
        keep: []const Span,
    ) std.mem.Allocator.Error!?Segment {
        const items = self.items.items;
        const none = std.math.maxInt(u32);
        const next_ids = try arena.alloc(u32, items.len + 1);
        next_ids[items.len] = none;
        var last_id: u32 = 0;
        var index = items.len;
        while (index > 0) {
            index -= 1;
            const id = switch (items[index]) {
                .gap => |gap| gap.from,
                else => |item| item.entryId() orelse none,
            };
            next_ids[index] = @min(id, next_ids[index + 1]);
            if (id != none) last_id = @max(last_id, id);
        }
        const live_from = last_id -| live_ids;

        var found: ?Segment = null;
        var found_seen: u64 = std.math.maxInt(u64);
        var start: ?usize = null;
        var start_seen: u64 = 0;
        var latest: ?u32 = null;
        for (items, 0..) |item, at| {
            const whole = next_ids[at] > (latest orelse 0) or latest == null;
            const stays = self.staysLoaded(at, keep) or next_ids[at] >= live_from or
                (item.entryId() orelse 0) >= live_from;
            if (whole) if (start) |first| {
                if (stays or item == .compaction or next_ids[at] - next_ids[first] >= segment_ids) {
                    std.debug.assert(next_ids[at] != none);
                    if (start_seen < found_seen) {
                        found_seen = start_seen;
                        found = .{
                            .index = first,
                            .len = at - first,
                            .from = next_ids[first],
                            .to = next_ids[at] - 1,
                        };
                    }
                    start = null;
                }
            };
            if (stays) {
                start = null;
            } else if (start == null and whole) {
                start = at;
                start_seen = 0;
            }
            const id = switch (item) {
                .gap => |gap| gap.to,
                else => item.entryId() orelse continue,
            };
            latest = @max(latest orelse id, id);
            start_seen = @max(start_seen, self.seen.get(id / seen_ids) orelse 0);
        }
        return found;
    }

    fn staysLoaded(self: *const Transcript, index: usize, keep: []const Span) bool {
        for (keep) |span| if (index >= span.first and index <= span.last) return true;
        if (self.part_input) |input| if (input.index == index) return true;
        return switch (self.items.items[index]) {
            .gap => true,
            .tool => |tool| tool.entry == null or isRunning(tool),
            else => |item| item.entryId() == null,
        };
    }

    /// Replaces the items of `segment` with a gap of `rows` rows.
    pub fn unload(
        self: *Transcript,
        segment: Segment,
        rows: u16,
    ) std.mem.Allocator.Error!Splice {
        std.debug.assert(!self.staging);
        std.debug.assert(segment.len > 0);
        const removed = self.items.items[segment.index..][0..segment.len];
        if (removed[0] == .compaction) try self.noteCompaction(segment.from);
        try self.opened_states.ensureUnusedCapacity(self.gpa, @intCast(removed.len));
        for (removed) |*item| self.saveOpen(item);
        for (removed) |item| {
            if (item == .tool) self.tool_count -= 1;
            self.dropItem(item);
        }
        const splice: Splice = .{ .index = segment.index, .removed = segment.len, .inserted = 1 };
        self.items.replaceRangeAssumeCapacity(segment.index, segment.len, &.{
            .{ .gap = .{ .from = segment.from, .to = segment.to, .rows = @max(rows, 1) } },
        });
        self.generation +%= 1;
        self.structure_generation +%= 1;
        if (self.changed_generation.items.len == self.items.items.len + segment.len - 1) {
            self.changed_generation.replaceRangeAssumeCapacity(segment.index, segment.len, &.{self.generation});
        } else self.markChangedFrom(0);
        self.shiftIndexes(splice);
        return splice;
    }

    fn openKey(item: *const Item) ?u64 {
        var hasher: std.hash.Wyhash = .init(@backingInt(std.meta.activeTag(item.*)));
        switch (item.*) {
            .tool => |tool| hasher.update(tool.id),
            else => std.hash.autoHash(&hasher, item.entryId() orelse return null),
        }
        return hasher.final();
    }

    fn saveOpen(self: *Transcript, item: *const Item) void {
        const state: OpenState = switch (item.*) {
            .tool => |tool| .{ .open = tool.open, .full = tool.full, .group_open = tool.group_open },
            .user => |user| .{ .open = user.open },
            .thinking => |thinking| .{ .open = thinking.open },
            .aside => |aside| .{ .open = aside.open },
            .display => |disp| .{ .open = disp.open },
            .assistant, .notice, .compaction, .gap => return,
        };
        const usual: ?bool = switch (item.*) {
            .tool => self.tools == .expanded,
            .thinking => self.thinking == .expanded,
            .display => null,
            else => false,
        };
        if (usual == state.open and !state.full and !state.group_open) return;
        const key = openKey(item) orelse return;
        self.opened_states.putAssumeCapacity(key, state);
    }

    fn restoreOpen(self: *Transcript, item: *Item) void {
        if (self.opened_states.count() == 0) return;
        const found = self.opened_states.fetchRemove(openKey(item) orelse return) orelse return;
        const state = found.value;
        switch (item.*) {
            .tool => |tool| {
                tool.open = state.open;
                tool.full = state.full;
                tool.group_open = state.group_open;
            },
            inline .user, .thinking, .aside, .display => |*part| part.open = state.open,
            .assistant, .notice, .compaction, .gap => {},
        }
    }

    /// Marks the gaps that overlap `range`, so that they are not requested again.
    pub fn failGaps(self: *Transcript, range: EntryRange) void {
        for (self.items.items, 0..) |*item, index| {
            if (item.* != .gap or item.gap.from > range.to) continue;
            if (item.gap.to < range.from orelse range.to) continue;
            item.gap.failed = true;
            self.markChanged(index);
        }
    }

    /// The index of the first item whose entry has the id `id` or a later one,
    /// or of the gap that holds it.
    pub fn indexOfEntry(self: *const Transcript, id: u32) ?usize {
        for (self.items.items, 0..) |item, index| {
            if (item == .gap) {
                if (item.gap.to >= id) return index;
            } else if (item.entryId()) |found| {
                if (found >= id) return index;
            }
        }
        return null;
    }

    /// Adds gaps for the entries before the id `end`, above every item.
    pub fn addGapsBefore(self: *Transcript, end: u32) std.mem.Allocator.Error!void {
        std.debug.assert(!self.staging);
        if (end == 0) return;
        var gaps: std.ArrayList(Item) = .empty;
        defer gaps.deinit(self.gpa);
        try self.appendGaps(&gaps, 0, end - 1);
        try self.items.insertSlice(self.gpa, 0, gaps.items);
        self.markChangedFrom(0);
        self.shiftIndexes(.{ .index = 0, .removed = 0, .inserted = gaps.items.len });
    }

    /// Discards the items saved while a page was staged.
    pub fn discardPage(self: *Transcript) void {
        self.saved_changed_generation.deinit(self.gpa);
        self.saved_changed_generation = .empty;
        for (self.saved_items.items) |item| self.dropItem(item);
        self.saved_items.deinit(self.gpa);
        self.saved_items = .empty;
        for (self.saved_held.items) |item| self.dropItem(item);
        self.saved_held.deinit(self.gpa);
        self.saved_held = .empty;
        self.saved_running.deinit(self.gpa);
        self.saved_running = .empty;
        self.saved_tool_count = 0;
        self.saved_reply_start = null;
        self.saved_open_kind = null;
        self.staging = false;
    }

    /// Removes every item.
    pub fn clear(self: *Transcript) void {
        self.clearWith(.all);
    }

    pub fn clearKeepNotices(self: *Transcript) void {
        self.clearWith(.keep_notices);
    }

    /// Replaces the transcript contents with the rendered body of a persistent surface.
    pub fn setSurface(
        self: *Transcript,
        title: []const u8,
        parts: ui_content.Body,
        conversions: ?*const Conversions,
    ) void {
        const renders = self.surfaceRenders(conversions) catch &.{};
        var folds: folding.Folds = .empty;
        var tabs: folding.Tabs = .empty;
        if (self.document) for (self.items.items) |*item| if (item.* == .display) {
            folds = item.display.folds;
            item.display.folds = .empty;
            tabs = item.display.tabs;
            item.display.tabs = .empty;
            break;
        };
        folds.retain(self.gpa, parts, 0);
        tabs.retain(self.gpa, parts, 0);
        var saved_scroll: std.AutoHashMapUnmanaged(folding.Key, u32) = .empty;
        if (self.document) {
            saved_scroll = self.tab_scroll;
            self.tab_scroll = .empty;
            retainTabScroll(self.gpa, &saved_scroll, parts);
        }
        var saved_input: ?PartInput = null;
        var saved_feedback: ?PartInputFeedback = null;
        if (self.document) {
            saved_input = self.part_input;
            self.part_input = null;
            saved_feedback = self.part_input_feedback;
            self.part_input_feedback = null;
        }
        self.clear();
        self.tab_scroll = saved_scroll;
        self.document = true;
        const heading: ui_content.Block = if (title.len > 0)
            ui_content.Block.init(self.gpa, &.{.{ .text = title }}) catch .{}
        else
            .{};
        var single_part: [1]ui_content.Part = undefined;
        const shown_parts: ui_content.Body = if (parts.len == 1 and parts[0].fold == null) blk: {
            single_part[0] = parts[0];
            if (parts[0].title) |part_title| {
                if (std.mem.eql(u8, part_title.text, title)) single_part[0].title = null;
            }
            break :blk &single_part;
        } else parts;
        self.addDisplay(shown_parts, .{ .title = heading, .folds = folds, .tabs = tabs, .renders = renders });
        if (saved_input) |*pi| {
            if (self.findPartInputSpec(0, pi.key)) |spec| {
                pi.index = 0;
                self.syncPartInputValue(pi, spec.value orelse "");
                self.part_input = pi.*;
            } else {
                pi.deinit(self.gpa);
            }
        }
        if (saved_feedback) |fb| {
            if (self.findPartInputSpec(0, fb.key) != null) {
                self.part_input_feedback = .{ .index = 0, .key = fb.key, .feedback = fb.feedback };
            }
        }
    }

    /// The deferred content that each part of the surface shows.
    fn surfaceRenders(
        self: *const Transcript,
        conversions: ?*const Conversions,
    ) std.mem.Allocator.Error![]const Render {
        const store = conversions orelse return &.{};
        if (!self.document) return &.{};
        var renders: std.ArrayList(Render) = .empty;
        errdefer {
            for (renders.items) |render| self.gpa.free(render.id);
            renders.deinit(self.gpa);
        }
        for (self.items.items) |item| if (item == .display) for (item.display.sections) |section| {
            const deferred = section.deferred orelse continue;
            const drawn = store.findContent(deferred.id);
            const id = if (drawn.form != null or drawn.answered) deferred.id else deferred.previous;
            if (id.len == 0) continue;
            try renders.ensureUnusedCapacity(self.gpa, 1);
            renders.appendAssumeCapacity(.{ .key = section.key, .id = try self.gpa.dupe(u8, id) });
        };
        return renders.toOwnedSlice(self.gpa);
    }

    fn retainTabScroll(
        gpa: std.mem.Allocator,
        scroll: *std.AutoHashMapUnmanaged(folding.Key, u32),
        body: ui_content.Body,
    ) void {
        if (scroll.count() == 0) return;
        var kept: std.AutoHashMapUnmanaged(folding.Key, u32) = .empty;
        var walk: folding.Walk = .{ .body = body, .folds = null, .tabs = null, .root = 0 };
        while (walk.next()) |node| {
            if (!node.is_tab_child) continue;
            const offset = scroll.get(node.key) orelse continue;
            kept.put(gpa, node.key, offset) catch {
                kept.deinit(gpa);
                return;
            };
        }
        scroll.deinit(gpa);
        scroll.* = kept;
    }

    fn insertNormalizedMultiline(
        gpa: std.mem.Allocator,
        editor: *editors.Editor,
        text: []const u8,
    ) std.mem.Allocator.Error!void {
        if (text.len == 0) return;
        var normalized: std.ArrayList(u8) = try .initCapacity(gpa, text.len);
        defer normalized.deinit(gpa);
        var i: usize = 0;
        while (i < text.len) : (i += 1) {
            if (text[i] == '\r') {
                normalized.appendAssumeCapacity('\n');
                if (i + 1 < text.len and text[i + 1] == '\n') i += 1;
            } else {
                normalized.appendAssumeCapacity(text[i]);
            }
        }
        try editor.insert(normalized.items);
    }

    fn syncPartInputValue(self: *Transcript, pi: *PartInput, next_val: []const u8) void {
        if (std.mem.eql(u8, next_val, pi.synced_value)) return;
        const owned_val: []const u8 = if (next_val.len > 0)
            self.gpa.dupe(u8, next_val) catch return
        else
            &.{};
        pi.editor.clear();
        insertNormalizedMultiline(self.gpa, &pi.editor, next_val) catch {
            if (owned_val.len > 0) self.gpa.free(owned_val);
            return;
        };
        if (pi.synced_value.len > 0) self.gpa.free(pi.synced_value);
        pi.synced_value = owned_val;
    }

    fn clearPartInput(self: *Transcript) void {
        if (self.part_input) |*pi| {
            pi.deinit(self.gpa);
            self.part_input = null;
        }
    }

    fn prunePartInput(self: *Transcript) void {
        if (self.part_input) |pi| {
            if (self.findPartInputSpec(pi.index, pi.key) == null) self.clearPartInput();
        }
        if (self.part_input_click) |click| {
            if (self.findPartInputSpec(click.index, click.key) == null) self.part_input_click = null;
        }
        if (self.part_input_hover) |hover| {
            if (self.findPartInputSpec(hover.index, hover.key) == null) self.part_input_hover = null;
        }
        if (self.part_input_feedback) |fb| {
            if (self.findPartInputSpec(fb.index, fb.key) == null) self.part_input_feedback = null;
        }
    }

    fn shiftPartInputOnInsert(self: *Transcript, pos: usize) void {
        if (self.reply_start) |*start| if (pos < start.*) {
            start.* += 1;
        };
        if (self.staging) return;
        if (self.part_input) |*pi| if (pos <= pi.index) {
            pi.index += 1;
        };
        if (self.part_input_click) |*click| if (pos <= click.index) {
            click.index += 1;
        };
        if (self.part_input_hover) |*hover| if (pos <= hover.index) {
            hover.index += 1;
        };
        if (self.part_input_feedback) |*fb| if (pos <= fb.index) {
            fb.index += 1;
        };
        if (self.tab_click) |*click| if (pos <= click.index) {
            click.index += 1;
        };
    }

    fn shiftPartInputOnRemove(self: *Transcript, pos: usize) void {
        if (self.reply_start) |*start| if (pos < start.*) {
            start.* -= 1;
        };
        if (self.staging) return;
        if (self.part_input) |*pi| {
            if (pi.index == pos) {
                self.clearPartInput();
            } else if (pi.index > pos) {
                pi.index -= 1;
            }
        }
        if (self.part_input_click) |*click| {
            if (click.index == pos) {
                self.part_input_click = null;
            } else if (click.index > pos) {
                click.index -= 1;
            }
        }
        if (self.part_input_hover) |*hover| {
            if (hover.index == pos) {
                self.part_input_hover = null;
            } else if (hover.index > pos) {
                hover.index -= 1;
            }
        }
        if (self.part_input_feedback) |*fb| {
            if (fb.index == pos) {
                self.part_input_feedback = null;
            } else if (fb.index > pos) {
                fb.index -= 1;
            }
        }
        if (self.tab_click) |*click| {
            if (click.index == pos) {
                self.tab_click = null;
            } else if (click.index > pos) {
                click.index -= 1;
            }
        }
    }

    /// Appends `disp` with the rendered `parts`, copying `parts` when any part
    /// folds or contains tabs. Takes ownership of `disp`.
    fn addDisplay(self: *Transcript, parts: ui_content.Body, disp: Display) void {
        var shown = disp;
        shown.pictures = self.pictures(parts) catch &.{};
        if (folding.anyInteractive(parts)) shown.source = ui_content.dupeBody(self.gpa, parts) catch &.{};
        self.renderDisplay(&shown, parts);
        self.drainSyntaxNotice();
        self.addAside(.{ .display = shown });
    }

    fn renderDisplay(self: *Transcript, disp: *Display, parts: ui_content.Body) void {
        const folded: body_view.Folded = .{ .folds = &disp.folds, .tabs = &disp.tabs, .root = 0 };
        const rendered = body_view.renderFolded(self.gpa, self.languages, parts, folded) catch return;
        for (@constCast(rendered.sections)) |*section| if (section.deferred) |*deferred| {
            for (disp.renders) |render| if (render.key == section.key) {
                deferred.previous = self.gpa.dupe(u8, render.id) catch "";
            };
        };
        disp.expanded.deinit(self.gpa);
        if (disp.tokens.len > 0) self.gpa.free(disp.tokens);
        body_view.Section.deinitSections(self.gpa, disp.sections);
        disp.expanded = rendered.block;
        disp.tokens = rendered.tokens;
        disp.markdown = rendered.markdown;
        disp.sections = rendered.sections;
        self.hidePictures(&disp.pictures, parts, folded);
        self.display_revision +%= 1;
        disp.revision = self.display_revision;
        self.structure_generation +%= 1;
    }

    /// Marks each picture inside a closed fold or inactive tab as hidden.
    fn hidePictures(
        self: *Transcript,
        pics: *[]const images.Picture,
        body: ui_content.Body,
        folded: body_view.Folded,
    ) void {
        if (pics.len == 0 or !folding.anyInteractive(body)) return;
        const marked = self.gpa.dupe(images.Picture, pics.*) catch return;
        var walk: folding.Walk = .{
            .body = body,
            .folds = folded.folds,
            .tabs = folded.tabs,
            .root = folded.root,
        };
        while (walk.next()) |node| {
            for (marked) |*picture| {
                if (picture.part == node.index) picture.hidden = !(node.shown and node.open);
            }
        }
        self.gpa.free(pics.*);
        pics.* = marked;
    }

    /// The titles and contents that the item at `index` shows, from its last
    /// rendering. The call's come before the result's.
    pub fn sectionsOf(self: *const Transcript, index: usize) [2][]const body_view.Section {
        if (index >= self.items.items.len) return .{ &.{}, &.{} };
        return switch (self.items.items[index]) {
            .tool => |tool| if (tool.open and tool.held != .running)
                .{ tool.call_sections, if (tool.streams()) &.{} else tool.sections }
            else
                .{ &.{}, &.{} },
            .display => |disp| .{ &.{}, if (disp.open) disp.sections else &.{} },
            else => .{ &.{}, &.{} },
        };
    }

    /// Whether the item at `index` shows the title of a part with `key` that
    /// folds.
    pub fn showsFold(self: *const Transcript, index: usize, key: folding.Key) bool {
        for (self.sectionsOf(index)) |sections| for (sections) |section| {
            if (section.key == key and section.fold != .none) return true;
        };
        return false;
    }

    /// Opens or closes the part with `key` in the item at `index`.
    pub fn toggleFold(self: *Transcript, index: usize, key: folding.Key) void {
        for (self.sectionsOf(index), 0..) |sections, side| for (sections) |section| {
            if (section.key != key or section.fold == .none) continue;
            const open = section.fold == .collapsed;
            switch (self.items.items[index]) {
                .tool => |tool| {
                    const folds = if (side == 0) &tool.call_folds else &tool.folds;
                    folds.set(self.gpa, key, open) catch return;
                    tool.highlight_gen = null;
                    self.highlight(index);
                },
                .display => |*disp| {
                    disp.folds.set(self.gpa, key, open) catch return;
                    self.renderDisplay(disp, disp.source);
                },
                else => return,
            }
            self.markChanged(index);
            self.prunePartInput();
            return;
        };
    }

    /// The part with `key` in the item at `index`, and the parts it contains.
    pub fn partOf(self: *const Transcript, index: usize, key: folding.Key) ui_content.Body {
        if (index >= self.items.items.len) return &.{};
        const Source = struct { body: ui_content.Body, root: folding.Key };
        const sources: [2]Source = switch (self.items.items[index]) {
            .tool => |tool| .{
                .{ .body = tool.call_source, .root = ToolResult.call_root },
                .{ .body = tool.source, .root = ToolResult.result_root },
            },
            .display => |disp| .{ .{ .body = &.{}, .root = 0 }, .{ .body = disp.source, .root = 0 } },
            else => return &.{},
        };
        for (sources) |source| {
            var walk: folding.Walk = .{ .body = source.body, .folds = null, .root = source.root };
            while (walk.next()) |node| {
                if (node.key == key) return node.part[0..1];
            }
        }
        return &.{};
    }

    fn clearWith(self: *Transcript, mode: enum { all, keep_notices }) void {
        self.discardPage();
        self.structure_generation +%= 1;
        var kept: usize = 0;
        for (self.items.items) |item| {
            if (mode == .keep_notices and item == .notice) {
                self.items.items[kept] = item;
                kept += 1;
            } else {
                item.deinit(self.gpa);
            }
        }
        self.items.shrinkRetainingCapacity(kept);
        self.tools_by_id.clearRetainingCapacity();
        self.running_tools.clearRetainingCapacity();
        self.presented_tools.clearRetainingCapacity();
        self.tool_count = 0;
        _ = self.tool_pool.reset(self.gpa, .retain_capacity);
        self.tool_action_click = null;
        self.part_action_click = null;
        self.part_input_click = null;
        self.part_input_hover = null;
        self.part_input_feedback = null;
        self.tab_click = null;
        self.tab_scroll.clearRetainingCapacity();
        if (self.part_input) |*pi| {
            pi.deinit(self.gpa);
            self.part_input = null;
        }
        self.tool_action_hover = null;
        for (self.held.items) |item| {
            if (mode == .keep_notices and item == .notice) {
                self.items.append(self.gpa, item) catch item.deinit(self.gpa);
            } else {
                item.deinit(self.gpa);
            }
        }
        self.held.clearRetainingCapacity();
        self.seen.clearRetainingCapacity();
        self.compactions.clearRetainingCapacity();
        self.opened_states.clearRetainingCapacity();
        self.images.clear(self.gpa);
        self.running = false;
        self.open_kind = null;
        self.reply_start = null;
        self.markChangedFrom(0);
        self.markAllChanged();
    }

    /// Shows the events and notices held back by text that grew.
    pub fn release(self: *Transcript) void {
        if (self.held.items.len == 0) return;
        defer self.held.clearRetainingCapacity();
        self.open_kind = null;
        const from = self.items.items.len;
        self.items.appendSlice(self.gpa, self.held.items) catch {
            for (self.held.items) |item| item.deinit(self.gpa);
            return;
        };
        self.markChangedFrom(from);
    }

    /// Whether the item at `index` is a text that a running reply extends.
    pub fn grows(self: *const Transcript, index: usize) bool {
        const items = self.items.items;
        return self.running and self.open_kind != null and index + 1 == items.len and switch (items[index]) {
            .assistant, .thinking => true,
            else => false,
        };
    }

    /// Adds an event or a notice, after the text at the end when it grows.
    fn addAside(self: *Transcript, item: Item) void {
        const items = self.items.items;
        const growing = items.len > 0 and self.grows(items.len - 1);
        (if (growing) &self.held else &self.items).append(self.gpa, item) catch {
            item.deinit(self.gpa);
            return;
        };
        if (!growing) {
            self.open_kind = null;
            self.markChangedFrom(self.items.items.len - 1);
        }
    }

    /// Holds asides while a turn is active, and shows them when it ends.
    pub fn setRunning(self: *Transcript, running: bool) void {
        if (self.running != running and self.items.items.len > 0) self.markChanged(self.items.items.len - 1);
        self.running = running;
        if (!running) {
            self.open_kind = null;
            self.release();
        }
    }

    pub fn apply(self: *Transcript, event: protocol.Message) void {
        self.generation +%= 1;
        self.structure_generation +%= 1;
        switch (event) {
            .reply_started => |reply| {
                self.reply_time = reply.time;
                self.open_kind = null;
                self.release();
                self.reply_start = self.items.items.len;
            },
            .reply => |reply| {
                self.apply(.{ .reply_started = .{ .time = reply.time } });
                if (reply.thinking.len > 0) self.appendThinking(reply.thinking);
                if (reply.text.len > 0) self.appendText(reply.text);
                self.apply(.{ .reply_finished = .{ .id = reply.id } });
                self.open_kind = null;
            },
            .reply_finished => |finished| {
                const start = self.reply_start orelse return;
                self.reply_start = null;
                for (self.items.items[start..]) |*item| switch (item.*) {
                    .tool => |tool| if (tool.parent == null and tool.entry == null) {
                        tool.entry = finished.id;
                    },
                    inline .assistant, .thinking => |*part| if (part.id == null) {
                        part.id = finished.id;
                    },
                    else => {},
                };
            },
            .text_delta => |text| self.appendText(text),
            .thinking_delta => |text| self.appendThinking(text),
            .stream_discarded => |discard| {
                defer event.deinit(self.gpa);
                self.discardStream(discard.text, discard.thinking, discard.calls);
            },
            .tool_call => |call| {
                if (self.findToolResult(call.call_id)) |existing| {
                    if (existing.state == .running) {
                        self.updateToolCall(existing, call);
                        return;
                    }
                }
                const placed = if (call.parent != null) self.placeOf(call.parent) else self.items.items.len;
                const nested = call.parent != null and placed < self.items.items.len;
                if (!nested) {
                    self.open_kind = null;
                    self.release();
                }
                const pos = if (nested) placed else self.items.items.len;
                self.insertTool(pos, .{
                    .id = call.call_id,
                    .parent = call.parent,
                    .entry = call.id,
                    .name = call.name,
                    .icon = call.icon,
                    .streaming = call.streaming,
                    .call = call.summary,
                    .open = self.tools == .expanded,
                    .scroll = std.math.maxInt(u32),
                }) catch {
                    event.deinit(self.gpa);
                    return;
                };
                self.items.items[pos].tool.call_source = self.keepBody(call.body);
            },
            .tool_started => |start| {
                const tool = self.findToolResult(start.call_id) orelse return event.deinit(self.gpa);
                self.gpa.free(start.call_id);
                freeActions(self.gpa, tool.actions);
                tool.started_ms = start.started_ms;
                tool.actions = start.actions;
                tool.revision +%= 1;
                self.moveRunningToBack(tool);
            },
            .tool_output => |output| {
                defer event.deinit(self.gpa);
                const tool = self.findToolResult(output.call_id) orelse return;
                if (tool.state != .running and !tool.job_running) return;
                self.appendToolOutput(tool, output.text);
            },
            .tool_progress => |prog| {
                defer event.deinit(self.gpa);
                const tool = self.findToolResult(prog.call_id) orelse return;
                if (tool.state != .running and !tool.job_running) return;
                self.setToolProgress(tool, prog.text, prog.display);
            },
            .tool_result => |result| {
                const tool = self.findToolResult(result.call_id) orelse return event.deinit(self.gpa);
                freeActions(self.gpa, tool.actions);
                tool.actions = &.{};
                freeActionHints(self.gpa, tool.action_hints);
                tool.action_hints = &.{};
                if (!self.staging) if (self.tool_action_hover) |hover| {
                    const items = self.items.items;
                    if (hover.index < items.len and items[hover.index] == .tool and items[hover.index].tool == tool) {
                        self.tool_action_hover = null;
                    }
                };
                if (!tool.job_running) {
                    tool.output.clearAndFree(self.gpa);
                    self.clearToolProgress(tool);
                }
                tool.revision +%= 1;
                tool.scroll = 0;
                self.gpa.free(result.call_id);
                tool.summary.deinit(self.gpa);
                tool.streaming = false;
                tool.state = if (result.is_error) .failed else .ok;
                if (!isRunning(tool)) self.removeRunning(tool);
                tool.ended_ms = result.time;
                if (tool.job_status == null) tool.elapsed_ms = result.elapsed_ms;
                tool.summary = result.summary;
                self.setResult(tool, result.body);
            },
            .post => |post| {
                if (post.text != null) if (post.result) |result| result.deinit(self.gpa);
                self.addPost(.{
                    .name = post.name,
                    .text = post.text orelse return owned.deinit(self.gpa, post),
                    .origin = post.origin,
                    .from_agent = post.from_agent,
                    .id = post.id,
                    .time = post.time orelse 0,
                });
            },
            .notice => |notice| self.addAside(.{ .notice = notice }),
            .display => |disp| {
                defer ui_content.deinitBody(self.gpa, disp.parts);
                const title: ui_content.Block = for (disp.parts) |*part| {
                    if (part.heading()) |title| break title.dupe(self.gpa) catch .{};
                } else .{};
                var single_part: [1]ui_content.Part = undefined;
                var open = true;
                const shown_parts: ui_content.Body = if (disp.parts.len == 1) blk: {
                    single_part[0] = disp.parts[0];
                    open = single_part[0].fold != .collapsed;
                    single_part[0].title = null;
                    single_part[0].fold = null;
                    break :blk &single_part;
                } else disp.parts;
                self.addDisplay(shown_parts, .{ .title = title, .id = disp.id, .time = disp.time, .open = open });
            },
            .compaction => |done| self.addAside(.{ .compaction = done }),
            .response,
            .session_updated,
            .selection,
            .models,
            .usage,
            .vars,
            .attachment_providers,
            .agent_vars,
            .actions,
            .dialog_opened,
            .dialog_closed,
            .surface_updated,
            .surface_removed,
            .agent_started,
            .agent_updated,
            .agent_removed,
            .job_started,
            .job_ended,
            .job_removed,
            .replay_started,
            .replay_ended,
            .messages_dropped,
            .user_message,
            .prompts_returned,
            .ui_options,
            .restart_pending,
            .restarting,
            .action_run,
            .action_cancel,
            => event.deinit(self.gpa),
        }
    }

    fn countDirectImages(payloads: []const attachments.AttachmentPayload) usize {
        var count: usize = 0;
        for (payloads) |payload| {
            if (payload == .image) count += 1;
        }
        return count;
    }

    /// Decodes direct PNG image entries in `payloads` into `self.images`.
    /// Returns an empty slice when no direct image decodes as a PNG.
    pub fn decodePictures(
        self: *Transcript,
        payloads: []const attachments.AttachmentPayload,
    ) std.mem.Allocator.Error![]const ?images.Picture {
        const count = countDirectImages(payloads);
        if (count == 0) return &.{};
        var found: std.ArrayList(?images.Picture) = .empty;
        errdefer found.deinit(self.gpa);
        try found.ensureTotalCapacity(self.gpa, count);
        var any_picture = false;
        for (payloads) |payload| {
            const image = switch (payload) {
                .image => |img| img,
                .paste, .reference => continue,
            };
            const picture: ?images.Picture = if (std.mem.eql(u8, image.media_type, images.mime_png))
                try self.images.add(self.gpa, image.data)
            else
                null;
            if (picture != null) any_picture = true;
            found.appendAssumeCapacity(picture);
        }
        if (!any_picture) {
            found.deinit(self.gpa);
            return &.{};
        }
        return found.toOwnedSlice(self.gpa);
    }

    /// Appends `prompt`, which it then owns. Decodes PNG images when
    /// `show_images` is true, and frees raw payloads immediately so no
    /// duplicate base64 copy stays in memory.
    pub fn addUser(self: *Transcript, prompt: Prompt, show_images: bool) std.mem.Allocator.Error!void {
        const decoded = if (show_images)
            self.decodePictures(prompt.payloads) catch |err| {
                owned.deinit(self.gpa, prompt);
                return err;
            }
        else
            &.{};
        return self.addUserPictures(prompt, decoded, show_images);
    }

    /// Appends a user prompt taking ownership of both `prompt` and predecoded `pictures`.
    pub fn addUserPictures(
        self: *Transcript,
        prompt: Prompt,
        decoded_pictures: []const ?images.Picture,
        show_images: bool,
    ) std.mem.Allocator.Error!void {
        errdefer {
            if (decoded_pictures.len > 0) self.gpa.free(decoded_pictures);
            owned.deinit(self.gpa, prompt);
        }
        try self.items.ensureUnusedCapacity(self.gpa, 1);
        const image_ranges = try extractImageRanges(self.gpa, prompt.occurrences, prompt.payloads);
        errdefer if (image_ranges.len > 0) self.gpa.free(image_ranges);
        const user_attachments = try self.extractUserAttachments(prompt.payloads, show_images);
        errdefer freeUserAttachments(self.gpa, user_attachments);
        self.items.appendAssumeCapacity(.{ .user = .{
            .text = prompt.text,
            .id = prompt.id,
            .time = prompt.time,
            .pictures = decoded_pictures,
            .image_ranges = image_ranges,
            .image_count = countDirectImages(prompt.payloads),
            .attachments = user_attachments,
        } });
        attachments.deinitOccurrences(self.gpa, prompt.occurrences);
        attachments.deinitPayloads(self.gpa, prompt.payloads);
        self.markChangedFrom(self.items.items.len - 1);
    }

    fn extractUserAttachments(
        self: *Transcript,
        payloads: []const attachments.AttachmentPayload,
        show_images: bool,
    ) std.mem.Allocator.Error![]UserAttachment {
        var count: usize = 0;
        for (payloads) |payload| {
            if (payload == .reference and payload.reference.hidden()) continue;
            if (payload != .image) count += 1;
        }
        if (count == 0) return &.{};
        const out = try self.gpa.alloc(UserAttachment, count);
        var built: usize = 0;
        errdefer {
            for (out[0..built]) |att| att.deinit(self.gpa);
            self.gpa.free(out);
        }
        for (payloads) |payload| {
            const ref: attachments.ResolvedReference = switch (payload) {
                .reference => |r| r,
                .paste => |text| .{
                    .provider = "paste",
                    .value = "",
                    .display = "Paste",
                    .content = .{ .text = text },
                },
                .image => continue,
            };
            if (ref.hidden()) continue;
            const provider = try self.gpa.dupe(u8, ref.provider);
            errdefer self.gpa.free(provider);
            const display = try self.gpa.dupe(u8, ref.display);
            errdefer self.gpa.free(display);
            const shown = ref.shown();
            const icon = if (shown.icon orelse ref.icon) |ic| try self.gpa.dupe(u8, ic) else null;
            errdefer if (icon) |ic| self.gpa.free(ic);
            const summary: ui_content.Block = if (shown.summary) |s| try s.dupe(self.gpa) else .{};
            errdefer summary.deinit(self.gpa);
            const mime = if (ref.mime) |m| try self.gpa.dupe(u8, m) else null;
            errdefer if (mime) |m| self.gpa.free(m);
            const file = try owned.dupe(self.gpa, ref.file);
            errdefer owned.deinit(self.gpa, file);
            const body_source = if (shown.body) |body| try owned.dupe(self.gpa, body) else &.{};
            errdefer ui_content.deinitBody(self.gpa, body_source);
            var is_image = false;
            var picture: ?images.Picture = null;
            const raw_text: []const u8 = switch (ref.content) {
                .text => |t| if (t.len > 0) try self.gpa.dupe(u8, t) else "",
                .json => |json| try self.gpa.dupe(u8, json.written()),
                .sequence => |items| blk: {
                    var text: std.ArrayList(u8) = .empty;
                    errdefer text.deinit(self.gpa);
                    for (items) |item| switch (item) {
                        .text => |part| try text.appendSlice(self.gpa, part),
                        .image => |img| try text.print(self.gpa, "[{s}]", .{img.media_type}),
                    };
                    break :blk try text.toOwnedSlice(self.gpa);
                },
                .image => |img| img_blk: {
                    is_image = true;
                    if (show_images and std.mem.eql(u8, img.media_type, images.mime_png)) {
                        picture = try self.images.add(self.gpa, img.data);
                    }
                    const bytes = std.base64.standard.Decoder.calcSizeForSlice(img.data) catch img.data.len;
                    break :img_blk try self.gpa.print("{s} ({d} bytes)", .{ img.media_type, bytes });
                },
            };
            out[built] = .{
                .provider = provider,
                .display = display,
                .icon = icon,
                .summary = summary,
                .mime = mime,
                .file = file,
                .path_only = ref.path_only,
                .raw_text = raw_text,
                .is_image = is_image,
                .picture = picture,
                .body_source = body_source,
            };
            built += 1;
        }
        return out;
    }

    fn freeUserAttachments(gpa: std.mem.Allocator, list: []UserAttachment) void {
        if (list.len == 0) return;
        for (list) |att| att.deinit(gpa);
        gpa.free(list);
    }

    /// Extracts ordered optional byte ranges for direct image payloads in `occurrences`.
    pub fn extractImageRanges(
        gpa: std.mem.Allocator,
        occurrences: []const attachments.AttachmentOccurrence,
        payloads: []const attachments.AttachmentPayload,
    ) std.mem.Allocator.Error![]const ?attachments.ByteRange {
        const count = countDirectImages(payloads);
        if (count == 0) return &.{};
        const out = try gpa.alloc(?attachments.ByteRange, count);
        var idx: usize = 0;
        for (payloads, 0..) |payload, p_index| {
            if (payload != .image) continue;
            var found: ?attachments.ByteRange = null;
            for (occurrences) |occ| {
                if (occ.payload == p_index and occ.range != null) {
                    found = occ.range;
                    break;
                }
            }
            out[idx] = found;
            idx += 1;
        }
        return out;
    }

    /// Shows `post`, taking ownership of it. A post from an agent without a
    /// name shows as a prompt from that agent. Any other post shows as an
    /// aside labelled with its name or its origin.
    pub fn addPost(self: *Transcript, post: Post) void {
        if (post.origin == .agent and post.name.len == 0 and post.from_agent.len > 0) {
            self.gpa.free(post.name);
            self.addAside(.{ .user = .{
                .text = post.text,
                .id = post.id,
                .time = post.time,
                .from = post.from_agent,
            } });
            return;
        }
        const label = if (post.name.len > 0)
            post.name
        else
            self.gpa.dupe(u8, @tagName(post.origin)) catch "";
        if (post.name.len == 0) self.gpa.free(post.name);
        self.gpa.free(post.from_agent);
        self.addAside(.{ .aside = .{ .label = label, .text = post.text, .id = post.id, .time = post.time } });
    }

    /// Shows that a message is missing, recorded at `time`. An entry with an
    /// `id` becomes a gap, which loads like any other.
    pub fn addMissing(self: *Transcript, id: ?u32, time: i64) void {
        if (id) |entry| return self.addAside(.{ .gap = .{ .from = entry, .to = entry, .rows = 1 } });
        const label = self.gpa.dupe(u8, @tagName(protocol.PostOrigin.jig)) catch return;
        const text = self.gpa.dupe(u8, "A message is missing here") catch return self.gpa.free(label);
        self.addAside(.{ .aside = .{ .label = label, .text = text, .time = time } });
    }

    /// Stores the PNG images in `body`.
    fn pictures(self: *Transcript, body: ui_content.Body) std.mem.Allocator.Error![]const images.Picture {
        var found: std.ArrayList(images.Picture) = .empty;
        errdefer found.deinit(self.gpa);
        var walk: folding.Walk = .{ .body = body, .folds = null };
        while (walk.next()) |node| {
            const value = node.part.bundle.get(images.mime_png) orelse continue;
            if (value != .text) continue;
            var picture = try self.images.add(self.gpa, value.text) orelse continue;
            picture.part = @intCast(node.index);
            try found.append(self.gpa, picture);
        }
        return found.toOwnedSlice(self.gpa);
    }

    /// Where a call goes: after the subtree of calls that its parent made so
    /// far, or at the end.
    fn placeOf(self: *const Transcript, parent: ?[]const u8) usize {
        const items = self.items.items;
        const id = parent orelse return items.len;
        const parent_tool = self.tools_by_id.get(id) orelse return items.len;
        const start = self.indexOfTool(parent_tool) orelse return items.len;
        var index = start + 1;
        while (index < items.len) : (index += 1) switch (items[index]) {
            .tool => |tool| {
                const p = tool.parent orelse break;
                if (!hasToolId(items[start..index], p)) break;
            },
            else => break,
        };
        return index;
    }

    fn hasToolId(slice: []const Item, id: []const u8) bool {
        var i = slice.len;
        while (i > 0) {
            i -= 1;
            switch (slice[i]) {
                .tool => |tool| if (std.mem.eql(u8, tool.id, id)) return true,
                else => {},
            }
        }
        return false;
    }

    /// Highlights the bodies of the call at `index` that wait for it. The
    /// items keep their place, so a view can call it while it draws.
    pub fn highlight(self: *Transcript, index: usize) void {
        const tool = self.items.items[index].tool;
        if (tool.call_source.len == 0 and tool.source.len == 0) return;
        const gen: u32 = if (self.languages) |langs| langs.generation else 0;
        if (tool.highlight_gen == gen) return;
        const waiting = if (self.languages) |langs| langs.hasLoading() else false;
        const call_rendered: ?body_view.Rendered = if (tool.call_source.len > 0)
            body_view.renderFolded(self.gpa, self.languages, tool.call_source, .{
                .folds = &tool.call_folds,
                .tabs = &tool.call_tabs,
                .root = ToolResult.call_root,
            }) catch return
        else
            null;
        const result_rendered: ?body_view.Rendered = if (tool.source.len > 0)
            body_view.renderFolded(self.gpa, self.languages, tool.source, .{
                .folds = &tool.folds,
                .tabs = &tool.tabs,
                .root = ToolResult.result_root,
            }) catch {
                if (call_rendered) |rendered| rendered.deinit(self.gpa);
                return;
            }
        else
            null;
        const still_loading = waiting or (if (self.languages) |langs| langs.hasLoading() else false);
        if (call_rendered) |rendered| {
            tool.call_expanded.deinit(self.gpa);
            if (tool.call_tokens.len > 0) self.gpa.free(tool.call_tokens);
            body_view.Section.deinitSections(self.gpa, tool.call_sections);
            tool.call_sections = rendered.sections;
            if (!still_loading and !folding.anyInteractive(tool.call_source)) {
                ui_content.deinitBody(self.gpa, tool.call_source);
                tool.call_source = &.{};
            }
            tool.call_expanded = rendered.block;
            tool.call_tokens = rendered.tokens;
            tool.call_markdown = rendered.markdown;
            tool.call_typed_len = rendered.typed_len;
            tool.revision +%= 1;
            self.structure_generation +%= 1;
        }
        if (result_rendered) |rendered| {
            tool.expanded.deinit(self.gpa);
            if (tool.tokens.len > 0) self.gpa.free(tool.tokens);
            body_view.Section.deinitSections(self.gpa, tool.sections);
            tool.sections = rendered.sections;
            self.hidePictures(&tool.pictures, tool.source, .{
                .folds = &tool.folds,
                .tabs = &tool.tabs,
                .root = ToolResult.result_root,
            });
            if (!still_loading and !folding.anyInteractive(tool.source)) {
                ui_content.deinitBody(self.gpa, tool.source);
                tool.source = &.{};
            }
            tool.expanded = rendered.block;
            tool.tokens = rendered.tokens;
            tool.markdown = rendered.markdown;
            tool.revision +%= 1;
            self.structure_generation +%= 1;
        }
        tool.highlight_gen = gen;
    }

    /// Keeps `body` for lazy rendering when it has displayable content; frees it otherwise.
    fn keepBody(self: *Transcript, body: ui_content.Body) ui_content.Body {
        if (body_view.hasContent(body)) return body;
        ui_content.deinitBody(self.gpa, body);
        return &.{};
    }

    /// Shows the notice that highlighting left, if any.
    pub fn drainSyntaxNotice(self: *Transcript) void {
        const langs = self.languages orelse return;
        const msg = langs.takeNotice() orelse return;
        defer self.gpa.free(msg);
        const notice = protocol.Notice.initPlain(self.gpa, .info, msg) catch return;
        self.addAside(.{ .notice = notice });
    }

    /// Number of direct nested calls under the tool call at `index`.
    pub fn directChildren(self: *const Transcript, index: usize) u32 {
        const items = self.items.items;
        if (index >= items.len) return 0;
        const id = switch (items[index]) {
            .tool => |tool| tool.id,
            else => return 0,
        };
        var count: u32 = 0;
        var next = index + 1;
        while (next < items.len) : (next += 1) switch (items[next]) {
            .tool => |tool| {
                const p = tool.parent orelse break;
                if (std.mem.eql(u8, p, id)) {
                    count += 1;
                } else if (!hasToolId(items[index..next], p)) {
                    break;
                }
            },
            else => break,
        };
        return count;
    }

    fn appendText(self: *Transcript, text: []const u8) void {
        defer self.gpa.free(text);
        const items = self.items.items;
        if (self.open_kind != .assistant or items.len == 0 or items[items.len - 1] != .assistant) {
            self.release();
            self.items.append(self.gpa, .{ .assistant = .{ .time = self.reply_time } }) catch return;
            self.open_kind = .assistant;
        }
        const index = self.items.items.len - 1;
        self.markChangedFrom(index);
        // ziglint-ignore: Z026
        self.items.items[index].assistant.text.appendSlice(self.gpa, text) catch {};
    }

    fn appendThinking(self: *Transcript, text: []const u8) void {
        defer self.gpa.free(text);
        const items = self.items.items;
        if (self.open_kind != .thinking or items.len == 0 or items[items.len - 1] != .thinking) {
            self.release();
            const thinking: Thinking = .{ .open = self.thinking == .expanded, .time = self.reply_time };
            self.items.append(self.gpa, .{ .thinking = thinking }) catch return;
            self.open_kind = .thinking;
        }
        const index = self.items.items.len - 1;
        self.markChangedFrom(index);
        // ziglint-ignore: Z026
        self.items.items[index].thinking.text.appendSlice(self.gpa, text) catch {};
    }

    fn updateToolCall(
        self: *Transcript,
        tool: *ToolResult,
        call: @FieldType(protocol.Message, "tool_call"),
    ) void {
        self.gpa.free(call.call_id);
        if (call.parent) |parent| self.gpa.free(parent);
        self.gpa.free(tool.name);
        tool.name = call.name;
        if (tool.icon) |icon| self.gpa.free(icon);
        tool.icon = call.icon;
        tool.call.deinit(self.gpa);
        tool.call = call.summary;
        tool.call_expanded.deinit(self.gpa);
        tool.call_expanded = .{};
        tool.call_typed_len = 0;
        if (tool.call_tokens.len > 0) self.gpa.free(tool.call_tokens);
        tool.call_tokens = &.{};
        tool.call_markdown = false;
        ui_content.deinitBody(self.gpa, tool.call_source);
        tool.call_source = self.keepBody(call.body);
        body_view.Section.deinitSections(self.gpa, tool.call_sections);
        tool.call_sections = &.{};
        tool.call_folds.retain(self.gpa, tool.call_source, ToolResult.call_root);
        tool.highlight_gen = null;
        tool.streaming = call.streaming;
        if (!call.streaming) self.clearToolProgress(tool);
        tool.revision +%= 1;
        self.prunePartInput();
    }

    fn discardStream(self: *Transcript, text_bytes: u64, thinking_bytes: u64, calls: []const []const u8) void {
        for (calls) |call_id| self.removeDiscardedCall(call_id);
        var rem_text: usize = @intCast(@min(text_bytes, std.math.maxInt(usize)));
        var rem_thinking: usize = @intCast(@min(thinking_bytes, std.math.maxInt(usize)));
        var i = self.items.items.len;
        while ((rem_text > 0 or rem_thinking > 0) and i > 0) {
            i -= 1;
            switch (self.items.items[i]) {
                .assistant => |*reply| {
                    const buf = &reply.text;
                    if (rem_text == 0) continue;
                    const take = @min(rem_text, buf.items.len);
                    buf.shrinkRetainingCapacity(buf.items.len - take);
                    rem_text -= take;
                    if (buf.items.len == 0) {
                        buf.deinit(self.gpa);
                        _ = self.items.orderedRemove(i);
                        self.shiftPartInputOnRemove(i);
                    }
                    self.markChangedFrom(i);
                },
                .thinking => |*thinking| {
                    if (rem_thinking == 0) continue;
                    const take = @min(rem_thinking, thinking.text.items.len);
                    thinking.text.shrinkRetainingCapacity(thinking.text.items.len - take);
                    rem_thinking -= take;
                    if (thinking.text.items.len == 0) {
                        thinking.text.deinit(self.gpa);
                        _ = self.items.orderedRemove(i);
                        self.shiftPartInputOnRemove(i);
                    }
                    self.markChangedFrom(i);
                },
                .notice, .compaction, .aside, .display => continue,
                else => break,
            }
        }
        self.open_kind = null;
        self.release();
    }

    fn removeDiscardedCall(self: *Transcript, call_id: []const u8) void {
        var i = self.items.items.len;
        while (i > 0) {
            i -= 1;
            switch (self.items.items[i]) {
                .tool => |tool| if (std.mem.eql(u8, tool.id, call_id)) {
                    const removed = self.items.orderedRemove(i);
                    self.dropItem(removed);
                    self.tool_count -|= 1;
                    if (!self.staging) {
                        if (self.tool_action_hover) |*hover| {
                            if (hover.index == i) self.tool_action_hover = null else if (hover.index > i) {
                                hover.index -= 1;
                            }
                        }
                        if (self.opened) |*opened| {
                            if (opened.* == i) self.opened = null else if (opened.* > i) opened.* -= 1;
                        }
                    }
                    self.shiftPartInputOnRemove(i);
                    self.markChangedFrom(i);
                    return;
                },
                else => {},
            }
        }
    }

    /// Whether `event` appends new visible content to the transcript.
    /// Hidden thinking does not count.
    pub fn isOutput(self: *const Transcript, event: protocol.Message) bool {
        return switch (event) {
            .text_delta, .tool_result, .display, .post => true,
            .thinking_delta => self.thinking != .hidden,
            .reply => |reply| reply.text.len > 0 or (reply.thinking.len > 0 and self.thinking != .hidden),
            .response,
            .replay_started,
            .replay_ended,
            .messages_dropped,
            .user_message,
            .reply_started,
            .stream_discarded,
            .reply_finished,
            .tool_call,
            .tool_started,
            .tool_output,
            .tool_progress,
            .notice,
            .compaction,
            .surface_updated,
            .surface_removed,
            .session_updated,
            .selection,
            .models,
            .usage,
            .actions,
            .dialog_opened,
            .dialog_closed,
            .agent_started,
            .agent_updated,
            .agent_removed,
            .job_started,
            .job_ended,
            .job_removed,
            .vars,
            .attachment_providers,
            .agent_vars,
            .prompts_returned,
            .ui_options,
            .restart_pending,
            .restarting,
            .action_run,
            .action_cancel,
            => false,
        };
    }

    /// Steps the thinking display from hidden to collapsed to expanded, and
    /// back to hidden.
    pub fn cycleThinking(self: *Transcript) void {
        self.setThinking(switch (self.thinking) {
            .hidden => .collapsed,
            .collapsed => .expanded,
            .expanded => .hidden,
        });
    }

    /// Sets how thinking blocks show. Collapsed closes every block and
    /// expanded opens every block. Hidden blocks keep their state.
    pub fn setThinking(self: *Transcript, thinking: ThinkingDisplay) void {
        self.thinking = thinking;
        self.markAllChanged();
        if (thinking == .hidden) return;
        for (self.items.items) |*item| switch (item.*) {
            .thinking => |*block| block.open = thinking == .expanded,
            else => {},
        };
    }

    /// Whether `item` takes no rows.
    pub fn hides(self: *const Transcript, item: *const Item) bool {
        return switch (item.*) {
            .thinking => self.thinking == .hidden,
            .tool => |tool| tool.held == .hidden,
            else => false,
        };
    }

    /// Steps the tools display from coalesced to collapsed to expanded, and
    /// back to coalesced.
    pub fn cycleTools(self: *Transcript) void {
        self.setTools(switch (self.tools) {
            .coalesced => .collapsed,
            .collapsed => .expanded,
            .expanded => .coalesced,
        });
    }

    /// Sets the minimum number of consecutive completed calls required to
    /// collapse into a group when `tools` is `.coalesced`. Values below 2 clamp to 2.
    pub fn setToolGroupMin(self: *Transcript, min: u16) void {
        const clamped = @max(min, 2);
        if (self.tool_group_min == clamped) return;
        self.tool_group_min = clamped;
        for (self.items.items) |item| {
            if (item == .tool) item.tool.group_open = false;
        }
        self.markAllChanged();
    }

    /// Sets how tool calls show. Expanded opens every call. The others
    /// close every call, and coalesced also closes every group.
    pub fn setTools(self: *Transcript, tools: ToolsDisplay) void {
        self.tools = tools;
        self.markAllChanged();
        for (self.items.items) |*item| switch (item.*) {
            .tool => |tool| {
                tool.open = tools == .expanded;
                if (tools == .coalesced) {
                    tool.group_open = false;
                    if (tool.held == .running) tool.held = .none;
                }
            },
            else => {},
        };
        self.prunePartInput();
    }

    /// Returns the visible rows and nesting depth for each transcript item.
    pub fn places(self: *const Transcript, arena: std.mem.Allocator) std.mem.Allocator.Error![]const Place {
        const items = self.items.items;
        const out = try arena.alloc(Place, items.len);
        @memset(out, .{});
        if (self.tools == .coalesced) {
            var it = self.groups();
            while (it.next()) |entry| out[entry.head].group = entry.group;
        }
        const rows = try arena.alloc(struct { depth: u8, shown: bool }, items.len);
        var seen: std.StringHashMapUnmanaged(usize) = .empty;
        var group: ?Group = null;
        for (items, out, rows, 0..) |*item, *place, *row, index| {
            const tool = switch (item.*) {
                .tool => |tool| tool,
                .thinking => {
                    place.hidden = self.thinking == .hidden;
                    continue;
                },
                else => continue,
            };
            const pending = tool.held == .hidden;
            if (tool.parent) |parent| {
                row.* = .{ .depth = 0, .shown = !pending };
                if (seen.get(parent)) |at| {
                    const above = items[at].tool;
                    row.* = .{ .depth = rows[at].depth +| 1, .shown = rows[at].shown and above.open and !pending };
                    if (!pending) out[at].children += 1;
                }
                place.* = .{ .depth = row.depth, .hidden = !row.shown };
            } else {
                if (group) |known| if (index > known.last) {
                    group = null;
                };
                if (place.group) |heads| group = heads;
                const open = if (group) |known| known.open else true;
                row.* = .{ .depth = 0, .shown = open and !pending };
                if (place.group == null) place.* = .{ .depth = 0, .hidden = !row.shown };
            }
            try seen.put(arena, tool.id, index);
        }
        return out;
    }

    const GroupRange = struct { head: usize, group: Group };
    const Groups = struct {
        transcript: *const Transcript,
        tail: usize,
        index: usize = 0,

        fn next(self: *Groups) ?GroupRange {
            const items = self.transcript.items.items;
            const min_group: usize = @max(self.transcript.tool_group_min, 2);
            var head: ?usize = null;
            var last: usize = 0;
            var count: usize = 0;
            var open = false;
            while (self.index < self.tail) {
                const i = self.index;
                self.index += 1;
                const item = items[i];
                if (self.transcript.skipInGroup(item)) continue;
                if (item == .tool) {
                    const tool = item.tool;
                    if (tool.state != .running and (!tool.open or tool.group_open)) {
                        if (head == null) head = i;
                        last = i;
                        count += 1;
                        open = open or tool.group_open;
                        continue;
                    }
                }
                if (count >= min_group) break;
                head = null;
                count = 0;
                open = false;
            }
            const first = head orelse return null;
            if (count < min_group) return null;
            return .{ .head = first, .group = .{ .last = last, .open = open } };
        }
    };

    fn skipInGroup(self: *const Transcript, item: Item) bool {
        return switch (item) {
            .thinking => self.thinking == .hidden,
            .tool => |tool| tool.parent != null,
            else => false,
        };
    }

    /// Returns the last item index of the coalesced tool group starting at `head`, or null.
    pub fn groupLast(self: *const Transcript, head: usize) ?usize {
        var it = self.groups();
        while (it.next()) |entry| {
            if (entry.head == head) return entry.group.last;
        }
        return null;
    }

    fn groups(self: *const Transcript) Groups {
        const tail: usize = 3;
        const threshold: usize = tail + @max(self.tool_group_min, 2);
        const items = self.items.items;
        var result: Groups = .{ .transcript = self, .tail = items.len };
        if (!self.running) return result;
        var active = items.len;
        var shown: usize = 0;
        while (active > 0) {
            const item = items[active - 1];
            if (!self.skipInGroup(item)) {
                if (item != .tool) break;
                if (item.tool.held != .hidden) {
                    shown += 1;
                    if (shown == tail) result.tail = active - 1;
                }
            }
            active -= 1;
        }
        if (shown < threshold) result.tail = active;
        return result;
    }

    fn setGroupOpen(self: *Transcript, index: usize, change: enum { toggle, open }) void {
        if (self.tools != .coalesced) return;
        var it = self.groups();
        while (it.next()) |entry| {
            if (index < entry.head) return;
            if (index > entry.group.last) continue;
            const open = change == .open or !entry.group.open;
            for (entry.head..entry.group.last + 1) |i| self.markChanged(i);
            for (self.items.items[entry.head .. entry.group.last + 1]) |item| {
                if (item != .tool or item.tool.parent != null) continue;
                item.tool.group_open = open;
                if (!open) item.tool.open = false;
            }
            return;
        }
    }

    fn indexOfTool(self: *const Transcript, tool: *const ToolResult) ?usize {
        var index = self.items.items.len;
        while (index > 0) {
            index -= 1;
            switch (self.items.items[index]) {
                .tool => |item| if (item == tool) return index,
                else => {},
            }
        }
        return null;
    }

    /// Opens or closes the group of calls that the call at `index` heads.
    pub fn toggleGroup(self: *Transcript, index: usize) void {
        if (index >= self.items.items.len) return;
        switch (self.items.items[index]) {
            .tool => self.setGroupOpen(index, .toggle),
            else => {},
        }
    }

    /// Toggles an expandable transcript item.
    pub fn toggleItem(self: *Transcript, index: usize) void {
        if (index >= self.items.items.len) {
            return;
        }
        self.markChanged(index);
        switch (self.items.items[index]) {
            .tool => |tool| {
                if (!tool.open) self.setGroupOpen(index, .open);
                tool.open = !tool.open;
            },
            .user => |*user| if (user.from.len > 0) {
                user.open = !user.open;
            } else if (user.attachments.len > 0) {
                var any_closed = false;
                for (user.attachments) |att| {
                    if (!att.open) any_closed = true;
                }
                for (user.attachments) |*att| {
                    att.open = any_closed;
                }
                user.attachment_revision +%= 1;
                if (any_closed) self.highlightUserAttachments(index);
            },
            .thinking => |*thinking| thinking.open = !thinking.open,
            .aside => |*aside| if (aside.expandable()) {
                aside.open = !aside.open;
            },
            .display => |*disp| if (disp.expandable()) {
                disp.open = !disp.open;
            },
            else => {},
        }
        self.prunePartInput();
    }

    /// Toggles expansion of one reference attachment row on a user message.
    pub fn toggleUserAttachment(self: *Transcript, index: usize, att_index: usize) void {
        if (index >= self.items.items.len or self.items.items[index] != .user) return;
        const user = &self.items.items[index].user;
        if (att_index >= user.attachments.len) return;
        const att = &user.attachments[att_index];
        att.open = !att.open;
        if (att.open) self.highlightUserAttachments(index);
        user.attachment_revision +%= 1;
        self.markChanged(index);
    }

    /// Toggles raw underlying content inspection for one user attachment row.
    pub fn toggleUserAttachmentRaw(self: *Transcript, index: usize, att_index: usize) void {
        if (index >= self.items.items.len or self.items.items[index] != .user) return;
        const user = &self.items.items[index].user;
        if (att_index >= user.attachments.len) return;
        const att = &user.attachments[att_index];
        att.show_raw = !att.show_raw;
        att.scroll = 0;
        user.attachment_revision +%= 1;
        self.markChanged(index);
    }

    /// Toggles full-height display for one expanded user attachment row.
    pub fn toggleUserAttachmentFull(self: *Transcript, index: usize, att_index: usize) void {
        if (index >= self.items.items.len or self.items.items[index] != .user) return;
        const user = &self.items.items[index].user;
        if (att_index >= user.attachments.len) return;
        const att = &user.attachments[att_index];
        att.full = !att.full;
        user.attachment_revision +%= 1;
        self.markChanged(index);
    }

    /// Updates the scroll offset of one user attachment box. Returns true when changed.
    pub fn scrollUserAttachment(self: *Transcript, index: usize, att_index: usize, next: u32) bool {
        if (index >= self.items.items.len or self.items.items[index] != .user) return false;
        const user = &self.items.items[index].user;
        if (att_index >= user.attachments.len) return false;
        const att = &user.attachments[att_index];
        if (att.scroll == next) return false;
        att.scroll = next;
        user.attachment_revision +%= 1;
        self.markChanged(index);
        return true;
    }

    /// Triggers copy confirmation feedback for one user attachment row.
    pub fn markUserAttachmentCopied(self: *Transcript, index: usize, att_index: usize) void {
        if (index >= self.items.items.len or self.items.items[index] != .user) return;
        const user = &self.items.items[index].user;
        if (att_index >= user.attachments.len) return;
        const att = &user.attachments[att_index];
        for (self.items.items, 0..) |*item, i| {
            if (item.* != .user) continue;
            for (item.user.attachments, 0..) |*other, j| {
                if (i == index and j == att_index) continue;
                if (other.copied.clear()) {
                    item.user.attachment_revision +%= 1;
                    self.markChanged(i);
                }
            }
        }
        att.copied.trigger();
        user.attachment_revision +%= 1;
        self.markChanged(index);
    }

    /// Renders and highlights open non-image attachments for the user message at
    /// `index` whenever grammars load or advance generation. Safe to call during draw.
    pub fn highlightUserAttachments(self: *Transcript, index: usize) void {
        if (index >= self.items.items.len or self.items.items[index] != .user) return;
        const user = &self.items.items[index].user;
        const gen: u32 = if (self.languages) |langs| langs.generation else 0;
        var changed = false;
        for (user.attachments) |*att| {
            if (!att.open or att.is_image) continue;
            if (att.has_rendered and att.highlight_gen == gen) continue;
            const waiting = if (self.languages) |langs| langs.hasLoading() else false;
            const next = self.renderAttachment(att) catch continue;
            const still_loading = waiting or (if (self.languages) |langs| langs.hasLoading() else false);
            att.rendered.deinit(self.gpa);
            att.rendered = next;
            att.has_rendered = true;
            att.highlight_gen = if (still_loading) null else gen;
            changed = true;
        }
        if (changed) user.attachment_revision +%= 1;
    }

    fn renderAttachment(
        self: *Transcript,
        att: *const UserAttachment,
    ) std.mem.Allocator.Error!body_view.Rendered {
        if (att.body_source.len > 0) {
            return body_view.render(self.gpa, self.languages, att.body_source);
        }
        if (att.raw_text.len == 0) return .{};
        const mime = att.mime orelse ui_content.mime_plain;
        const entry: ui_content.Bundle.Entry = .{ .mime = mime, .value = .{ .text = att.raw_text } };
        const part: ui_content.Part = .{
            .file = if (att.path_only) null else att.file,
            .bundle = .{ .entries = &.{entry} },
        };
        return body_view.render(self.gpa, self.languages, &.{part});
    }

    /// Toggles full-height display on the tool call at `index`.
    pub fn toggleFull(self: *Transcript, index: usize) bool {
        if (index >= self.items.items.len) return false;
        switch (self.items.items[index]) {
            .tool => |tool| {
                tool.full = !tool.full;
                self.markChanged(index);
                return true;
            },
            else => return false,
        }
    }

    /// Marks `part` of the tool call at `index` as the most recently copied,
    /// clearing any other mark so only the newly clicked button animates.
    pub fn markToolCopied(self: *Transcript, index: usize, part: ToolResult.Part) void {
        if (index >= self.items.items.len or self.items.items[index] != .tool) return;
        const target = self.items.items[index].tool;
        for (self.items.items, 0..) |item, i| {
            if (item != .tool) continue;
            for (std.enums.values(ToolResult.Part)) |other| {
                if (item.tool == target and other == part) continue;
                if (item.tool.copied.getPtr(other).clear()) {
                    item.tool.revision +%= 1;
                    self.markChanged(i);
                }
            }
        }
        target.copied.getPtr(part).trigger();
        target.revision +%= 1;
        self.markChanged(index);
    }

    fn appendToolOutput(self: *Transcript, tool: *ToolResult, text: []const u8) void {
        tool.output.print(self.gpa, "{f}", .{std.unicode.fmtUtf8(text)}) catch return;
        tool.revision +%= 1;
        const kept = tool.output.items;
        if (kept.len <= 2 * ToolResult.max_kept) return;
        tool.output.replaceRangeAssumeCapacity(0, protocol.outputTail(kept, ToolResult.max_kept), &.{});
    }

    /// Marks the call row that started a background job as running (or already ended).
    pub fn startJob(
        self: *Transcript,
        call_id: []const u8,
        status: ?protocol.Job.Status,
        result: ui_content.Body,
        started_ms: ?i64,
        elapsed_ms: ?u64,
    ) void {
        if (call_id.len == 0) return;
        const tool = self.findToolResult(call_id) orelse return;
        tool.job_running = status == null;
        tool.job_started_ms = if (status == null) started_ms else null;
        tool.job_status = status;
        if (status != null) if (elapsed_ms) |ms| {
            tool.elapsed_ms = ms;
        };
        if (isRunning(tool)) self.addRunning(tool) else self.removeRunning(tool);
        const has_body = status != null and result.len > 0;
        if (has_body) self.setResult(tool, ui_content.dupeBody(self.gpa, result) catch &.{});
        tool.revision +%= 1;
        if (has_body) self.drainSyntaxNotice();
    }

    fn setToolProgress(self: *Transcript, tool: *ToolResult, text: []const u8, display: ui_content.Block) void {
        const next_text = if (text.len > 0) self.gpa.dupe(u8, text) catch return else "";
        const next_display = if (display.text.len > 0) display.dupe(self.gpa) catch {
            if (next_text.len > 0) self.gpa.free(next_text);
            return;
        } else ui_content.Block{};
        if (tool.progress.len > 0) self.gpa.free(tool.progress);
        tool.progress_display.deinit(self.gpa);
        tool.progress = next_text;
        tool.progress_display = next_display;
        tool.revision +%= 1;
    }

    fn clearToolProgress(self: *Transcript, tool: *ToolResult) void {
        if (tool.progress.len > 0) {
            self.gpa.free(tool.progress);
            tool.progress = "";
        }
        tool.progress_display.deinit(self.gpa);
        tool.progress_display = .{};
    }

    pub fn setAgentLine(self: *Transcript, call_id: []const u8, text: []const u8) !void {
        const tool = self.findToolResult(call_id) orelse return;
        if (std.mem.eql(u8, tool.agent_line, text)) return;
        const copy = try self.gpa.dupe(u8, text);
        if (tool.agent_line.len > 0) self.gpa.free(tool.agent_line);
        tool.agent_line = copy;
        tool.revision +%= 1;
    }

    pub fn takeToolActionClick(self: *Transcript) ?ToolActionClick {
        const click = self.tool_action_click orelse return null;
        self.tool_action_click = null;
        return click;
    }

    pub fn takePartActionClick(self: *Transcript) ?PartActionClick {
        const click = self.part_action_click orelse return null;
        self.part_action_click = null;
        return click;
    }

    pub fn takePartInputClick(self: *Transcript) ?PartInputClick {
        const click = self.part_input_click orelse return null;
        self.part_input_click = null;
        return click;
    }

    pub fn takeTabClick(self: *Transcript) ?TabClick {
        const click = self.tab_click orelse return null;
        self.tab_click = null;
        return click;
    }

    /// Returns the first visible `.tabs` section in the transcript, if any.
    pub fn primaryTabsSection(self: *const Transcript) ?struct { index: usize, section: body_view.Section } {
        for (0..self.items.items.len) |index| {
            for (self.sectionsOf(index)) |sections| {
                for (sections) |section| {
                    if (section.kind == .tabs and section.tabs.len > 0) {
                        return .{ .index = index, .section = section };
                    }
                }
            }
        }
        return null;
    }

    /// Switches the active tab of `container` in item `index` to `child`.
    /// Returns the outgoing and incoming tab keys when the selection changed.
    pub fn selectTab(self: *Transcript, index: usize, container: folding.Key, child: folding.Key) ?TabSwitch {
        if (index >= self.items.items.len) return null;
        for (self.sectionsOf(index), 0..) |sections, side| {
            for (sections) |section| {
                if (section.kind != .tabs or section.key != container) continue;
                var prev_tab: ?folding.Key = null;
                var has_child = false;
                for (section.tabs) |tab| {
                    if (tab.active) prev_tab = tab.key;
                    if (tab.key == child) has_child = true;
                }
                if (!has_child) return null;
                const outgoing = prev_tab orelse section.tabs[0].key;
                if (outgoing == child) return null;
                switch (self.items.items[index]) {
                    .tool => |tool| {
                        const tabs = if (side == 0) &tool.call_tabs else &tool.tabs;
                        tabs.set(self.gpa, container, child) catch return null;
                        tool.highlight_gen = null;
                        self.highlight(index);
                    },
                    .display => |*disp| {
                        if (disp.source.len == 0) return null;
                        disp.tabs.set(self.gpa, container, child) catch return null;
                        self.renderDisplay(disp, disp.source);
                    },
                    else => return null,
                }
                self.markChanged(index);
                self.prunePartInput();
                return .{ .prev_tab = outgoing, .next_tab = child };
            }
        }
        return null;
    }

    /// Saves the document scroll offset associated with a tab panel key.
    pub fn saveTabScroll(self: *Transcript, tab_key: folding.Key, row: u32) void {
        self.tab_scroll.put(self.gpa, tab_key, row) catch return;
    }

    /// Returns the saved document scroll offset for `tab_key`, or 0 if unset.
    pub fn tabScroll(self: *const Transcript, tab_key: folding.Key) u32 {
        return self.tab_scroll.get(tab_key) orelse 0;
    }

    /// Looks up the active `application/vnd.jig.input+json` spec at `(index, key)`.
    pub fn findPartInputSpec(self: *const Transcript, index: usize, key: folding.Key) ?ui_content.PartInput {
        for (self.sectionsOf(index)) |sections| {
            for (sections) |section| {
                if (section.kind == .input and section.key == key) return section.input;
            }
        }
        return null;
    }

    /// Reports whether an inline part input currently owns keyboard focus.
    pub fn hasFocusedPartInput(self: *const Transcript) bool {
        const pi = self.part_input orelse return false;
        return pi.focused and self.findPartInputSpec(pi.index, pi.key) != null;
    }

    /// Returns the draft editor state for the input at `(index, key)`, if active.
    pub fn partInputDraft(self: *const Transcript, index: usize, key: folding.Key) ?*const PartInput {
        const pi = &(self.part_input orelse return null);
        if (pi.index == index and pi.key == key) return pi;
        return null;
    }

    /// Returns a mutable pointer to the draft editor state for `(index, key)`, if active.
    pub fn partInputDraftMut(self: *Transcript, index: usize, key: folding.Key) ?*PartInput {
        const pi = &(self.part_input orelse return null);
        if (pi.index == index and pi.key == key) return pi;
        return null;
    }

    /// Reports whether the submit button for `(index, key)` is currently hovered.
    pub fn isPartInputHovered(self: *const Transcript, index: usize, key: folding.Key) bool {
        const hover = self.part_input_hover orelse return false;
        return hover.index == index and hover.key == key;
    }

    /// Updates which inline part input submit button is hovered, invalidating affected items.
    pub fn setPartInputHover(self: *Transcript, next: ?PartInputHover) bool {
        const same = if (self.part_input_hover) |prev|
            if (next) |cur| prev.eql(cur) else false
        else
            next == null;
        if (same) return false;
        if (self.part_input_hover) |prev| self.bumpItemRevision(prev.index);
        self.part_input_hover = next;
        if (next) |cur| self.bumpItemRevision(cur.index);
        return true;
    }

    /// Returns the submit confirmation animation state for `(index, key)`.
    pub fn partInputFeedback(self: *const Transcript, index: usize, key: folding.Key) CopyButton.Feedback {
        const fb = self.part_input_feedback orelse return .{};
        if (fb.index == index and fb.key == key) return fb.feedback;
        return .{};
    }

    /// Triggers the submit confirmation animation on `(index, key)`.
    pub fn triggerPartInputFeedback(self: *Transcript, index: usize, key: folding.Key) void {
        if (self.part_input_feedback) |*fb| {
            if (fb.index == index and fb.key == key) {
                fb.feedback.trigger();
                self.bumpItemRevision(index);
                return;
            }
            const prev_index = fb.index;
            self.part_input_feedback = null;
            self.bumpItemRevision(prev_index);
        }
        var feedback: CopyButton.Feedback = .{};
        feedback.trigger();
        self.part_input_feedback = .{ .index = index, .key = key, .feedback = feedback };
        self.bumpItemRevision(index);
    }

    /// Clears any active submit confirmation animation on inline part inputs.
    pub fn clearPartInputFeedback(self: *Transcript) void {
        const fb = self.part_input_feedback orelse return;
        self.part_input_feedback = null;
        self.bumpItemRevision(fb.index);
    }

    /// Focuses the inline part input at `(index, key)`, seeding its draft from `spec.value`.
    pub fn focusPartInput(self: *Transcript, index: usize, key: folding.Key) std.mem.Allocator.Error!void {
        const spec = self.findPartInputSpec(index, key) orelse return;
        if (self.part_input) |*pi| {
            if (pi.index == index and pi.key == key) {
                if (!pi.focused) {
                    pi.focused = true;
                    self.bumpItemRevision(index);
                }
                return;
            }
            const prev_index = pi.index;
            pi.deinit(self.gpa);
            self.part_input = null;
            self.bumpItemRevision(prev_index);
        }
        var editor: editors.Editor = .init(self.gpa);
        errdefer editor.deinit();
        const initial = spec.value orelse "";
        try insertNormalizedMultiline(self.gpa, &editor, initial);
        const synced: []const u8 = if (initial.len > 0) try self.gpa.dupe(u8, initial) else &.{};
        self.part_input = .{
            .index = index,
            .key = key,
            .editor = editor,
            .focused = true,
            .synced_value = synced,
        };
        self.bumpItemRevision(index);
    }

    /// Removes keyboard focus from the active inline part input without dropping its draft.
    pub fn blurPartInput(self: *Transcript) bool {
        const pi = &(self.part_input orelse return false);
        if (!pi.focused) return false;
        pi.focused = false;
        self.bumpItemRevision(pi.index);
        return true;
    }

    /// Clears the active inline part input's draft text and blurs it.
    pub fn clearPartInputDraft(self: *Transcript) void {
        const pi = &(self.part_input orelse return);
        pi.editor.clear();
        pi.focused = false;
        self.bumpItemRevision(pi.index);
    }

    /// Invalidates cached layout for the item at `index`.
    pub fn bumpItemRevision(self: *Transcript, index: usize) void {
        self.markChanged(index);
        if (index >= self.items.items.len) return;
        switch (self.items.items[index]) {
            .tool => |tool| tool.revision +%= 1,
            .display => |*disp| {
                self.display_revision +%= 1;
                disp.revision = self.display_revision;
            },
            else => {},
        }
    }

    pub fn bumpToolRevision(self: *Transcript, index: usize) void {
        self.markChanged(index);
        if (index < self.items.items.len and self.items.items[index] == .tool) {
            self.items.items[index].tool.revision +%= 1;
        }
    }

    pub fn setToolActionHover(self: *Transcript, next: ?ToolActionHover) bool {
        const same = if (self.tool_action_hover) |prev|
            if (next) |cur| prev.eql(cur) else false
        else
            next == null;
        if (same) return false;
        if (self.tool_action_hover) |prev| self.bumpToolRevision(prev.index);
        self.tool_action_hover = next;
        if (next) |cur| self.bumpToolRevision(cur.index);
        return true;
    }

    pub fn setActionHints(self: *Transcript, tool: *ToolResult, hints: []const ToolResult.ActionHint) !void {
        if (sameActionHints(tool.action_hints, hints)) return;
        const copy = try dupeActionHints(self.gpa, hints);
        freeActionHints(self.gpa, tool.action_hints);
        tool.action_hints = copy;
        if (!self.staging) if (self.tool_action_hover) |hover| {
            const items = self.items.items;
            const hovered = hover.index < items.len and items[hover.index] == .tool and items[hover.index].tool == tool;
            if (hovered and hover.action_index >= copy.len) self.tool_action_hover = null;
        };
        tool.revision +%= 1;
        self.markToolChanged(tool);
    }

    pub fn setJobProgress(self: *Transcript, call_id: []const u8, text: []const u8, display: ui_content.Block) void {
        if (call_id.len == 0) return;
        const tool = self.findToolResult(call_id) orelse return;
        if (!tool.job_running) return;
        self.setToolProgress(tool, text, display);
    }

    /// Settles a background job's call row when the job finishes.
    pub fn endJob(
        self: *Transcript,
        call_id: []const u8,
        status: protocol.Job.Status,
        result: ui_content.Body,
        elapsed_ms: ?u64,
    ) void {
        if (call_id.len == 0) return;
        const tool = self.findToolResult(call_id) orelse return;
        tool.job_running = false;
        tool.job_status = status;
        if (elapsed_ms) |ms| tool.elapsed_ms = ms;
        if (!isRunning(tool)) self.removeRunning(tool);
        if (result.len > 0) {
            self.setResult(tool, ui_content.dupeBody(self.gpa, result) catch &.{});
        } else if (tool.output.items.len > 0) {
            self.setJobPlain(tool, tool.output.items);
        }
        tool.output.clearAndFree(self.gpa);
        self.clearToolProgress(tool);
        tool.revision +%= 1;
        if (result.len > 0) self.drainSyntaxNotice();
    }

    /// Replaces the result that `tool` shows with `body`, and takes ownership of it.
    fn setResult(self: *Transcript, tool: *ToolResult, body: ui_content.Body) void {
        self.gpa.free(tool.pictures);
        tool.pictures = self.pictures(body) catch &.{};
        ui_content.deinitBody(self.gpa, tool.source);
        tool.source = self.keepBody(body);
        tool.folds.retain(self.gpa, tool.source, ToolResult.result_root);
        tool.tabs.retain(self.gpa, tool.source, ToolResult.result_root);
        tool.highlight_gen = null;
        body_view.Section.deinitSections(self.gpa, tool.sections);
        tool.sections = &.{};
        tool.expanded.deinit(self.gpa);
        tool.expanded = .{};
        if (tool.tokens.len > 0) self.gpa.free(tool.tokens);
        tool.tokens = &.{};
        tool.markdown = false;
        self.structure_generation +%= 1;
        self.prunePartInput();
    }

    fn setJobPlain(self: *Transcript, tool: *ToolResult, text: []const u8) void {
        const block = ui_content.Block.init(self.gpa, &.{.{ .text = text }}) catch return;
        self.setResult(tool, &.{});
        tool.expanded = block;
    }

    /// Finds the call with `call_id`, opens its enclosing tool group (if any)
    /// and the call row itself, and returns its item index.
    pub fn openCall(self: *Transcript, call_id: []const u8) ?usize {
        if (call_id.len == 0) return null;
        const tool = self.tools_by_id.get(call_id) orelse return null;
        const target = self.indexOfTool(tool) orelse return null;
        self.setGroupOpen(target, .open);
        tool.open = true;
        self.markChanged(target);
        return target;
    }

    pub fn callIndex(self: *const Transcript, call_id: []const u8) ?usize {
        if (call_id.len == 0) return null;
        const tool = self.tools_by_id.get(call_id) orelse return null;
        return self.indexOfTool(tool);
    }

    pub fn hasCall(self: *const Transcript, call_id: []const u8) bool {
        return call_id.len > 0 and self.tools_by_id.contains(call_id);
    }

    /// Returns the call with `call_id` for changing, and records the change.
    fn findToolResult(self: *Transcript, call_id: []const u8) ?*ToolResult {
        const tool = self.tools_by_id.get(call_id) orelse return null;
        self.markToolChanged(tool);
        return tool;
    }

    /// Records a change to the item at `index`.
    fn markChanged(self: *Transcript, index: usize) void {
        self.generation +%= 1;
        if (index < self.changed_generation.items.len) self.changed_generation.items[index] = self.generation;
    }

    fn markToolChanged(self: *Transcript, tool: *const ToolResult) void {
        if (self.indexOfTool(tool)) |index| self.markChanged(index) else self.generation +%= 1;
    }

    /// Records a change that affects every item.
    fn markAllChanged(self: *Transcript) void {
        self.generation +%= 1;
        self.all_changed_generation = self.generation;
    }

    /// Matches `changed_generation` to `items` after items were added or
    /// removed, and records a change to each item from `from` on.
    fn markChangedFrom(self: *Transcript, from: usize) void {
        self.generation +%= 1;
        self.structure_generation +%= 1;
        const known = self.changed_generation.items.len;
        self.changed_generation.resize(self.gpa, self.items.items.len) catch {
            self.changed_generation.clearRetainingCapacity();
            self.all_changed_generation = self.generation;
            return;
        };
        const start = @min(from, known, self.items.items.len);
        @memset(self.changed_generation.items[start..], self.generation);
    }

    /// Adds a tool call at `pos` in `items`. The transcript takes ownership
    /// of the call's data.
    pub fn insertTool(self: *Transcript, pos: usize, tool: ToolResult) std.mem.Allocator.Error!void {
        std.debug.assert(pos <= self.items.items.len);
        try insert_tool_tw.check(.items);
        try self.items.ensureUnusedCapacity(self.gpa, 1);
        try insert_tool_tw.check(.index);
        try self.tools_by_id.ensureUnusedCapacity(self.gpa, 1);
        try insert_tool_tw.check(.running);
        try self.running_tools.ensureTotalCapacity(self.gpa, self.tool_count + 1);
        try insert_tool_tw.check(.pool);
        const record = try self.tool_pool.create(self.gpa);
        record.* = tool;
        const entry = self.tools_by_id.getOrPutAssumeCapacity(record.id);
        entry.key_ptr.* = record.id;
        entry.value_ptr.* = record;
        if (isRunning(record)) self.running_tools.appendAssumeCapacity(record);
        self.items.insertAssumeCapacity(pos, .{ .tool = record });
        self.tool_count += 1;
        if (!self.staging) {
            if (self.tool_action_hover) |*hover| if (pos <= hover.index) {
                hover.index += 1;
            };
            if (self.opened) |*opened| if (pos <= opened.*) {
                opened.* += 1;
            };
        }
        self.shiftPartInputOnInsert(pos);
        self.markChangedFrom(pos);
    }

    /// Adds `item` at the end of `items`. The transcript takes ownership of it.
    pub fn appendItem(self: *Transcript, item: Item) std.mem.Allocator.Error!void {
        try self.items.append(self.gpa, item);
        self.markChangedFrom(self.items.items.len - 1);
    }

    /// Adds a tool call at the end of `items`.
    pub fn appendTool(self: *Transcript, tool: ToolResult) std.mem.Allocator.Error!void {
        return self.insertTool(self.items.items.len, tool);
    }

    /// Returns the next update time on the awake clock.
    pub fn present(self: *Transcript, now_ms: i64) std.mem.Allocator.Error!?i64 {
        for (self.running_tools.items) |tool| {
            if (tool.seen_ms != null) continue;
            try self.presented_tools.append(self.gpa, tool);
            tool.seen_ms = now_ms;
        }

        var next: ?i64 = null;
        var index: usize = 0;
        while (index < self.presented_tools.items.len) {
            const tool = self.presented_tools.items[index];
            if (tool.state != .running and tool.done_ms == null) tool.done_ms = now_ms;
            const shown = ToolResult.presentation(tool.seen_ms.?, tool.done_ms, now_ms, self.tools);
            if (shown.held != tool.held) {
                tool.held = shown.held;
                self.markToolChanged(tool);
            }

            if (shown.next) |at| next = @min(at, next orelse at);
            if (tool.done_ms != null and shown.held == .none) {
                _ = self.presented_tools.swapRemove(index);
            } else {
                index += 1;
            }
        }
        return next;
    }

    /// Marks already-running replayed calls as visible so `present` does not
    /// hide them behind the show delay after `replay_ended`.
    pub fn finishReplay(self: *Transcript, now_ms: i64) void {
        const settled = now_ms - ToolResult.show_delay_ms - ToolResult.min_running_ms;
        for (self.running_tools.items) |tool| {
            if (tool.seen_ms != null) continue;
            tool.seen_ms = settled;
            tool.held = .none;
        }
    }

    /// Returns the running tool calls and the calls with a running background
    /// job. Active foreground calls are ordered by `tool_started` arrival.
    pub fn runningTools(self: *const Transcript) []const *ToolResult {
        return self.running_tools.items;
    }

    /// Removes `item` from the transcript's indexes and frees its resources and images.
    fn dropItem(self: *Transcript, item: Item) void {
        const shown: []const images.Picture = switch (item) {
            .tool => |tool| tool.pictures,
            .display => |disp| disp.pictures,
            else => &.{},
        };
        for (shown) |picture| self.removeImage(picture.id);
        if (item == .user) for (item.user.pictures) |maybe| {
            if (maybe) |picture| self.removeImage(picture.id);
        };
        switch (item) {
            .tool => |tool| {
                if (self.tools_by_id.get(tool.id)) |found| {
                    if (found == tool) _ = self.tools_by_id.remove(tool.id);
                }
                self.removeRunning(tool);
                if (std.mem.findScalar(*ToolResult, self.presented_tools.items, tool)) |index| {
                    _ = self.presented_tools.swapRemove(index);
                }
                item.deinit(self.gpa);
                self.tool_pool.destroy(tool);
            },
            else => item.deinit(self.gpa),
        }
    }

    fn removeImage(self: *Transcript, id: u32) void {
        if (self.images.remove(self.gpa, id)) self.images.ids.release(id);
    }

    fn isRunning(tool: *const ToolResult) bool {
        return tool.state == .running or tool.job_running;
    }

    fn addRunning(self: *Transcript, tool: *ToolResult) void {
        if (std.mem.findScalar(*ToolResult, self.running_tools.items, tool) != null) return;
        std.debug.assert(self.running_tools.items.len < self.running_tools.capacity);
        self.running_tools.appendAssumeCapacity(tool);
    }

    fn removeRunning(self: *Transcript, tool: *ToolResult) void {
        if (std.mem.findScalar(*ToolResult, self.running_tools.items, tool)) |index| {
            _ = self.running_tools.orderedRemove(index);
        }
    }

    fn moveRunningToBack(self: *Transcript, tool: *ToolResult) void {
        const index = std.mem.findScalar(*ToolResult, self.running_tools.items, tool) orelse return;
        if (index + 1 == self.running_tools.items.len) return;
        _ = self.running_tools.orderedRemove(index);
        self.running_tools.appendAssumeCapacity(tool);
    }

    /// Entries that are not loaded. Ids are inclusive.
    pub const Gap = struct {
        from: u32,
        to: u32,
        /// The rows that the entries take, as an estimate.
        rows: u16,
        /// The core could not send the entries.
        failed: bool = false,

        /// The most ids in one gap, so that its rows fit the type.
        pub const max_ids = 1024;

        /// The row where the entry `id` starts, as an estimate.
        pub fn rowOf(self: Gap, id: u32) u16 {
            const count: u64 = self.to - self.from + 1;
            return @intCast(@min((id -| self.from) * @as(u64, self.rows) / count, self.rows));
        }

        /// The entry at `row`, as an estimate.
        pub fn entryAt(self: Gap, row: u32) u32 {
            const count: u64 = self.to - self.from + 1;
            return @min(self.to, self.from + @as(u32, @intCast(row * count / @max(self.rows, 1))));
        }
    };

    /// The entries to request for a gap. Ids are inclusive.
    pub const EntryRange = struct {
        /// Null to load the entries just before `to`.
        from: ?u32 = null,
        to: u32,
    };

    /// `removed` items at `index` became `inserted` items.
    pub const Splice = struct { index: usize, removed: usize, inserted: usize };

    pub const Thinking = struct {
        text: std.ArrayList(u8) = .empty,
        id: ?u32 = null,
        /// Whether it shows in full or as one short label.
        open: bool,
        /// When the reply started, in Unix milliseconds.
        time: i64 = 0,
    };

    pub const Reply = struct {
        text: std.ArrayList(u8) = .empty,
        id: ?u32 = null,
        /// When the reply started, in Unix milliseconds.
        time: i64 = 0,
    };

    pub const Aside = struct {
        label: []const u8,
        text: []const u8,
        id: ?u32 = null,
        time: i64 = 0,
        open: bool = false,

        pub const Parts = struct {
            header: []const u8,
            body: []const u8,
        };

        /// Splits `text` into its first line and trimmed body after it.
        pub fn parts(self: Aside) Parts {
            const nl = std.mem.findScalar(u8, self.text, '\n') orelse
                return .{ .header = self.text, .body = "" };
            const header = std.mem.trimEnd(u8, self.text[0..nl], "\r");
            const body = std.mem.trimStart(u8, self.text[nl + 1 ..], "\r\n");
            return .{ .header = header, .body = body };
        }

        pub fn expandable(self: Aside) bool {
            return self.parts().body.len > 0;
        }
    };

    /// Deferred content that a part of a surface showed before an update.
    const Render = struct { key: folding.Key, id: []const u8 };

    pub const Display = struct {
        title: ui_content.Block = .{},
        renders: []const Render = &.{},
        expanded: ui_content.Block = .{},
        tokens: []const ?syntax.Kind = &.{},
        markdown: bool = false,
        sections: []const body_view.Section = &.{},
        folds: folding.Folds = .empty,
        tabs: folding.Tabs = .empty,
        /// The body, kept while a part of it folds or contains tabs.
        source: ui_content.Body = &.{},
        /// Differs for each rendering of a display in the transcript.
        revision: u32 = 0,
        pictures: []const images.Picture = &.{},
        id: ?u32 = null,
        time: i64 = 0,
        open: bool = true,

        pub fn expandable(self: Display) bool {
            return self.pictures.len > 0 or self.expanded.text.len > 0 or self.sections.len > 0;
        }
    };

    pub const Item = union(enum) {
        user: User,
        assistant: Reply,
        thinking: Thinking,
        tool: *ToolResult,
        notice: protocol.Notice,
        compaction: protocol.Compaction,
        /// A posted aside outside the user/assistant conversation.
        aside: Aside,
        /// User-facing visual or rich content displayed inline in the transcript.
        display: Display,
        gap: Gap,

        /// Whether the item is a prompt from the user.
        pub fn isUserPrompt(self: Item) bool {
            return self == .user and self.user.from.len == 0;
        }

        /// The id of the entry that the item shows, or null when the core
        /// cannot send the item again.
        pub fn entryId(self: Item) ?u32 {
            return switch (self) {
                .tool => |tool| tool.entry,
                .notice, .gap => null,
                inline else => |payload| payload.id,
            };
        }

        fn deinit(self: Item, gpa: std.mem.Allocator) void {
            switch (self) {
                .user => |user| {
                    gpa.free(user.text);
                    gpa.free(user.from);
                    gpa.free(user.pictures);
                    if (user.image_ranges.len > 0) gpa.free(user.image_ranges);
                    freeUserAttachments(gpa, user.attachments);
                },
                .assistant => |reply| gpa.free(reply.text.allocatedSlice()),
                .thinking => |thinking| gpa.free(thinking.text.allocatedSlice()),
                .tool => |tool| {
                    gpa.free(tool.id);
                    if (tool.parent) |parent| gpa.free(parent);
                    gpa.free(tool.name);
                    if (tool.icon) |icon| gpa.free(icon);
                    freeActions(gpa, tool.actions);
                    tool.call.deinit(gpa);
                    tool.call_expanded.deinit(gpa);
                    if (tool.call_tokens.len > 0) gpa.free(tool.call_tokens);
                    body_view.Section.deinitSections(gpa, tool.call_sections);
                    tool.call_folds.deinit(gpa);
                    tool.call_tabs.deinit(gpa);
                    body_view.Section.deinitSections(gpa, tool.sections);
                    tool.folds.deinit(gpa);
                    tool.tabs.deinit(gpa);
                    ui_content.deinitBody(gpa, tool.call_source);
                    ui_content.deinitBody(gpa, tool.source);
                    tool.summary.deinit(gpa);
                    tool.expanded.deinit(gpa);
                    if (tool.progress.len > 0) gpa.free(tool.progress);
                    tool.progress_display.deinit(gpa);
                    if (tool.tokens.len > 0) gpa.free(tool.tokens);
                    if (tool.agent_line.len > 0) gpa.free(tool.agent_line);
                    freeActionHints(gpa, tool.action_hints);
                    gpa.free(tool.pictures);
                    gpa.free(tool.output.allocatedSlice());
                },
                .notice => |notice| notice.content.deinit(gpa),
                .compaction, .gap => {},
                .aside => |aside| {
                    gpa.free(aside.label);
                    gpa.free(aside.text);
                },
                .display => |disp| {
                    disp.title.deinit(gpa);
                    owned.deinit(gpa, disp.renders);
                    disp.expanded.deinit(gpa);
                    body_view.Section.deinitSections(gpa, disp.sections);
                    var folds = disp.folds;
                    folds.deinit(gpa);
                    var tabs = disp.tabs;
                    tabs.deinit(gpa);
                    ui_content.deinitBody(gpa, disp.source);
                    if (disp.tokens.len > 0) gpa.free(disp.tokens);
                    gpa.free(disp.pictures);
                },
            }
        }
    };
};

fn freeActions(gpa: std.mem.Allocator, actions: []const protocol.Action) void {
    owned.deinit(gpa, actions);
}

fn freeActionHints(gpa: std.mem.Allocator, hints: []const ToolResult.ActionHint) void {
    for (hints) |hint| {
        gpa.free(hint.name);
        gpa.free(hint.label);
        if (hint.key.len > 0) gpa.free(hint.key);
    }
    gpa.free(hints);
}

fn sameActionHints(a: []const ToolResult.ActionHint, b: []const ToolResult.ActionHint) bool {
    if (a.len != b.len) return false;
    for (a, b) |left, right| {
        if (!std.mem.eql(u8, left.name, right.name)) return false;
        if (!std.mem.eql(u8, left.label, right.label)) return false;
        if (!std.mem.eql(u8, left.key, right.key)) return false;
    }
    return true;
}

fn dupeActionHints(
    gpa: std.mem.Allocator,
    hints: []const ToolResult.ActionHint,
) std.mem.Allocator.Error![]const ToolResult.ActionHint {
    if (hints.len == 0) return &.{};
    const out = try gpa.alloc(ToolResult.ActionHint, hints.len);
    var built: usize = 0;
    errdefer {
        for (out[0..built]) |hint| {
            gpa.free(hint.name);
            gpa.free(hint.label);
            if (hint.key.len > 0) gpa.free(hint.key);
        }
        gpa.free(out);
    }
    for (hints, out) |hint, *dst| {
        const name = try gpa.dupe(u8, hint.name);
        errdefer gpa.free(name);
        const label = try gpa.dupe(u8, hint.label);
        errdefer gpa.free(label);
        const key: []const u8 = if (hint.key.len > 0) try gpa.dupe(u8, hint.key) else "";
        dst.* = .{ .name = name, .label = label, .key = key };
        built += 1;
    }
    return out;
}

const testing = std.testing;

fn makeCall(gpa: std.mem.Allocator, id: []const u8) !protocol.Message {
    return .{
        .tool_call = .{
            .call_id = try gpa.dupe(u8, id),
            .name = try gpa.dupe(u8, "bash"),
            .summary = try .init(gpa, &.{.{ .text = id }}),
        },
    };
}

fn makeResult(
    gpa: std.mem.Allocator,
    id: []const u8,
    summary: []const u8,
    expanded: []const u8,
    is_error: bool,
) !protocol.Message {
    const body = if (expanded.len > 0)
        try ui_content.dupeBody(gpa, &.{.{
            .bundle = .{ .entries = &.{.{ .mime = ui_content.mime_plain, .value = .{ .text = expanded } }} },
        }})
    else
        &.{};
    return .{ .tool_result = .{
        .call_id = try gpa.dupe(u8, id),
        .is_error = is_error,
        .summary = try .init(gpa, &.{.{ .text = summary }}),
        .body = body,
        .time = 0,
    } };
}

test "a reply's items and a call's result keep the times that the core sent" {
    const gpa = testing.allocator;
    var transcript: Transcript = .init(gpa);
    defer transcript.deinit();
    transcript.apply(.{ .reply_started = .{ .time = 20 } });
    transcript.apply(.{ .thinking_delta = try gpa.dupe(u8, "hm") });
    transcript.apply(.{ .text_delta = try gpa.dupe(u8, "ok") });
    transcript.apply(try makeCall(gpa, "a"));
    var result = try makeResult(gpa, "a", "done", "", false);
    result.tool_result.time = 30;
    transcript.apply(result);
    transcript.apply(.{ .reply_started = .{ .time = 40 } });
    transcript.apply(.{ .text_delta = try gpa.dupe(u8, "end") });

    const items = transcript.items.items;
    try testing.expectEqual(20, items[0].thinking.time);
    try testing.expectEqual(20, items[1].assistant.time);
    try testing.expectEqual(30, items[2].tool.ended_ms.?);
    try testing.expectEqual(40, items[3].assistant.time);
}

test "consecutive replies separated only by reply_started stay distinct and flush held asides" {
    const gpa = testing.allocator;
    var transcript: Transcript = .init(gpa);
    defer transcript.deinit();
    transcript.setRunning(true);

    transcript.apply(.{ .reply_started = .{ .time = 10 } });
    transcript.apply(.{ .text_delta = try gpa.dupe(u8, "first reply.") });
    transcript.apply(.{ .post = .{
        .name = try gpa.dupe(u8, "agent.spawn"),
        .text = try gpa.dupe(u8, "agent 4 finished"),
        .origin = .jig,
        .time = 0,
    } });
    transcript.apply(.{ .reply_started = .{ .time = 20 } });
    transcript.apply(.{ .text_delta = try gpa.dupe(u8, "second reply.") });
    transcript.apply(.{ .reply_started = .{ .time = 30 } });
    transcript.apply(.{ .text_delta = try gpa.dupe(u8, "third reply.") });
    transcript.setRunning(false);

    const items = transcript.items.items;
    try testing.expectEqual(@as(usize, 4), items.len);
    try testing.expectEqualStrings("first reply.", items[0].assistant.text.items);
    try testing.expectEqual(10, items[0].assistant.time);
    try testing.expectEqualStrings("agent 4 finished", items[1].aside.text);
    try testing.expectEqualStrings("second reply.", items[2].assistant.text.items);
    try testing.expectEqual(20, items[2].assistant.time);
    try testing.expectEqualStrings("third reply.", items[3].assistant.text.items);
    try testing.expectEqual(30, items[3].assistant.time);
}

test "a call's result keeps its PNG images, and clearing the transcript drops them" {
    const gpa = testing.allocator;
    var transcript: Transcript = .init(gpa);
    defer transcript.deinit();
    transcript.apply(try makeCall(gpa, "a"));
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    var result = try makeResult(gpa, "a", "done", "", false);
    result.tool_result.body = try ui_content.dupeBody(gpa, &.{
        try ui_content.imagePart(arena_state.allocator(), images.mime_png, images.test_png, "shot.png"),
    });
    transcript.apply(result);

    const tool = transcript.items.items[0].tool;
    try testing.expectEqual(@as(usize, 0), tool.expanded.text.len);
    transcript.highlight(0);
    try testing.expectEqualStrings("shot.png", tool.expanded.text);
    try testing.expectEqual(1, tool.pictures.len);
    try testing.expectEqual(2, tool.pictures[0].width);
    try testing.expectEqual(3, tool.pictures[0].height);
    try testing.expectEqualStrings(images.test_png, transcript.images.get(tool.pictures[0].id).?);

    transcript.clear();
    try testing.expectEqual(null, transcript.images.get(1));
}

test "text deltas join one assistant item" {
    const gpa = testing.allocator;
    var transcript: Transcript = .init(gpa);
    defer transcript.deinit();

    transcript.apply(.{ .text_delta = try gpa.dupe(u8, "po") });
    transcript.apply(.{ .text_delta = try gpa.dupe(u8, "ng") });

    try testing.expectEqual(@as(usize, 1), transcript.items.items.len);
    try testing.expectEqualStrings("pong", transcript.items.items[0].assistant.text.items);
}

test "nested calls go after their parent call while other items append at the end" {
    const gpa = testing.allocator;
    var transcript: Transcript = .init(gpa);
    defer transcript.deinit();

    transcript.apply(try makeCall(gpa, "a"));
    transcript.apply(try makeCall(gpa, "b"));
    var first = try makeCall(gpa, "a/1");
    first.tool_call.parent = try gpa.dupe(u8, "a");
    transcript.apply(first);
    var second = try makeCall(gpa, "a/2");
    second.tool_call.parent = try gpa.dupe(u8, "a");
    transcript.apply(second);
    var lost = try makeCall(gpa, "x/1");
    lost.tool_call.parent = try gpa.dupe(u8, "x");
    transcript.apply(lost);
    transcript.apply(.{ .text_delta = try gpa.dupe(u8, "done") });

    const items = transcript.items.items;
    try testing.expectEqual(6, items.len);
    try testing.expectEqualStrings("a", items[0].tool.id);
    try testing.expectEqualStrings("a/1", items[1].tool.id);
    try testing.expectEqualStrings("a", items[1].tool.parent.?);
    try testing.expectEqualStrings("a/2", items[2].tool.id);
    try testing.expectEqualStrings("b", items[3].tool.id);
    try testing.expectEqualStrings("x/1", items[4].tool.id);
    try testing.expectEqualStrings("done", items[5].assistant.text.items);
}

fn expectRunning(transcript: *const Transcript, ids: []const []const u8) !void {
    const running = transcript.runningTools();
    try testing.expectEqual(ids.len, running.len);
    for (running, ids) |tool, id| try testing.expectEqualStrings(id, tool.id);
}

test "the transcript lists running calls and calls with a running background job" {
    const gpa = testing.allocator;
    var transcript: Transcript = .init(gpa);
    defer transcript.deinit();

    transcript.apply(try makeCall(gpa, "a"));
    transcript.apply(.{ .text_delta = try gpa.dupe(u8, "text") });
    transcript.apply(try makeCall(gpa, "b"));
    transcript.apply(try nestedCall(gpa, "a/1", "a"));
    try expectRunning(&transcript, &.{ "a", "b", "a/1" });

    transcript.apply(try makeResult(gpa, "a", "done", "", false));
    try expectRunning(&transcript, &.{ "b", "a/1" });

    transcript.startJob("b", null, &.{}, 500, null);
    try testing.expectEqual(@as(?i64, 500), transcript.findToolResult("b").?.runningStartedMs());
    transcript.apply(try makeResult(gpa, "b", "started", "", false));
    try expectRunning(&transcript, &.{ "b", "a/1" });
    transcript.endJob("b", .completed, &.{}, 2350);
    try expectRunning(&transcript, &.{"a/1"});
    try testing.expectEqual(@as(?u64, 2350), transcript.findToolResult("b").?.elapsed_ms);

    transcript.startJob("a", .completed, &.{}, 500, 4100);
    try testing.expectEqual(@as(?u64, 4100), transcript.findToolResult("a").?.elapsed_ms);

    transcript.clear();
    try expectRunning(&transcript, &.{});
}

fn nestedCall(gpa: std.mem.Allocator, id: []const u8, parent: ?[]const u8) !protocol.Message {
    var call = try makeCall(gpa, id);
    call.tool_call.parent = if (parent) |name| try gpa.dupe(u8, name) else null;
    return call;
}

test "nested calls nest under the call that they run inside" {
    const gpa = testing.allocator;
    var transcript: Transcript = .init(gpa);
    defer transcript.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    try testing.expectEqual(0, (try transcript.places(arena)).len);
    transcript.apply(try nestedCall(gpa, "a", null));
    transcript.apply(try nestedCall(gpa, "a/1", "a"));
    transcript.apply(try nestedCall(gpa, "a/1/x", "a/1"));
    transcript.apply(try nestedCall(gpa, "a/2", "a"));
    transcript.apply(.{ .text_delta = try gpa.dupe(u8, "done") });

    // a/2 goes after a/1's subtree, not between a/1 and a/1/x.
    try testing.expectEqualStrings("a/1/x", transcript.items.items[2].tool.id);
    try testing.expectEqualStrings("a/2", transcript.items.items[3].tool.id);

    // a, a/1, a/1/x, a/2, done: the calls of a closed call do not show,
    // and each parent records its direct nested call count.
    try testing.expectEqualSlices(Place, &.{
        .{ .children = 2 },
        .{ .depth = 1, .hidden = true, .children = 1 },
        .{ .depth = 2, .hidden = true },
        .{ .depth = 1, .hidden = true },
        .{},
    }, try transcript.places(arena));
    transcript.toggleItem(0);
    transcript.toggleItem(1);
    try testing.expectEqualSlices(
        Place,
        &.{ .{ .children = 2 }, .{ .depth = 1, .children = 1 }, .{ .depth = 2 }, .{ .depth = 1 }, .{} },
        try transcript.places(arena),
    );
}

test "nested calls arriving after assistant text for a coalesced parent stay nested and hidden" {
    const gpa = testing.allocator;
    var transcript: Transcript = .init(gpa);
    defer transcript.deinit();
    transcript.setToolGroupMin(2);
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    transcript.apply(try nestedCall(gpa, "l1", null));
    transcript.apply(try makeResult(gpa, "l1", "ok", "ok", false));
    transcript.apply(try nestedCall(gpa, "l2", null));
    transcript.apply(try makeResult(gpa, "l2", "ok", "ok", false));
    transcript.apply(.{ .text_delta = try gpa.dupe(u8, "running in background") });
    transcript.apply(try nestedCall(gpa, "l2/1", "l2"));
    transcript.apply(try nestedCall(gpa, "s/1/r1", "l2/1"));

    // Order is l1, l2, l2/1, s/1/r1, text.
    try testing.expectEqualStrings("l2/1", transcript.items.items[2].tool.id);
    try testing.expectEqualStrings("s/1/r1", transcript.items.items[3].tool.id);
    // While coalesced and closed, nested calls stay hidden under l2 instead of showing at top level.
    try testing.expectEqualSlices(Place, &.{
        .{ .group = .{ .last = 1, .open = false } },
        .{ .hidden = true, .children = 1 },
        .{ .depth = 1, .hidden = true, .children = 1 },
        .{ .depth = 2, .hidden = true },
        .{},
    }, try transcript.places(arena));
}

test "nested calls arriving during streaming do not split assistant text, thinking, or release held asides" {
    const gpa = testing.allocator;
    var transcript: Transcript = .init(gpa);
    defer transcript.deinit();

    transcript.setRunning(true);
    transcript.apply(try nestedCall(gpa, "l1", null));

    transcript.apply(.{ .thinking_delta = try gpa.dupe(u8, "plan ") });
    transcript.apply(try nestedCall(gpa, "l1/1", "l1"));
    transcript.apply(.{ .thinking_delta = try gpa.dupe(u8, "more") });

    transcript.apply(.{ .text_delta = try gpa.dupe(u8, "finished (`ef43480") });
    transcript.apply(.{ .notice = try .initPlain(gpa, .info, "aside") });
    transcript.apply(try nestedCall(gpa, "l1/2", "l1"));
    transcript.apply(.{ .text_delta = try gpa.dupe(u8, "9`, `ok`)") });

    // Order before run ends: l1, l1/1, l1/2, thinking, assistant (notice still held).
    try testing.expectEqual(@as(usize, 5), transcript.items.items.len);
    try testing.expectEqualStrings("plan more", transcript.items.items[3].thinking.text.items);
    try testing.expectEqualStrings("finished (`ef434809`, `ok`)", transcript.items.items[4].assistant.text.items);

    transcript.setRunning(false);
    try testing.expectEqual(@as(usize, 6), transcript.items.items.len);
    try testing.expectEqualStrings("aside", transcript.items.items[5].notice.text());
}

test "events and visible replies split tool groups" {
    const gpa = testing.allocator;
    var transcript: Transcript = .init(gpa);
    defer transcript.deinit();
    transcript.setToolGroupMin(2);
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    transcript.apply(.{ .text_delta = try gpa.dupe(u8, "one") });
    for ([_][]const u8{ "a", "b" }) |id| {
        transcript.apply(try makeCall(gpa, id));
        transcript.apply(try makeResult(gpa, id, "ok", "ok", false));
    }
    transcript.apply(.{ .post = .{
        .name = try gpa.dupe(u8, "bash"),
        .text = try gpa.dupe(u8, "job 1 ended"),
        .origin = .jig,
        .time = 0,
    } });
    transcript.apply(try makeCall(gpa, "c"));
    transcript.apply(try makeResult(gpa, "c", "ok", "ok", false));
    transcript.apply(.{ .text_delta = try gpa.dupe(u8, "two") });
    transcript.apply(try makeCall(gpa, "d"));
    transcript.apply(try makeResult(gpa, "d", "ok", "ok", false));
    transcript.apply(.{ .thinking_delta = try gpa.dupe(u8, "hm") });
    transcript.apply(try makeCall(gpa, "e"));
    transcript.apply(try makeResult(gpa, "e", "ok", "ok", false));
    transcript.apply(.{ .text_delta = try gpa.dupe(u8, "three") });
    transcript.apply(try makeCall(gpa, "f"));
    transcript.apply(try makeResult(gpa, "f", "ok", "ok", false));

    // one, a, b, event, c, two, d, thinking, e, three, f
    try testing.expectEqualSlices(Place, &.{
        .{},
        .{ .group = .{ .last = 2 } },
        .{ .hidden = true },
        .{},
        .{},
        .{},
        .{ .group = .{ .last = 8 } },
        .{ .hidden = true },
        .{ .hidden = true },
        .{},
        .{},
    }, try transcript.places(arena));

    transcript.toggleGroup(1);
    const open = try transcript.places(arena);
    try testing.expectEqual(Place{ .group = .{ .last = 2, .open = true } }, open[1]);
    try testing.expectEqual(Place{}, open[2]);
    try testing.expectEqual(Place{}, open[4]);

    transcript.setTools(.collapsed);
    for (try transcript.places(arena), transcript.items.items) |place, item| {
        try testing.expectEqual(item == .thinking, place.hidden);
        try testing.expectEqual(null, place.group);
    }
}

test "thinking deltas join their own item" {
    const gpa = testing.allocator;
    var transcript: Transcript = .init(gpa);
    defer transcript.deinit();

    transcript.apply(.{ .thinking_delta = try gpa.dupe(u8, "th") });
    transcript.apply(.{ .thinking_delta = try gpa.dupe(u8, "ink") });
    try testing.expectEqualStrings("think", transcript.items.items[0].thinking.text.items);

    transcript.apply(.{ .text_delta = try gpa.dupe(u8, "answer") });
    try testing.expectEqual(@as(usize, 2), transcript.items.items.len);
    try testing.expectEqualStrings("answer", transcript.items.items[1].assistant.text.items);
}

test "the thinking display sets every block and the blocks to come, and a click toggles one" {
    const gpa = testing.allocator;
    var transcript: Transcript = .init(gpa);
    defer transcript.deinit();

    transcript.apply(.{ .thinking_delta = try gpa.dupe(u8, "one") });
    transcript.apply(.{ .text_delta = try gpa.dupe(u8, "answer") });
    transcript.apply(.{ .thinking_delta = try gpa.dupe(u8, "two") });
    const items = transcript.items.items;
    try testing.expectEqual(ThinkingDisplay.hidden, transcript.thinking);

    transcript.cycleThinking();
    try testing.expectEqual(ThinkingDisplay.collapsed, transcript.thinking);
    try testing.expect(!items[0].thinking.open and !items[2].thinking.open);
    transcript.toggleItem(0);
    try testing.expect(items[0].thinking.open and !items[2].thinking.open);

    transcript.cycleThinking();
    try testing.expectEqual(ThinkingDisplay.expanded, transcript.thinking);
    try testing.expect(items[0].thinking.open and items[2].thinking.open);
    transcript.toggleItem(2);
    try testing.expect(!items[2].thinking.open);

    transcript.apply(.{ .text_delta = try gpa.dupe(u8, "more") });
    transcript.apply(.{ .thinking_delta = try gpa.dupe(u8, "three") });
    try testing.expect(transcript.items.items[4].thinking.open);

    transcript.cycleThinking();
    try testing.expectEqual(ThinkingDisplay.hidden, transcript.thinking);
    transcript.setThinking(.collapsed);
    for (transcript.items.items) |item| if (item == .thinking) try testing.expect(!item.thinking.open);
}

test "a tool result finds its call and sets the state" {
    const gpa = testing.allocator;
    var transcript: Transcript = .init(gpa);
    defer transcript.deinit();

    transcript.apply(try makeCall(gpa, "call-1"));
    transcript.apply(try makeResult(gpa, "call-1", "exit 0", "output", false));

    try testing.expectEqual(@as(usize, 1), transcript.items.items.len);
    const tool = transcript.items.items[0].tool;
    try testing.expectEqual(State.ok, tool.state);
    try testing.expectEqualStrings("call-1", tool.call.text);
    try testing.expectEqualStrings("bash", tool.name);
    try testing.expectEqualStrings("exit 0", tool.summary.text);
    try testing.expectEqual(@as(usize, 0), tool.expanded.text.len);
    transcript.highlight(0);
    try testing.expectEqualStrings("output", tool.expanded.text);
    try testing.expect(!tool.open);
}

test "tool start keeps start time and actions until result or frees strings if unmatched" {
    const gpa = testing.allocator;
    var transcript: Transcript = .init(gpa);
    defer transcript.deinit();

    transcript.apply(try makeCall(gpa, "call-1"));
    try testing.expectEqual(null, transcript.items.items[0].tool.started_ms);
    const actions = try gpa.alloc(protocol.Action, 1);
    actions[0] = .{ .name = try gpa.dupe(u8, "stop"), .label = try gpa.dupe(u8, "Stop") };
    transcript.apply(
        .{ .tool_started = .{ .call_id = try gpa.dupe(u8, "call-1"), .started_ms = 1000, .actions = actions } },
    );
    const tool = transcript.items.items[0].tool;
    try testing.expectEqual(@as(?i64, 1000), tool.started_ms);
    try testing.expectEqualStrings("stop", tool.actions[0].name);

    transcript.apply(try makeResult(gpa, "call-1", "done", "out", false));
    try testing.expectEqual(0, transcript.items.items[0].tool.actions.len);

    transcript.apply(
        .{
            .tool_started = .{
                .call_id = try gpa.dupe(u8, "gone"),
                .started_ms = 1,
                .actions = try gpa.alloc(protocol.Action, 0),
            },
        },
    );
}

fn makeOutput(gpa: std.mem.Allocator, id: []const u8, text: []const u8) !protocol.Message {
    return .{ .tool_output = .{ .call_id = try gpa.dupe(u8, id), .text = try gpa.dupe(u8, text) } };
}

test "the output of a running call grows until its result, which shows from its top" {
    const gpa = testing.allocator;
    var transcript: Transcript = .init(gpa);
    defer transcript.deinit();

    transcript.apply(try makeCall(gpa, "call-1"));
    const tool = transcript.items.items[0].tool;
    try testing.expectEqual(std.math.maxInt(u32), tool.scroll);
    transcript.apply(try makeOutput(gpa, "call-1", "one\n"));
    transcript.apply(try makeOutput(gpa, "call-1", "bad \xff\n"));
    transcript.apply(try makeOutput(gpa, "other", "lost\n"));
    try testing.expectEqualStrings("one\nbad \u{fffd}\n", tool.output.items);
    try testing.expectEqual(2, tool.revision);

    transcript.apply(try makeResult(gpa, "call-1", "done", "out", false));
    try testing.expectEqual(3, tool.revision);
    try testing.expectEqual(0, tool.output.items.len);
    try testing.expectEqual(0, tool.scroll);
    transcript.apply(try makeOutput(gpa, "call-1", "late\n"));
    try testing.expectEqual(0, tool.output.items.len);
}

test "the output of a running call keeps its last lines" {
    const gpa = testing.allocator;
    var transcript: Transcript = .init(gpa);
    defer transcript.deinit();

    transcript.apply(try makeCall(gpa, "call-1"));
    var line: [1000]u8 = undefined;
    for (0..250) |number| {
        transcript.apply(try makeOutput(gpa, "call-1", try std.mem.print(&line, "{d:0>999}\n", .{number})));
    }
    const output = transcript.items.items[0].tool.output.items;
    try testing.expect(output.len <= 100 * 1024);
    try testing.expect(output.len >= 50 * 1024);
    try testing.expectEqual(0, output.len % line.len);
    try testing.expectStringEndsWith(output, "249\n");

    // A single line longer than 2 * max_kept without newlines trims on a UTF-8 boundary without emptying.
    transcript.apply(try makeCall(gpa, "call-2"));
    const chunk = try gpa.alloc(u8, 60 * 1024);
    defer gpa.free(chunk);
    for (0..chunk.len / 2) |i| {
        chunk[2 * i] = 0xc3;
        chunk[2 * i + 1] = 0xa9; // "é"
    }
    transcript.apply(try makeOutput(gpa, "call-2", chunk));
    transcript.apply(try makeOutput(gpa, "call-2", chunk));
    const single = transcript.items.items[1].tool.output.items;
    try testing.expect(single.len >= 50 * 1024 - 4);
    try testing.expect(single.len <= 50 * 1024);
    try testing.expect(std.unicode.utf8ValidateSlice(single));
}

test "an event is a separate item, with its source" {
    const gpa = testing.allocator;
    var transcript: Transcript = .init(gpa);
    defer transcript.deinit();

    transcript.apply(.{ .text_delta = try gpa.dupe(u8, "working") });
    transcript.apply(.{ .post = .{
        .name = try gpa.dupe(u8, "bash"),
        .text = try gpa.dupe(u8, "job 1 ended"),
        .origin = .jig,
        .time = 0,
    } });
    try testing.expectEqual(2, transcript.items.items.len);
    try testing.expectEqualStrings("bash", transcript.items.items[1].aside.label);
    try testing.expectEqualStrings("job 1 ended", transcript.items.items[1].aside.text);
}

test "an aside, agent post, or notice during a reply shows after it, so the reply stays whole" {
    const gpa = testing.allocator;
    var transcript: Transcript = .init(gpa);
    defer transcript.deinit();

    transcript.setRunning(true);
    transcript.apply(.{ .text_delta = try gpa.dupe(u8, "- one\n") });
    transcript.apply(.{ .post = .{
        .name = try gpa.dupe(u8, "bash"),
        .text = try gpa.dupe(u8, "job 1 ended"),
        .origin = .jig,
        .time = 100,
    } });
    transcript.apply(.{ .post = .{
        .name = "",
        .text = try gpa.dupe(u8, "from root"),
        .origin = .agent,
        .from_agent = try gpa.dupe(u8, "s"),
        .time = 101,
    } });
    transcript.apply(.{ .post = .{
        .name = try gpa.dupe(u8, "ci.done"),
        .text = try gpa.dupe(u8, "green"),
        .origin = .agent,
        .from_agent = try gpa.dupe(u8, "s/1"),
        .time = 102,
    } });
    transcript.apply(.{ .post = .{
        .name = "",
        .text = try gpa.dupe(u8, "external note"),
        .origin = .client,
        .time = 103,
    } });
    transcript.apply(.{ .notice = try .initPlain(gpa, .info, "retrying") });
    transcript.apply(.{ .text_delta = try gpa.dupe(u8, "- two") });
    try testing.expectEqual(1, transcript.items.items.len);
    try testing.expectEqualStrings("- one\n- two", transcript.items.items[0].assistant.text.items);

    transcript.setRunning(false);
    try testing.expectEqual(6, transcript.items.items.len);
    try testing.expectEqualStrings("job 1 ended", transcript.items.items[1].aside.text);
    try testing.expectEqual(@as(i64, 100), transcript.items.items[1].aside.time);
    try testing.expectEqualStrings("from root", transcript.items.items[2].user.text);
    try testing.expectEqualStrings("s", transcript.items.items[2].user.from);
    try testing.expectEqualStrings("ci.done", transcript.items.items[3].aside.label);
    try testing.expectEqualStrings("client", transcript.items.items[4].aside.label);
    try testing.expectEqualStrings("retrying", transcript.items.items[5].notice.text());
}

test "a whole reply shows its thinking and text followed immediately by an event" {
    const gpa = testing.allocator;
    var transcript: Transcript = .init(gpa);
    defer transcript.deinit();

    transcript.setRunning(true);
    transcript.apply(.{ .reply = .{ .time = 20, .thinking = try gpa.dupe(u8, "hm"), .text = try gpa.dupe(u8, "ok") } });
    transcript.apply(.{ .post = .{
        .name = try gpa.dupe(u8, "bash"),
        .text = try gpa.dupe(u8, "job 1 ended"),
        .origin = .jig,
        .time = 0,
    } });
    try testing.expectEqual(3, transcript.items.items.len);
    transcript.apply(.{ .reply = .{ .time = 30, .thinking = "", .text = try gpa.dupe(u8, "next") } });

    const items = transcript.items.items;
    try testing.expectEqual(4, items.len);
    try testing.expectEqualStrings("hm", items[0].thinking.text.items);
    try testing.expectEqualStrings("ok", items[1].assistant.text.items);
    try testing.expectEqual(20, items[1].assistant.time);
    try testing.expectEqualStrings("job 1 ended", items[2].aside.text);
    try testing.expectEqualStrings("next", items[3].assistant.text.items);
}

test "a prompt keeps its PNG images as pictures" {
    const gpa = testing.allocator;
    var transcript: Transcript = .init(gpa);
    defer transcript.deinit();

    const shown = try attachments.fromImages(gpa, &.{
        .{ .media_type = "image/jpeg", .data = "/9j/" },
        .{ .media_type = images.mime_png, .data = images.test_png },
    });
    try transcript.addUser(.{
        .text = try gpa.dupe(u8, "see"),
        .occurrences = shown.occurrences,
        .payloads = shown.payloads,
        .time = 0,
    }, true);

    const user = transcript.items.items[0].user;
    try testing.expectEqualStrings("see", user.text);
    try testing.expectEqual(2, user.pictures.len);
    try testing.expectEqual(@as(?images.Picture, null), user.pictures[0]);
    try testing.expectEqual(2, user.pictures[1].?.width);
    try testing.expectEqualStrings(images.test_png, transcript.images.get(user.pictures[1].?.id).?);
}

test "stream_discarded removes failed partial thinking and text without touching earlier items" {
    const gpa = testing.allocator;
    var transcript: Transcript = .init(gpa);
    defer transcript.deinit();

    transcript.setRunning(true);
    try transcript.appendItem(.{ .user = .{ .text = try gpa.dupe(u8, "hello"), .time = 0 } });
    transcript.apply(.{ .thinking_delta = try gpa.dupe(u8, "partial thought") });
    transcript.apply(.{ .notice = try .initPlain(gpa, .info, "mid-thought") });
    transcript.apply(.{ .text_delta = try gpa.dupe(u8, "half reply") });
    transcript.apply(.{ .notice = try .initPlain(gpa, .info, "held") });
    transcript.apply(.{ .stream_discarded = .{ .text = "half reply".len, .thinking = "partial thought".len } });
    try testing.expectEqual(@as(usize, 3), transcript.items.items.len);
    try testing.expectEqualStrings("hello", transcript.items.items[0].user.text);
    try testing.expectEqualStrings("mid-thought", transcript.items.items[1].notice.text());
    try testing.expectEqualStrings("held", transcript.items.items[2].notice.text());

    transcript.apply(.{ .text_delta = try gpa.dupe(u8, "full reply") });
    transcript.setRunning(false);
    try testing.expectEqual(@as(usize, 4), transcript.items.items.len);
    try testing.expectEqualStrings("full reply", transcript.items.items[3].assistant.text.items);
}

test "a failed result marks the tool failed and notices are kept" {
    const gpa = testing.allocator;
    var transcript: Transcript = .init(gpa);
    defer transcript.deinit();

    transcript.apply(try makeCall(gpa, "call-1"));
    transcript.apply(try makeResult(gpa, "call-1", "bad", "bad", true));
    transcript.apply(.{ .notice = try .initPlain(gpa, .warning, "interrupted") });

    try testing.expectEqual(State.failed, transcript.items.items[0].tool.state);
    try testing.expectEqual(@as(usize, 2), transcript.items.items.len);
    try testing.expectEqual(protocol.Notice.Kind.warning, transcript.items.items[1].notice.kind);
}

test "the tools display opens or closes every call, and later calls follow it" {
    const gpa = testing.allocator;
    var transcript: Transcript = .init(gpa);
    defer transcript.deinit();

    transcript.apply(try makeCall(gpa, "call-1"));
    transcript.apply(try makeCall(gpa, "call-2"));
    transcript.toggleGroup(0);
    transcript.items.items[1].tool.open = true;

    transcript.setTools(.expanded);
    try testing.expect(transcript.items.items[0].tool.open);
    try testing.expect(transcript.items.items[1].tool.open);
    transcript.apply(try makeCall(gpa, "call-3"));
    try testing.expect(transcript.items.items[2].tool.open);

    transcript.setTools(.collapsed);
    for (transcript.items.items) |item| try testing.expect(!item.tool.open);

    transcript.setTools(.coalesced);
    try testing.expect(!transcript.items.items[0].tool.group_open);
    transcript.apply(try makeCall(gpa, "call-4"));
    try testing.expect(!transcript.items.items[3].tool.open);
}

test "toggling one item leaves the others alone" {
    const gpa = testing.allocator;
    var transcript: Transcript = .init(gpa);
    defer transcript.deinit();

    transcript.apply(try makeCall(gpa, "call-1"));
    transcript.apply(.{ .text_delta = try gpa.dupe(u8, "text") });
    transcript.apply(try makeCall(gpa, "call-2"));

    transcript.toggleItem(0);
    try testing.expect(transcript.items.items[0].tool.open);
    try testing.expect(!transcript.items.items[2].tool.open);

    transcript.toggleItem(1);
    try testing.expectEqualStrings("text", transcript.items.items[1].assistant.text.items);
    transcript.toggleItem(9);
}

test "display items start open, decode PNG pictures, break coalesced tool groups, and toggle" {
    const gpa = testing.allocator;
    var transcript: Transcript = .init(gpa);
    defer transcript.deinit();

    transcript.apply(try makeCall(gpa, "call-1"));
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    var img = try ui_content.imagePart(arena_state.allocator(), images.mime_png, images.test_png, "Architecture");
    img.title = .{ .text = "Diagram" };
    const parts = try ui_content.dupeBody(gpa, &.{img});
    transcript.apply(.{ .display = .{ .parts = parts, .time = 42 } });
    transcript.apply(try makeCall(gpa, "call-2"));

    try testing.expectEqual(@as(usize, 3), transcript.items.items.len);
    const disp = transcript.items.items[1].display;
    try testing.expect(disp.open);
    try testing.expectEqualStrings("Diagram", disp.title.text);
    try testing.expectEqualStrings("Architecture", disp.expanded.text);
    try testing.expectEqual(@as(usize, 1), disp.pictures.len);
    try testing.expectEqualStrings(images.test_png, transcript.images.get(disp.pictures[0].id).?);

    const layout_places = try transcript.places(arena_state.allocator());
    try testing.expectEqual(@as(?Group, null), layout_places[0].group);
    try testing.expect(!layout_places[1].hidden);

    transcript.toggleItem(1);
    try testing.expect(!transcript.items.items[1].display.open);
    transcript.toggleItem(1);
    try testing.expect(transcript.items.items[1].display.open);
}

test "multi-line events toggle manually, single-line events do not, and setTools leaves events alone" {
    const gpa = testing.allocator;
    var transcript: Transcript = .init(gpa);
    defer transcript.deinit();

    transcript.apply(.{ .post = .{
        .name = try gpa.dupe(u8, "bash"),
        .text = try gpa.dupe(u8, "job 1 ended"),
        .origin = .jig,
        .time = 0,
    } });
    transcript.apply(.{ .post = .{
        .name = try gpa.dupe(u8, "read"),
        .text = try gpa.dupe(u8, "job 2 (read) completed after 0.0s\n\nline 1\nline 2"),
        .origin = .jig,
        .time = 0,
    } });

    try testing.expect(!transcript.items.items[0].aside.open);
    try testing.expect(!transcript.items.items[1].aside.open);

    transcript.toggleItem(0);
    try testing.expect(!transcript.items.items[0].aside.open);

    transcript.toggleItem(1);
    try testing.expect(transcript.items.items[1].aside.open);

    transcript.setTools(.collapsed);
    try testing.expect(transcript.items.items[1].aside.open);
    transcript.toggleItem(1);
    try testing.expect(!transcript.items.items[1].aside.open);
    transcript.setTools(.expanded);
    try testing.expect(!transcript.items.items[1].aside.open);
}

test "a result with no call and a repeated result free their strings" {
    const gpa = testing.allocator;
    var transcript: Transcript = .init(gpa);
    defer transcript.deinit();

    transcript.apply(try makeResult(gpa, "gone", "orphan", "orphan", false));

    transcript.apply(try makeCall(gpa, "call-1"));
    for ([_][]const u8{ "first", "second" }) |text| {
        transcript.apply(try makeResult(gpa, "call-1", text, text, false));
    }

    try testing.expectEqual(@as(usize, 1), transcript.items.items.len);
    transcript.highlight(0);
    try testing.expectEqualStrings("second", transcript.items.items[0].tool.expanded.text);
}

test "syntax notice during job updates does not invalidate tool pointer" {
    const gpa = testing.allocator;
    var langs: syntax.Languages = try .init(gpa, testing.io, &.{});
    defer langs.deinit();

    var transcript: Transcript = .init(gpa);
    defer transcript.deinit();
    transcript.languages = &langs;

    transcript.apply(try makeCall(gpa, "call-2"));
    transcript.items.shrinkAndFree(gpa, transcript.items.items.len);
    langs.pending_notice = try gpa.dupe(u8, "syntax notice 2");
    const job_body_1: ui_content.Body = &.{.{
        .bundle = .{ .entries = &.{.{ .mime = ui_content.mime_plain, .value = .{ .text = "job-start-body" } }} },
    }};
    transcript.startJob("call-2", .completed, job_body_1, null, null);
    transcript.highlight(0);
    try testing.expectEqualStrings("job-start-body", transcript.findToolResult("call-2").?.expanded.text);

    transcript.items.shrinkAndFree(gpa, transcript.items.items.len);
    langs.pending_notice = try gpa.dupe(u8, "syntax notice 3");
    const job_body_2: ui_content.Body = &.{.{
        .bundle = .{ .entries = &.{.{ .mime = ui_content.mime_plain, .value = .{ .text = "job-end-body" } }} },
    }};
    transcript.endJob("call-2", .completed, job_body_2, null);
    transcript.highlight(0);
    try testing.expectEqualStrings("job-end-body", transcript.findToolResult("call-2").?.expanded.text);
}

test "the result of a background job replaces the pictures of its call" {
    const gpa = testing.allocator;
    const tiny_png =
        "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII=";
    const body: ui_content.Body = &.{.{ .bundle = .{ .entries = &.{
        .{ .mime = "image/png", .value = .{ .text = tiny_png } },
        .{ .mime = ui_content.mime_plain, .value = .{ .text = "a chart" } },
    } } }};
    const plain: ui_content.Body = &.{.{
        .bundle = .{ .entries = &.{.{ .mime = ui_content.mime_plain, .value = .{ .text = "done" } }} },
    }};
    var transcript: Transcript = .init(gpa);
    defer transcript.deinit();
    transcript.apply(try makeCall(gpa, "call-1"));
    const tool = transcript.findToolResult("call-1").?;

    transcript.startJob("call-1", null, &.{}, 0, null);
    transcript.endJob("call-1", .completed, body, null);
    try testing.expectEqual(1, tool.pictures.len);
    transcript.startJob("call-1", .completed, plain, null, null);
    try testing.expectEqual(0, tool.pictures.len);
    transcript.startJob("call-1", .completed, body, null, null);
    try testing.expectEqual(1, tool.pictures.len);
}

test "tool_call OOM at every insertTool tripwire point frees call.body without double-free or leak" {
    const gpa = testing.allocator;
    for (std.enums.values(Transcript.insert_tool_tw.FailPoint)) |point| {
        defer Transcript.insert_tool_tw.reset();
        var transcript: Transcript = .init(gpa);
        defer transcript.deinit();

        Transcript.insert_tool_tw.errorAlways(point, error.OutOfMemory);
        const entries = try gpa.alloc(ui_content.Bundle.Entry, 1);
        entries[0] = .{
            .mime = try gpa.dupe(u8, ui_content.mime_plain),
            .value = .{ .text = try gpa.dupe(u8, "const x = 1;") },
        };
        const body = try gpa.alloc(ui_content.Part, 1);
        body[0] = .{ .bundle = .{ .entries = entries } };
        transcript.apply(.{ .tool_call = .{
            .call_id = try gpa.dupe(u8, "call-oom"),
            .name = try gpa.dupe(u8, "edit"),
            .summary = try .init(gpa, &.{.{ .text = "edit" }}),
            .body = body,
        } });
        try Transcript.insert_tool_tw.end(.reset);
        try testing.expectEqual(0, transcript.items.items.len);
        try testing.expect(!transcript.hasCall("call-oom"));
        try testing.expectEqual(0, transcript.runningTools().len);
    }
}

test "finishPage OOM at every tripwire point discards staged tail without leaks" {
    const gpa = testing.allocator;
    for (std.enums.values(Transcript.finish_page_tw.FailPoint)) |point| {
        defer Transcript.finish_page_tw.reset();
        var transcript: Transcript = .init(gpa);
        defer transcript.deinit();

        transcript.apply(try makeCall(gpa, "live-1"));
        try transcript.addGapsBefore(10);
        transcript.beginPage();
        transcript.apply(try makeCall(gpa, "old-1"));

        Transcript.finish_page_tw.errorAlways(point, error.OutOfMemory);
        try testing.expectError(error.OutOfMemory, transcript.finishPage(.{ .from = 0, .to = 9, .last = 60 }, true));
        try Transcript.finish_page_tw.end(.reset);
        try testing.expect(!transcript.staging);
        try testing.expect(transcript.hasCall("old-1"));
        try testing.expect(!transcript.hasCall("live-1"));
        try testing.expectEqual(1, transcript.runningTools().len);
        try testing.expectEqualStrings("old-1", transcript.runningTools()[0].id);
    }
}

test "a page keeps running_tools order, newest-wins tools_by_id, and shifts hover" {
    const gpa = testing.allocator;
    var transcript: Transcript = .init(gpa);
    defer transcript.deinit();

    transcript.apply(try makeCall(gpa, "shared"));
    transcript.apply(try makeResult(gpa, "shared", "new-result", "new-result", false));
    transcript.apply(try makeCall(gpa, "live"));
    transcript.tool_action_hover = .{ .index = 1, .action_index = 0 };
    try transcript.addGapsBefore(10);

    transcript.beginPage();
    transcript.apply(try makeCall(gpa, "old-unfinished"));
    transcript.apply(try makeCall(gpa, "shared"));
    transcript.apply(try makeResult(gpa, "shared", "old-result", "old-result", false));

    const splice = try transcript.finishPage(.{ .from = 0, .to = 9, .last = 60 }, true);
    try testing.expectEqual(2, splice.inserted);
    try testing.expectEqual(4, transcript.items.items.len);
    try testing.expectEqualStrings("new-result", transcript.findToolResult("shared").?.summary.text);
    try testing.expectEqual(2, transcript.runningTools().len);
    try testing.expectEqualStrings("old-unfinished", transcript.runningTools()[0].id);
    try testing.expectEqualStrings("live", transcript.runningTools()[1].id);
    try testing.expectEqual(@as(?usize, 3), if (transcript.tool_action_hover) |h| h.index else null);
}

test "active calls roll as soon as a fifth visible call starts and settle on idle" {
    const gpa = testing.allocator;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var transcript: Transcript = .init(gpa);
    defer transcript.deinit();
    transcript.setToolGroupMin(2);
    transcript.setRunning(true);
    var now_ms: i64 = 1000;
    for ([_][]const u8{ "a", "b", "c", "d", "e", "f", "g" }, 0..) |id, i| {
        transcript.apply(try makeCall(gpa, id));
        _ = try transcript.present(now_ms);
        const hidden_places = try transcript.places(arena.allocator());
        if (i < 5) {
            for (hidden_places) |place| try testing.expectEqual(null, place.group);
        } else {
            const prev_last = i - 4;
            try testing.expectEqual(prev_last, hidden_places[0].group.?.last);
        }

        now_ms += ToolResult.show_delay_ms;
        _ = try transcript.present(now_ms);
        const started = try transcript.places(arena.allocator());
        if (i < 4) {
            for (started) |place| try testing.expectEqual(null, place.group);
        } else {
            const last = i - 3;
            try testing.expectEqual(last, started[0].group.?.last);
            for (started[last + 1 ..]) |place| try testing.expect(!place.hidden);
        }

        transcript.apply(try makeResult(gpa, id, "ok", "ok", i == 3));
        _ = try transcript.present(now_ms);
        const places = try transcript.places(arena.allocator());
        if (i < 4) {
            for (places) |place| try testing.expectEqual(null, place.group);
        } else {
            const last = i - 3;
            try testing.expectEqual(last, places[0].group.?.last);
            for (places[last + 1 ..]) |place| try testing.expect(!place.hidden);
        }
        now_ms += 100;
    }
    transcript.toggleGroup(0);
    transcript.setRunning(false);
    const settled = try transcript.places(arena.allocator());
    try testing.expectEqual(6, settled[0].group.?.last);
    try testing.expect(settled[0].group.?.open);
}

test "running tool calls stay outside coalesced groups and calls with background jobs fold in" {
    const gpa = testing.allocator;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var transcript: Transcript = .init(gpa);
    defer transcript.deinit();
    transcript.setTools(.coalesced);
    transcript.setToolGroupMin(2);

    transcript.apply(try makeCall(gpa, "c1"));
    transcript.apply(try makeResult(gpa, "c1", "ok", "ok", false));
    transcript.apply(try makeCall(gpa, "c2"));
    transcript.apply(try makeResult(gpa, "c2", "ok", "ok", false));
    transcript.apply(try makeCall(gpa, "c3"));

    const during = try transcript.places(arena);
    try testing.expectEqual(@as(?usize, 1), if (during[0].group) |g| g.last else null);
    try testing.expectEqual(@as(?Group, null), during[2].group);
    try testing.expect(!during[2].hidden);

    transcript.apply(try makeResult(gpa, "c3", "ok", "ok", false));
    const after = try transcript.places(arena);
    try testing.expectEqual(@as(?usize, 2), if (after[0].group) |g| g.last else null);
    try testing.expect(after[2].hidden);

    transcript.items.items[1].tool.job_running = true;
    const bg = try transcript.places(arena);
    try testing.expectEqual(2, bg[0].group.?.last);
    try testing.expect(bg[1].hidden);

    transcript.items.items[1].tool.job_running = false;
    const settled = try transcript.places(arena);
    try testing.expectEqual(@as(?usize, 2), if (settled[0].group) |g| g.last else null);
    try testing.expect(settled[1].hidden);
    try testing.expect(settled[2].hidden);
}

test "a call shows nothing until it has run for the show delay" {
    const cases = [_]struct { done: ?i64, now: i64, held: ToolResult.Held, next: ?i64 }{
        .{ .done = null, .now = 1000, .held = .hidden, .next = 1200 },
        .{ .done = null, .now = 1199, .held = .hidden, .next = 1200 },
        .{ .done = null, .now = 1200, .held = .none, .next = null },
        .{ .done = 1150, .now = 1150, .held = .none, .next = null },
        .{ .done = 1199, .now = 1300, .held = .none, .next = null },
        .{ .done = 1250, .now = 1250, .held = .running, .next = 1600 },
        .{ .done = 1250, .now = 1599, .held = .running, .next = 1600 },
        .{ .done = 1250, .now = 1600, .held = .none, .next = null },
        .{ .done = 1900, .now = 1900, .held = .none, .next = null },
    };
    for (cases) |case| {
        const shown = ToolResult.presentation(1000, case.done, case.now, .collapsed);
        try testing.expectEqual(case.held, shown.held);
        try testing.expectEqual(case.next, shown.next);
    }
}

test "a fast call appears done and a slow call keeps its running look for the minimum" {
    const gpa = testing.allocator;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var transcript: Transcript = .init(gpa);
    defer transcript.deinit();
    transcript.setTools(.collapsed);

    transcript.apply(try makeCall(gpa, "fast"));
    try testing.expectEqual(@as(?i64, 1200), try transcript.present(1000));
    try testing.expect((try transcript.places(arena))[0].hidden);
    transcript.apply(try makeResult(gpa, "fast", "ok", "ok", false));
    try testing.expectEqual(@as(?i64, null), try transcript.present(1100));
    try testing.expect(!(try transcript.places(arena))[0].hidden);
    try testing.expectEqual(ToolResult.VisualState.ok, transcript.items.items[0].tool.visualState());

    transcript.apply(try makeCall(gpa, "slow"));
    try testing.expectEqual(@as(?i64, 2200), try transcript.present(2000));
    try testing.expect((try transcript.places(arena))[1].hidden);
    try testing.expectEqual(@as(?i64, null), try transcript.present(2200));
    try testing.expect(!(try transcript.places(arena))[1].hidden);
    transcript.apply(try makeResult(gpa, "slow", "boom", "boom", true));
    try testing.expectEqual(@as(?i64, 2600), try transcript.present(2250));
    try testing.expectEqual(ToolResult.VisualState.running, transcript.items.items[1].tool.visualState());
    try testing.expectEqual(@as(?i64, null), try transcript.present(2600));
    try testing.expectEqual(ToolResult.VisualState.failed, transcript.items.items[1].tool.visualState());
}

test "a pending call splits a coalesced group" {
    const gpa = testing.allocator;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var transcript: Transcript = .init(gpa);
    defer transcript.deinit();
    transcript.setTools(.coalesced);
    transcript.setToolGroupMin(2);

    transcript.apply(try makeCall(gpa, "c1"));
    transcript.apply(try makeResult(gpa, "c1", "ok", "ok", false));
    transcript.apply(try makeCall(gpa, "c2"));
    transcript.apply(try makeResult(gpa, "c2", "ok", "ok", false));
    transcript.apply(try makeCall(gpa, "c3"));
    _ = try transcript.present(1000);
    transcript.apply(try makeCall(gpa, "c4"));
    transcript.apply(try makeResult(gpa, "c4", "ok", "ok", false));
    _ = try transcript.present(1050);

    const pending = try transcript.places(arena);
    try testing.expectEqual(@as(?usize, 1), if (pending[0].group) |g| g.last else null);
    try testing.expectEqual(@as(?Group, null), pending[2].group);

    try testing.expect(pending[2].hidden);
    transcript.apply(try makeResult(gpa, "c3", "ok", "ok", false));
    try testing.expectEqual(null, try transcript.present(1100));
    try testing.expectEqual(3, (try transcript.places(arena))[0].group.?.last);
    transcript.setTools(.collapsed);
    const ungrouped = try transcript.places(arena);
    try testing.expect(!ungrouped[2].hidden);
    try testing.expect(!ungrouped[3].hidden);
}

test "hidden child calls are not counted on their parent until shown" {
    const gpa = testing.allocator;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var transcript: Transcript = .init(gpa);
    defer transcript.deinit();
    transcript.setTools(.collapsed);

    transcript.apply(try makeCall(gpa, "parent"));
    _ = try transcript.present(1000);
    _ = try transcript.present(1200);
    transcript.apply(.{ .tool_call = .{
        .call_id = try gpa.dupe(u8, "child"),
        .parent = try gpa.dupe(u8, "parent"),
        .name = try gpa.dupe(u8, "read"),
        .summary = try .init(gpa, &.{.{ .text = "a.zig" }}),
    } });
    _ = try transcript.present(1200);

    const hidden_places = try transcript.places(arena);
    try testing.expectEqual(@as(u32, 0), hidden_places[0].children);
    try testing.expect(hidden_places[1].hidden);

    _ = try transcript.present(1400);
    const shown_places = try transcript.places(arena);
    try testing.expectEqual(@as(u32, 1), shown_places[0].children);
}

test "streaming tool_call updates in place when completed call arrives" {
    const gpa = testing.allocator;
    var transcript: Transcript = .init(gpa);
    defer transcript.deinit();

    transcript.apply(.{ .tool_call = .{
        .call_id = try gpa.dupe(u8, "c1"),
        .name = try gpa.dupe(u8, "display"),
        .summary = .{},
        .streaming = true,
    } });
    try testing.expectEqual(@as(usize, 1), transcript.items.items.len);
    try testing.expect(transcript.items.items[0].tool.streaming);

    transcript.apply(.{ .tool_progress = .{
        .call_id = try gpa.dupe(u8, "c1"),
        .text = try gpa.dupe(u8, "generating\u{2026} 4 KB"),
    } });
    try testing.expectEqualStrings("generating\u{2026} 4 KB", transcript.items.items[0].tool.progress);

    transcript.apply(.{ .tool_call = .{
        .call_id = try gpa.dupe(u8, "c1"),
        .name = try gpa.dupe(u8, "display"),
        .summary = try .init(gpa, &.{.{ .text = "walkthrough: Demo" }}),
        .streaming = false,
    } });
    try testing.expectEqual(@as(usize, 1), transcript.items.items.len);
    const tool = transcript.items.items[0].tool;
    try testing.expect(!tool.streaming);
    try testing.expectEqualStrings("walkthrough: Demo", tool.call.text);
    try testing.expectEqualStrings("", tool.progress);
}

test "stream_discarded removes discarded streaming tool calls without leaking" {
    const gpa = testing.allocator;
    var transcript: Transcript = .init(gpa);
    defer transcript.deinit();

    transcript.apply(.{ .tool_call = .{
        .call_id = try gpa.dupe(u8, "c1"),
        .name = try gpa.dupe(u8, "display"),
        .summary = .{},
        .streaming = true,
    } });
    const ids = try gpa.alloc([]const u8, 1);
    ids[0] = try gpa.dupe(u8, "c1");
    transcript.apply(.{ .stream_discarded = .{ .calls = ids } });
    try testing.expectEqual(@as(usize, 0), transcript.items.items.len);
    try testing.expectEqual(@as(usize, 0), transcript.runningTools().len);
    try testing.expect(!transcript.hasCall("c1"));
}

test "a reused call ID preserves the previous result and expansion" {
    const gpa = testing.allocator;
    var transcript: Transcript = .init(gpa);
    defer transcript.deinit();
    transcript.apply(try makeCall(gpa, "id"));
    transcript.apply(try makeResult(gpa, "id", "first", "first", true));
    transcript.toggleItem(0);
    transcript.apply(.{ .text_delta = try gpa.dupe(u8, "reply") });
    transcript.apply(try makeCall(gpa, "id"));
    transcript.apply(try makeResult(gpa, "id", "second", "second", false));
    const items = transcript.items.items;
    try testing.expectEqual(3, items.len);
    try testing.expect(items[0].tool.open);
    try testing.expectEqualStrings("first", items[0].tool.summary.text);
    try testing.expect(!items[2].tool.open);
    try testing.expectEqualStrings("second", items[2].tool.summary.text);
}

test "icon labels keep the local name and respect icon fallback" {
    const presentation: ToolPresentation = .icon;
    try testing.expectEqualStrings("", presentation.label("bash", true));
    try testing.expectEqualStrings("bash", presentation.label("bash", false));
    for ([_][]const u8{ "db.list", "db.search" }) |full| {
        try testing.expectEqualStrings(full[3..], presentation.label(full, true));
        try testing.expectEqualStrings(full, presentation.label(full, false));
        try testing.expectEqualStrings(full, ToolPresentation.name.label(full, true));
        try testing.expectEqualStrings(full, ToolPresentation.both.label(full, true));
        try testing.expectEqualStrings("", ToolPresentation.neither.label(full, true));
    }
}

test "rolling groups preserve invocation order across parallel results" {
    const gpa = testing.allocator;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var transcript: Transcript = .init(gpa);
    defer transcript.deinit();
    transcript.setToolGroupMin(2);
    transcript.setRunning(true);
    const ids = [_][]const u8{ "a", "b", "c", "d", "e", "f", "g", "h" };
    for (ids) |id| transcript.apply(try makeCall(gpa, id));
    try testing.expectEqual(300, try transcript.present(100));
    try testing.expectEqual(null, try transcript.present(300));
    for ([_]usize{ 7, 5, 6, 3, 4, 0, 1 }) |index| {
        transcript.apply(try makeResult(gpa, ids[index], "ok", "", false));
    }
    try testing.expectEqual(null, try transcript.present(301));
    const active = try transcript.places(arena.allocator());
    try testing.expectEqual(1, active[0].group.?.last);
    try testing.expect(!active[2].hidden);
    try testing.expectEqual(4, active[3].group.?.last);
    try testing.expect(!active[5].hidden and !active[6].hidden and !active[7].hidden);
    transcript.toggleGroup(3);
    transcript.toggleItem(2);
    transcript.apply(try makeResult(gpa, "c", "error", "output", true));
    transcript.setRunning(false);
    const settled = try transcript.places(arena.allocator());
    try testing.expectEqual(1, settled[0].group.?.last);
    try testing.expect(!settled[2].hidden and transcript.items.items[2].tool.open);
    try testing.expect(settled[3].group.?.open);
    try testing.expectEqual(7, settled[3].group.?.last);
}

test "a failed background job stays coalesced inside an active group" {
    const gpa = testing.allocator;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var transcript: Transcript = .init(gpa);
    defer transcript.deinit();
    transcript.setToolGroupMin(2);
    transcript.setRunning(true);
    for ([_][]const u8{ "a", "b", "c", "d", "e", "f" }) |id| {
        transcript.apply(try makeCall(gpa, id));
        transcript.apply(try makeResult(gpa, id, "ok", "", false));
    }
    transcript.startJob("c", null, &.{}, null, null);
    const running_job = try transcript.places(arena.allocator());
    try testing.expectEqual(2, running_job[0].group.?.last);
    try testing.expect(running_job[2].hidden);

    transcript.endJob("c", .failed, &.{}, 1500);
    const failed_job = try transcript.places(arena.allocator());
    try testing.expectEqual(2, failed_job[0].group.?.last);
    try testing.expect(failed_job[2].hidden);

    transcript.setRunning(false);
    const settled = try transcript.places(arena.allocator());
    try testing.expectEqual(5, settled[0].group.?.last);
    try testing.expect(settled[2].hidden);
}

test "tool visualState transitions through pending, running, background, and settled states" {
    const gpa = testing.allocator;
    var transcript: Transcript = .init(gpa);
    defer transcript.deinit();

    transcript.apply(.{ .tool_call = .{
        .call_id = try gpa.dupe(u8, "c1"),
        .name = try gpa.dupe(u8, "bash"),
        .summary = .{},
        .streaming = true,
    } });
    const tool = transcript.items.items[0].tool;
    try testing.expectEqual(ToolResult.VisualState.pending, tool.visualState());

    transcript.apply(try makeCall(gpa, "c1"));
    try testing.expectEqual(ToolResult.VisualState.pending, tool.visualState());

    const rev_before = tool.revision;
    transcript.apply(.{ .tool_started = .{
        .call_id = try gpa.dupe(u8, "c1"),
        .started_ms = 100,
        .actions = &.{},
    } });
    try testing.expectEqual(ToolResult.VisualState.running, tool.visualState());
    try testing.expect(tool.revision != rev_before);

    transcript.startJob("c1", null, &.{}, null, null);
    try testing.expectEqual(ToolResult.VisualState.background, tool.visualState());

    transcript.apply(try makeResult(gpa, "c1", "started", "", false));
    tool.held = .running;
    try testing.expectEqual(ToolResult.VisualState.background, tool.visualState());
    tool.held = .none;
    try testing.expectEqual(ToolResult.VisualState.background, tool.visualState());

    transcript.endJob("c1", .completed, &.{}, 500);
    try testing.expectEqual(ToolResult.VisualState.ok, tool.visualState());
}

test "isOutput counts display and post as new visible content" {
    var transcript: Transcript = .init(testing.allocator);
    defer transcript.deinit();
    try testing.expect(transcript.isOutput(.{ .display = .{ .parts = &.{}, .time = 1 } }));
    try testing.expect(transcript.isOutput(.{ .post = .{
        .text = "hi",
        .origin = .agent,
        .name = "",
        .from_agent = "s/1",
        .time = 2,
    } }));
    try testing.expect(!transcript.isOutput(.{ .thinking_delta = "hidden" }));
    transcript.setThinking(.collapsed);
    try testing.expect(transcript.isOutput(.{ .thinking_delta = "shown" }));
}

test "tool_group_min keeps runs shorter than the threshold uncollapsed in settled and active groups" {
    const gpa = testing.allocator;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var transcript: Transcript = .init(gpa);
    defer transcript.deinit();
    try testing.expectEqual(@as(u16, 4), transcript.tool_group_min);

    for ([_][]const u8{ "a", "b", "c" }) |id| {
        transcript.apply(try makeCall(gpa, id));
        transcript.apply(try makeResult(gpa, id, "ok", "", false));
    }
    const three = try transcript.places(arena.allocator());
    for (three) |place| {
        try testing.expectEqual(@as(?Group, null), place.group);
        try testing.expect(!place.hidden);
    }

    transcript.apply(try makeCall(gpa, "d"));
    transcript.apply(try makeResult(gpa, "d", "ok", "", false));
    const four = try transcript.places(arena.allocator());
    try testing.expectEqual(@as(?usize, 3), if (four[0].group) |g| g.last else null);

    transcript.setRunning(true);
    for ([_][]const u8{ "e", "f" }) |id| {
        transcript.apply(try makeCall(gpa, id));
        transcript.apply(try makeResult(gpa, id, "ok", "", false));
    }
    const six_active = try transcript.places(arena.allocator());
    try testing.expectEqual(@as(?Group, null), six_active[0].group);

    transcript.apply(try makeCall(gpa, "g"));
    transcript.apply(try makeResult(gpa, "g", "ok", "", false));
    const seven_active = try transcript.places(arena.allocator());
    try testing.expectEqual(@as(?usize, 3), if (seven_active[0].group) |g| g.last else null);
    try testing.expect(!seven_active[4].hidden);
    try testing.expect(!seven_active[5].hidden);
    try testing.expect(!seven_active[6].hidden);
}

test "tabbed surface preserves active tab, hides inactive images, and blurs outgoing input" {
    const gpa = testing.allocator;
    var transcript: Transcript = .init(gpa);
    defer transcript.deinit();

    const tiny_png =
        "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII=";
    const input_json = "{\"action\":\"review.ask\",\"placeholder\":\"Ask...\"}";
    const tab_children = [_]ui_content.Part{
        .{
            .id = "first",
            .title = .{ .text = "Overview" },
            .bundle = .{ .entries = &.{
                .{ .mime = ui_content.mime_input, .value = .{ .json = input_json } },
                .{ .mime = ui_content.mime_plain, .value = .{ .text = "Overview body" } },
            } },
        },
        .{
            .id = "second",
            .title = .{ .text = "Diagram" },
            .bundle = .{ .entries = &.{
                .{ .mime = "image/png", .value = .{ .text = tiny_png } },
                .{ .mime = ui_content.mime_plain, .value = .{ .text = "Diagram caption" } },
            } },
        },
    };
    const body = [_]ui_content.Part{.{
        .id = "views",
        .layout = .tabs,
        .parts = &tab_children,
    }};

    transcript.setSurface("Board", &body, null);
    try testing.expectEqual(@as(usize, 1), transcript.items.items.len);
    const disp = &transcript.items.items[0].display;
    try testing.expectEqual(@as(usize, 1), disp.pictures.len);
    try testing.expect(disp.pictures[0].hidden);

    const primary = transcript.primaryTabsSection().?;
    try testing.expectEqual(@as(usize, 2), primary.section.tabs.len);
    try testing.expect(primary.section.tabs[0].active);
    try testing.expect(!primary.section.tabs[1].active);
    const tab0_key = primary.section.tabs[0].key;
    const tab1_key = primary.section.tabs[1].key;

    const input_key = blk: {
        for (disp.sections) |sec| {
            if (sec.kind == .input) break :blk sec.key;
        }
        return error.TestUnexpectedResult;
    };
    try transcript.focusPartInput(0, input_key);
    try testing.expect(transcript.hasFocusedPartInput());

    const switched = transcript.selectTab(
        primary.index,
        primary.section.key,
        tab1_key,
    ).?;
    try testing.expectEqual(tab0_key, switched.prev_tab);
    try testing.expectEqual(tab1_key, switched.next_tab);
    try testing.expect(!transcript.hasFocusedPartInput());
    try testing.expect(!transcript.items.items[0].display.pictures[0].hidden);

    transcript.setSurface("Board", &body, null);
    const after_update = transcript.primaryTabsSection().?;
    try testing.expect(!after_update.section.tabs[0].active);
    try testing.expect(after_update.section.tabs[1].active);
    try testing.expect(!transcript.items.items[0].display.pictures[0].hidden);

    const trimmed = [_]ui_content.Part{.{
        .id = "views",
        .layout = .tabs,
        .parts = tab_children[0..1],
    }};
    transcript.setSurface("Board", &trimmed, null);
    const after_remove = transcript.primaryTabsSection().?;
    try testing.expectEqual(@as(usize, 1), after_remove.section.tabs.len);
    try testing.expect(after_remove.section.tabs[0].active);
}

test "a page fills the gaps that it overlaps and does not repeat loaded entries" {
    const gpa = testing.allocator;
    var transcript: Transcript = .init(gpa);
    defer transcript.deinit();
    try transcript.addUser(.{ .text = try gpa.dupe(u8, "latest"), .id = 2000 }, false);
    try transcript.addGapsBefore(2000);
    try testing.expectEqual(3, transcript.items.items.len);

    transcript.beginPage();
    for ([_]u32{ 1000, 1010, 1040 }) |id| {
        try transcript.addUser(.{ .text = try gpa.print("{d}", .{id}), .id = id }, false);
    }
    const middle = try transcript.finishPage(.{ .from = 1000, .to = 1049, .last = 2000 }, false);
    try testing.expectEqual(Transcript.Splice{ .index = 0, .removed = 2, .inserted = 5 }, middle);
    const items = transcript.items.items;
    try testing.expectEqual(Transcript.Gap{ .from = 0, .to = 999, .rows = 1000 }, items[0].gap);
    try testing.expectEqualStrings("1010", items[2].user.text);
    try testing.expectEqual(Transcript.Gap{ .from = 1050, .to = 1999, .rows = 950 }, items[4].gap);
    try testing.expectEqualStrings("latest", items[5].user.text);

    transcript.beginPage();
    for ([_]u32{ 990, 1000, 1010 }) |id| {
        try transcript.addUser(.{ .text = try gpa.print("{d}", .{id}), .id = id }, false);
    }
    const overlapping = try transcript.finishPage(.{ .from = 990, .to = 1010, .last = 2000 }, false);
    try testing.expectEqual(Transcript.Splice{ .index = 0, .removed = 1, .inserted = 2 }, overlapping);
    try testing.expectEqual(989, transcript.items.items[0].gap.to);
    try testing.expectEqualStrings("990", transcript.items.items[1].user.text);
    try testing.expectEqualStrings("1000", transcript.items.items[2].user.text);

    transcript.beginPage();
    try transcript.addUser(.{ .text = try gpa.dupe(u8, "again"), .id = 1010 }, false);
    const loaded = try transcript.finishPage(.{ .from = 1000, .to = 1049, .last = 2000 }, false);
    try testing.expectEqual(Transcript.Splice{ .index = 0, .removed = 0, .inserted = 0 }, loaded);
    try testing.expectEqual(7, transcript.items.items.len);
}

test "the parts of a streamed reply get its id when it finishes" {
    const gpa = testing.allocator;
    var transcript: Transcript = .init(gpa);
    defer transcript.deinit();
    transcript.apply(.{ .reply_started = .{ .time = 1 } });
    transcript.apply(.{ .text_delta = try gpa.dupe(u8, "lost") });
    transcript.apply(.{ .reply_finished = .{ .id = null } });
    transcript.apply(.{ .reply_started = .{ .time = 2 } });
    transcript.apply(.{ .thinking_delta = try gpa.dupe(u8, "hm") });
    transcript.apply(.{ .text_delta = try gpa.dupe(u8, "kept") });
    transcript.apply(try makeCall(gpa, "c1"));
    transcript.apply(.{ .reply_finished = .{ .id = 7 } });
    const expected = [_]?u32{ null, 7, 7, 7 };
    try testing.expectEqual(expected.len, transcript.items.items.len);
    for (expected, transcript.items.items) |id, item| try testing.expectEqual(id, item.entryId());
}

test "the entries that showed least recently unload, and come back as the user left them" {
    const gpa = testing.allocator;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var transcript: Transcript = .init(gpa);
    defer transcript.deinit();
    for (0..1000) |id| {
        if (id == 300) {
            transcript.addPost(.{
                .text = try gpa.dupe(u8, "head\nbody"),
                .name = try gpa.dupe(u8, "note"),
                .id = 300,
            });
        } else if (id == 256) {
            try transcript.appendItem(.{ .compaction = .{
                .id = 256,
                .tokens_before = 100_000,
                .tokens_after = 20_000,
            } });
        } else {
            try transcript.appendItem(.{ .user = .{
                .text = try gpa.print("{d}", .{id}),
                .time = 0,
                .from = try gpa.dupe(u8, "agent-2"),
                .id = @intCast(id),
            } });
        }
    }
    transcript.toggleItem(300);
    try testing.expect(transcript.items.items[300].aside.open);
    try transcript.noteSeen(.{ .first = 256, .last = 383 });
    try transcript.noteSeen(.{ .first = 0, .last = 255 });
    try transcript.noteSeen(.{ .first = 384, .last = 999 });

    const before = transcript.loadedBytes();
    const cold = try transcript.coldest(arena, &.{}) orelse return error.TestUnexpectedResult;
    try testing.expectEqual(Transcript.Segment{ .index = 256, .len = 128, .from = 256, .to = 383 }, cold);
    const splice = try transcript.unload(cold, 40);
    try testing.expectEqual(Transcript.Splice{ .index = 256, .removed = 128, .inserted = 1 }, splice);
    try testing.expectEqual(Transcript.Gap{ .from = 256, .to = 383, .rows = 40 }, transcript.items.items[256].gap);
    try testing.expect(transcript.startsWithCompaction(transcript.items.items[256].gap));
    try testing.expectEqualStrings("384", transcript.items.items[257].user.text);
    try testing.expect(transcript.loadedBytes() < before);

    while (try transcript.coldest(arena, &.{.{ .first = 0, .last = 10 }})) |segment| {
        _ = try transcript.unload(segment, 1);
    }
    try testing.expectEqualStrings("10", transcript.items.items[10].user.text);
    try testing.expectEqualStrings("999", transcript.items.getLast().user.text);
    try testing.expect(transcript.items.items.len < 300);

    transcript.beginPage();
    transcript.addPost(.{
        .text = try gpa.dupe(u8, "head\nbody"),
        .name = try gpa.dupe(u8, "note"),
        .id = 300,
    });
    _ = try transcript.finishPage(.{ .from = 300, .to = 300, .last = 999 }, false);
    const index = transcript.indexOfEntry(300) orelse return error.TestUnexpectedResult;
    try testing.expect(transcript.items.items[index].aside.open);
}

test "running calls and items without an id stay loaded" {
    const gpa = testing.allocator;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    var transcript: Transcript = .init(gpa);
    defer transcript.deinit();
    transcript.apply(.{ .reply_started = .{ .time = 1 } });
    transcript.apply(try makeCall(gpa, "running"));
    transcript.apply(.{ .reply_finished = .{ .id = 0 } });
    try transcript.addUser(.{ .text = try gpa.dupe(u8, "unsaved") }, false);
    for (1..600) |id| try transcript.addUser(.{ .text = try gpa.dupe(u8, "x"), .id = @intCast(id) }, false);

    while (try transcript.coldest(arena_state.allocator(), &.{})) |segment| {
        _ = try transcript.unload(segment, 1);
    }
    try testing.expect(transcript.hasCall("running"));
    try testing.expectEqualStrings("unsaved", transcript.items.items[1].user.text);
    try testing.expectEqual(1, transcript.items.items[2].gap.from);
}

test "one of the latest entries stays loaded when an earlier entry follows it" {
    const gpa = testing.allocator;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    var transcript: Transcript = .init(gpa);
    defer transcript.deinit();
    for ([_]?u32{ 700, 0, null }) |id| {
        try transcript.addUser(.{ .text = try gpa.dupe(u8, "x"), .id = id }, false);
    }
    try testing.expectEqual(null, try transcript.coldest(arena_state.allocator(), &.{}));
}

test "a streaming reply stays whole when an earlier page loads" {
    const gpa = testing.allocator;
    var transcript: Transcript = .init(gpa);
    defer transcript.deinit();
    try transcript.addGapsBefore(10);
    transcript.setRunning(true);
    transcript.apply(.{ .reply_started = .{ .time = 5 } });
    transcript.apply(.{ .text_delta = try gpa.dupe(u8, "one ") });

    transcript.beginPage();
    transcript.apply(.{ .reply_started = .{ .time = 1 } });
    transcript.apply(.{ .text_delta = try gpa.dupe(u8, "earlier") });
    transcript.apply(.{ .reply_finished = .{ .id = 4 } });
    _ = try transcript.finishPage(.{ .from = 0, .to = 9, .last = 10 }, true);

    transcript.apply(.{ .text_delta = try gpa.dupe(u8, "two") });
    transcript.apply(.{ .thinking_delta = try gpa.dupe(u8, "hm") });
    const items = transcript.items.items;
    try testing.expectEqual(3, items.len);
    try testing.expectEqualStrings("earlier", items[0].assistant.text.items);
    try testing.expectEqualStrings("one two", items[1].assistant.text.items);
    try testing.expectEqual(5, items[2].thinking.time);
}

test "the images of dropped items are freed" {
    const gpa = testing.allocator;
    var transcript: Transcript = .init(gpa);
    defer transcript.deinit();
    const addImage = struct {
        fn add(to: *Transcript) !void {
            const shown = try attachments.fromImages(gpa, &.{
                .{ .media_type = images.mime_png, .data = images.test_png },
            });
            try to.addUser(.{
                .text = try gpa.dupe(u8, "see"),
                .occurrences = shown.occurrences,
                .payloads = shown.payloads,
                .id = 5,
            }, true);
        }
    }.add;
    try addImage(&transcript);
    try testing.expectEqual(1, transcript.images.entries.count());

    transcript.beginPage();
    try addImage(&transcript);
    _ = try transcript.finishPage(.{ .from = 0, .to = 5, .last = 5 }, false);
    try testing.expectEqual(1, transcript.images.entries.count());

    transcript.beginPage();
    transcript.discardPage();
    try testing.expectEqual(0, transcript.images.entries.count());
}

test "a gap splits before each compaction that it holds" {
    const gpa = testing.allocator;
    var transcript: Transcript = .init(gpa);
    defer transcript.deinit();
    try transcript.addGapsBefore(100);
    const generation = transcript.generation;
    try transcript.noteCompaction(0);
    try testing.expect(transcript.generation != generation);
    for ([_]u32{ 60, 0, 25, 60 }) |id| try transcript.noteCompaction(id);
    const splice = try transcript.splitGap(0) orelse return error.TestUnexpectedResult;
    try testing.expectEqual(Transcript.Splice{ .index = 0, .removed = 1, .inserted = 3 }, splice);
    for ([_][2]u32{ .{ 0, 24 }, .{ 25, 59 }, .{ 60, 99 } }, transcript.items.items) |ids, item| {
        try testing.expectEqual(ids, [2]u32{ item.gap.from, item.gap.to });
        try testing.expectEqual(ids[1] - ids[0] + 1, item.gap.rows);
        try testing.expect(transcript.startsWithCompaction(item.gap));
    }
    try testing.expectEqual(null, try transcript.splitGap(1));
}

test "attachment rows retain pasted text for inspection" {
    const gpa = testing.allocator;
    var tx: Transcript = .init(gpa);
    defer tx.deinit();
    try tx.addUser(.{
        .text = try gpa.dupe(u8, "[paste]"),
        .occurrences = try attachments.dupeOccurrences(gpa, &.{.{ .range = .{ .start = 0, .end = 7 }, .payload = 0 }}),
        .payloads = try attachments.dupePayloads(gpa, &.{.{ .paste = "log output" }}),
        .time = 0,
    }, false);
    const rows = tx.items.items[0].user.attachments;
    try testing.expectEqual(1, rows.len);
    try testing.expectEqualStrings("log output", rows[0].raw_text);
}
