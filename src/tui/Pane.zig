//! A view of one agent's feed with its own scroll, selection and prompt box.

const Pane = @This();

const std = @import("std");
const editors = @import("editor.zig");
const Feed = @import("Feed.zig");
const View = @import("view/root.zig").View;
const row_view = @import("view/row.zig");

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

/// Prepends returned prompt text to the editor separated by blank lines,
/// skipping whitespace-only entries.
pub fn restore(self: *Pane, text: []const u8) !void {
    if (std.mem.trim(u8, text, &std.ascii.whitespace).len == 0) {
        return;
    }
    if (std.mem.trim(u8, self.editor.slice(), &std.ascii.whitespace).len == 0) {
        self.editor.clear();
    } else {
        self.editor.cursor = 0;
        try self.editor.insert("\n\n");
        self.editor.cursor = 0;
    }
    try self.editor.insert(text);
    self.editor.cursor = self.editor.text.items.len;
}
