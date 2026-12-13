//! Semantic prompts initiated by the core. Each UI decides how to present them
//! and sends one reply (or cancellation) back to the core.

const std = @import("std");
const owned = @import("../base/owned.zig");

const content = @import("content.zig");
pub const Ended = @import("Ended.zig");

const Allocator = std.mem.Allocator;
const Block = content.Block;

/// One answer the user can choose.
pub const Option = struct {
    /// Option name.
    label: []const u8,
    /// Additional explanation.
    detail: []const u8 = "",
    /// Optional right-aligned secondary badge or shortcut (e.g. `ctrl+m`).
    hint: []const u8 = "",
    /// Set when the user types the answer for this option.
    input: ?Input = null,
};

/// Editable text for an option.
pub const Input = struct {
    /// Initial text.
    value: []const u8 = "",
    /// Hint for an empty field.
    placeholder: []const u8 = "",
};

/// One prompt with a list of options.
pub const Question = struct {
    /// A short name for the question, such as for a tab.
    header: []const u8 = "",
    /// Question prompt.
    text: Block = .{},
    /// Choices in display order.
    options: []const Option = &.{},
    /// Whether the user can choose more than one option.
    multiple: bool = false,
    /// The options chosen at first.
    selected: []const u32 = &.{},
};

/// Questions shown to the user together and answered at once.
pub const Dialog = struct {
    /// Monotonic dialog ID, never reused.
    id: u32,
    /// The id of the agent that asks. Empty when no agent asks, and then
    /// the dialog holds up every agent.
    agent: []const u8 = "",
    /// What the asking agent shows while it waits for the answer, such as
    /// "Waiting for permission". The core always sets it.
    activity: []const u8 = "",
    /// Questions in answer order.
    questions: []const Question,

    pub fn dupe(self: Dialog, gpa: Allocator) Allocator.Error!Dialog {
        return owned.dupe(gpa, self);
    }

    pub fn deinit(self: Dialog, gpa: Allocator) void {
        owned.deinit(gpa, self);
    }
};

/// A chosen option. `text` holds what the user typed for an option with
/// `input`.
pub const Choice = struct {
    /// Zero-based option index within the question.
    index: u32,
    /// User input for an editable option.
    text: ?[]const u8 = null,
};

/// An object with either `chosen` or `cancel`.
pub const Answer = union(enum) {
    /// The choices for each question, in order.
    chosen: []const []const Choice,
    /// Cancel the entire dialog.
    cancel,

    /// The first choice for the first question, or null when there is none.
    pub fn first(self: Answer) ?Choice {
        return switch (self) {
            .chosen => |chosen| if (chosen.len > 0 and chosen[0].len > 0) chosen[0][0] else null,
            .cancel => null,
        };
    }

    pub fn dupe(self: Answer, gpa: Allocator) Allocator.Error!Answer {
        return owned.dupe(gpa, self);
    }

    pub fn deinit(self: Answer, gpa: Allocator) void {
        owned.deinit(gpa, self);
    }
};

/// User answer or cancellation for an open dialog.
pub const Reply = struct {
    /// Open dialog id.
    id: u32,
    /// Selections or cancellation.
    answer: Answer,

    pub fn dupe(self: Reply, gpa: Allocator) Allocator.Error!Reply {
        return owned.dupe(gpa, self);
    }

    pub fn deinit(self: Reply, gpa: Allocator) void {
        owned.deinit(gpa, self);
    }
};

/// Receives the single reply or cancellation for an open dialog.
pub const Handler = struct {
    ctx: *anyopaque,
    /// Handles `reply` asynchronously without blocking the caller. Copies
    /// `reply` if retained and invokes `ended` once from any task when done.
    /// Without the memory to handle the reply, it fails and does not call `ended`.
    deliver: *const fn (ctx: *anyopaque, reply: Reply, ended: Ended) error{OutOfMemory}!void,
};

const testing = std.testing;

test "Dialog and Reply copies own all strings and options" {
    const block: Block = try .init(testing.allocator, &.{.{ .text = "Continue?" }});
    defer block.deinit(testing.allocator);

    const dialog: Dialog = .{ .id = 1, .questions = &.{
        .{ .text = block, .options = &.{ .{ .label = "Yes" }, .{ .label = "No" } }, .selected = &.{1} },
        .{
            .header = "Model",
            .options = &.{
                .{ .label = "a", .detail = "fast" },
                .{ .label = "Other", .input = .{ .value = "x", .placeholder = "name" } },
            },
            .multiple = true,
        },
    } };
    const copy = try dialog.dupe(testing.allocator);
    defer copy.deinit(testing.allocator);
    try testing.expectEqualDeep(dialog, copy);

    const replies = [_]Reply{
        .{ .id = 1, .answer = .{ .chosen = &.{
            &.{.{ .index = 0 }},
            &.{ .{ .index = 0 }, .{ .index = 1, .text = "fix-bug" } },
        } } },
        .{ .id = 2, .answer = .cancel },
    };
    for (replies) |original| {
        const reply = try original.dupe(testing.allocator);
        defer reply.deinit(testing.allocator);
        try testing.expectEqualDeep(original, reply);
    }

    const Check = struct {
        fn run(gpa: Allocator, original: Dialog) Allocator.Error!void {
            const made = try original.dupe(gpa);
            made.deinit(gpa);
        }
    };
    try testing.checkAllAllocationFailures(testing.allocator, Check.run, .{dialog});
}
