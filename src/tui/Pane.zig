//! A view of one agent's feed with its own scroll, selection and prompt box.

const std = @import("std");

const attachments = @import("../protocol/attachments.zig");
const completions = @import("completion.zig");
const editors = @import("editor.zig");
const Feed = @import("Feed.zig");
const view_completion = @import("view/completion.zig");
const View = @import("view/root.zig").View;
const row_view = @import("view/row.zig");

const Pane = @This();

/// The feed that the pane shows. Panes on the same agent share it.
feed: *Feed,
editor: editors.Editor,
completion: completions.Controller,
completion_menu: view_completion.CompletionMenu = .{},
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
        .completion = .init(gpa),
        .view = .init(gpa, io),
    };
    return self;
}

/// Frees the pane. The feed stays.
pub fn destroy(self: *Pane, gpa: std.mem.Allocator) void {
    self.completion.deinit();
    self.editor.deinit();
    self.view.deinit();
    gpa.destroy(self);
}

/// Prepends returned prompt text and attachments to the editor using exact
/// byte ranges, rebasing existing draft markers and reference annotations.
pub fn restore(
    self: *Pane,
    text: []const u8,
    items: []const attachments.PromptAttachment,
    providers: []const attachments.AttachmentProvider,
) !void {
    self.completion.dismiss();
    self.completion_menu.reset();
    try self.editor.restoreAttachments(text, items, providers);
}
