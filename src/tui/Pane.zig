//! A view of one agent's feed with its own scroll, selection and prompt box.

const std = @import("std");

const attachments = @import("../protocol/attachments.zig");
const ui_content = @import("../protocol/content.zig");
const editors = @import("editor.zig");
const Feed = @import("Feed.zig");
const View = @import("view/root.zig").View;
const row_view = @import("view/row.zig");

const Pane = @This();

/// The feed that the pane shows. Panes on the same agent share it.
feed: *Feed,
editor: editors.Editor,
view: View,
/// True when the summary row of the agent's running jobs shows each job.
jobs_expanded: bool = false,
/// The row above the pane while several panes show.
bar: []const row_view.Segment = &.{},

/// Allocates a pane on `feed` with `gpa`. `destroy` frees it.
pub fn create(gpa: std.mem.Allocator, io: std.Io, feed: *Feed) std.mem.Allocator.Error!*Pane {
    const self = try gpa.create(Pane);
    self.* = .{
        .feed = feed,
        .editor = .init(gpa),
        .view = .init(gpa, io),
    };
    return self;
}

/// Frees the pane. The feed stays.
pub fn destroy(self: *Pane, gpa: std.mem.Allocator) void {
    self.editor.deinit();
    self.view.deinit();
    gpa.destroy(self);
}

/// Prepends returned prompt text and attachments to the editor separated by
/// blank lines, skipping entries that have neither non-whitespace text nor
/// attachments.
pub fn restore(self: *Pane, text: []const u8, items: []const attachments.PromptAttachment) !void {
    const has_text = std.mem.trim(u8, text, &std.ascii.whitespace).len > 0;
    if (!has_text and items.len == 0) {
        return;
    }
    if (has_text) {
        const empty_draft = std.mem.trim(u8, self.editor.slice(), &std.ascii.whitespace).len == 0;
        if (empty_draft and self.editor.pastes.items.len == 0) {
            self.editor.clear();
        } else {
            self.editor.cursor = 0;
            try self.editor.insert("\n\n");
            self.editor.cursor = 0;
        }
        try self.editor.insert(text);
    }
    var images: std.ArrayList(ui_content.Image) = .empty;
    defer images.deinit(self.editor.gpa);
    for (items) |item| switch (item.kind) {
        .image => |img| try images.append(self.editor.gpa, img),
        .paste, .reference => {},
    };
    try self.editor.restoreImages(images.items);
    self.editor.cursor = self.editor.text.items.len;
}
