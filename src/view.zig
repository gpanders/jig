//! The TUI view: vxfw widgets that draw the transcript, the prompt and the rows
//! around them.

const std = @import("std");

pub const block = @import("view/block.zig");
pub const chrome = @import("view/chrome.zig");
pub const prompt = @import("view/prompt.zig");
pub const root = @import("view/root.zig");
pub const transcript = @import("view/transcript.zig");

test {
    std.testing.refAllDecls(@This());
}
