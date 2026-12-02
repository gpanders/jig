//! Semantic prompts initiated by the core. Each UI decides how to present them
//! and sends one reply (or cancellation) back to the core.

const std = @import("std");
const owned = @import("../owned.zig");

const content = @import("content.zig");
pub const Ended = @import("Ended.zig");

const Allocator = std.mem.Allocator;
const Block = content.Block;

pub const Item = struct {
    label: []const u8,
    detail: []const u8 = "",
};

pub const Confirm = struct {
    text: Block = .{},
};

pub const Select = struct {
    title: []const u8 = "",
    items: []const Item = &.{},
    selected: u32 = 0,
};

pub const Input = struct {
    prompt: []const u8 = "",
    value: []const u8 = "",
    placeholder: []const u8 = "",
};

pub const Body = union(enum) {
    confirm: Confirm,
    select: Select,
    input: Input,

    pub fn dupe(self: Body, gpa: Allocator) Allocator.Error!Body {
        return owned.dupe(gpa, self);
    }

    pub fn deinit(self: Body, gpa: Allocator) void {
        owned.deinit(gpa, self);
    }
};

pub const Dialog = struct {
    /// Monotonic dialog ID, never reused.
    id: u32,
    body: Body,

    pub fn dupe(self: Dialog, gpa: Allocator) Allocator.Error!Dialog {
        return owned.dupe(gpa, self);
    }

    pub fn deinit(self: Dialog, gpa: Allocator) void {
        owned.deinit(gpa, self);
    }
};

pub const Answer = union(enum) {
    confirm: bool,
    select: u32,
    input: []const u8,
    cancel,

    pub fn dupe(self: Answer, gpa: Allocator) Allocator.Error!Answer {
        return owned.dupe(gpa, self);
    }

    pub fn deinit(self: Answer, gpa: Allocator) void {
        owned.deinit(gpa, self);
    }
};

/// User answer or cancellation for an open dialog.
pub const Reply = struct {
    id: u32,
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

test "Dialog and Reply copies own all strings and items" {
    const block: Block = try .init(testing.allocator, &.{.{ .text = "Continue?" }});
    defer block.deinit(testing.allocator);

    const dialogs = [_]Dialog{
        .{ .id = 1, .body = .{ .confirm = .{ .text = block } } },
        .{ .id = 2, .body = .{ .select = .{
            .title = "Model",
            .items = &.{ .{ .label = "a", .detail = "fast" }, .{ .label = "b" } },
            .selected = 1,
        } } },
        .{ .id = 3, .body = .{ .input = .{ .prompt = "Branch", .value = "fix-", .placeholder = "name" } } },
    };
    for (dialogs) |original| {
        const copy = try original.dupe(testing.allocator);
        defer copy.deinit(testing.allocator);
        try testing.expectEqualDeep(original, copy);
    }

    const replies = [_]Reply{
        .{ .id = 1, .answer = .{ .confirm = true } },
        .{ .id = 2, .answer = .{ .select = 1 } },
        .{ .id = 3, .answer = .{ .input = "fix-bug" } },
        .{ .id = 4, .answer = .cancel },
    };
    for (replies) |original| {
        const copy = try original.dupe(testing.allocator);
        defer copy.deinit(testing.allocator);
        try testing.expectEqualDeep(original, copy);
    }

    const Check = struct {
        fn run(gpa: Allocator, dialog: Dialog) Allocator.Error!void {
            const copy = try dialog.dupe(gpa);
            copy.deinit(gpa);
        }
    };
    for (dialogs) |original| {
        try testing.checkAllAllocationFailures(testing.allocator, Check.run, .{original});
    }
}
