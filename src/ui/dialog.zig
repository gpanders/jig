//! Semantic prompts initiated by the core. Each UI decides how to present them
//! and sends one reply (or cancellation) back to the core.

const std = @import("std");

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
        return switch (self) {
            .confirm => |confirm| .{ .confirm = .{ .text = try confirm.text.dupe(gpa) } },
            .select => |select| select: {
                const title = try gpa.dupe(u8, select.title);
                errdefer gpa.free(title);
                const items = try dupeItems(gpa, select.items);
                break :select .{ .select = .{
                    .title = title,
                    .items = items,
                    .selected = select.selected,
                } };
            },
            .input => |input| input: {
                const prompt = try gpa.dupe(u8, input.prompt);
                errdefer gpa.free(prompt);
                const value = try gpa.dupe(u8, input.value);
                errdefer gpa.free(value);
                const placeholder = try gpa.dupe(u8, input.placeholder);
                break :input .{ .input = .{
                    .prompt = prompt,
                    .value = value,
                    .placeholder = placeholder,
                } };
            },
        };
    }

    pub fn deinit(self: Body, gpa: Allocator) void {
        switch (self) {
            .confirm => |confirm| confirm.text.deinit(gpa),
            .select => |select| {
                gpa.free(select.title);
                freeItems(gpa, select.items);
            },
            .input => |input| {
                gpa.free(input.prompt);
                gpa.free(input.value);
                gpa.free(input.placeholder);
            },
        }
    }
};

fn dupeItems(gpa: Allocator, items: []const Item) Allocator.Error![]const Item {
    const copy = try gpa.alloc(Item, items.len);
    var made: usize = 0;
    errdefer {
        for (copy[0..made]) |item| {
            gpa.free(item.label);
            gpa.free(item.detail);
        }
        gpa.free(copy);
    }
    for (items, copy) |item, *out| {
        const label = try gpa.dupe(u8, item.label);
        errdefer gpa.free(label);
        out.* = .{ .label = label, .detail = try gpa.dupe(u8, item.detail) };
        made += 1;
    }
    return copy;
}

fn freeItems(gpa: Allocator, items: []const Item) void {
    for (items) |item| {
        gpa.free(item.label);
        gpa.free(item.detail);
    }
    gpa.free(items);
}

pub const Dialog = struct {
    /// Monotonic dialog ID, never reused.
    id: u32,
    body: Body,

    pub fn dupe(self: Dialog, gpa: Allocator) Allocator.Error!Dialog {
        return .{ .id = self.id, .body = try self.body.dupe(gpa) };
    }

    pub fn deinit(self: Dialog, gpa: Allocator) void {
        self.body.deinit(gpa);
    }
};

pub const Answer = union(enum) {
    confirm: bool,
    select: u32,
    input: []const u8,
    cancel,

    pub fn dupe(self: Answer, gpa: Allocator) Allocator.Error!Answer {
        return switch (self) {
            .confirm => |yes| .{ .confirm = yes },
            .select => |index| .{ .select = index },
            .input => |text| .{ .input = try gpa.dupe(u8, text) },
            .cancel => .cancel,
        };
    }

    pub fn deinit(self: Answer, gpa: Allocator) void {
        switch (self) {
            .input => |text| gpa.free(text),
            .confirm, .select, .cancel => {},
        }
    }
};

/// User answer or cancellation for an open dialog.
pub const Reply = struct {
    id: u32,
    answer: Answer,

    pub fn dupe(self: Reply, gpa: Allocator) Allocator.Error!Reply {
        return .{ .id = self.id, .answer = try self.answer.dupe(gpa) };
    }

    pub fn deinit(self: Reply, gpa: Allocator) void {
        self.answer.deinit(gpa);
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
