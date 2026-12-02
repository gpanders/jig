//! Actions available to UIs and extensions.
//!
//! UIs register their own action names on attach. Core actions activate by
//! state: `interrupt` during a run, `compact` while idle, `recall` while
//! prompts are queued, and active tool actions as `tool.action`.

const std = @import("std");

pub const Ended = @import("Ended.zig");

const Allocator = std.mem.Allocator;

pub const Available = struct {
    /// Action name (e.g. `interrupt` or `bash.background`).
    name: []const u8,
    /// Human-readable label (e.g. `Run in background`).
    label: []const u8,
    /// Optional longer description shown in pickers and palettes.
    description: []const u8 = "",
    source: Source = .core,

    /// Where an action comes from.
    pub const Source = enum {
        /// The core or one of its tools, while their state allows it.
        core,
        /// A command that an extension registered.
        extension,
    };
};

pub fn sameList(a: []const Available, b: []const Available) bool {
    if (a.len != b.len) return false;
    for (a, b) |x, y| {
        if (!std.mem.eql(u8, x.name, y.name) or
            !std.mem.eql(u8, x.label, y.label) or
            !std.mem.eql(u8, x.description, y.description) or
            x.source != y.source) return false;
    }
    return true;
}

pub fn copyList(gpa: Allocator, list: []const Available) Allocator.Error![]Available {
    return copyConcat(gpa, list, &.{});
}

pub fn copyConcat(gpa: Allocator, first: []const Available, second: []const Available) Allocator.Error![]Available {
    const copied = try gpa.alloc(Available, first.len + second.len);
    var made: usize = 0;
    errdefer {
        for (copied[0..made]) |action| {
            gpa.free(action.name);
            gpa.free(action.label);
            gpa.free(action.description);
        }
        gpa.free(copied);
    }
    for ([_][]const Available{ first, second }) |slice| {
        for (slice) |action| {
            const name = try gpa.dupe(u8, action.name);
            errdefer gpa.free(name);
            const label = try gpa.dupe(u8, action.label);
            errdefer gpa.free(label);
            copied[made] = .{
                .name = name,
                .label = label,
                .description = try gpa.dupe(u8, action.description),
                .source = action.source,
            };
            made += 1;
        }
    }
    return copied;
}

pub fn freeList(gpa: Allocator, list: []const Available) void {
    for (list) |action| {
        gpa.free(action.name);
        gpa.free(action.label);
        gpa.free(action.description);
    }
    gpa.free(list);
}

/// Action handled locally by a UI.
pub const UiAction = struct {
    name: []const u8,
};

pub fn dupeUiActions(gpa: Allocator, list: []const UiAction) Allocator.Error![]const UiAction {
    const copy = try gpa.alloc(UiAction, list.len);
    var made: usize = 0;
    errdefer {
        for (copy[0..made]) |action| gpa.free(action.name);
        gpa.free(copy);
    }
    for (list, copy) |action, *out| {
        out.* = .{ .name = try gpa.dupe(u8, action.name) };
        made += 1;
    }
    return copy;
}

pub fn freeUiActions(gpa: Allocator, list: []const UiAction) void {
    for (list) |action| gpa.free(action.name);
    gpa.free(list);
}

pub const interrupt: Available = .{ .name = "interrupt", .label = "Interrupt", .description = "Stop the active run" };
/// Returns queued prompts to the editor while the current run continues.
pub const recall: Available = .{
    .name = "recall",
    .label = "Recall queued",
    .description = "Return queued prompts to the editor",
};
/// Interrupts the active turn and sends queued prompts immediately.
pub const send_now: Available = .{
    .name = "send_now",
    .label = "Send now",
    .description = "Interrupt the agent and send queued prompts now",
};
/// Accepts `{ instructions = "..." }` as JSON arguments.
pub const compact: Available = .{
    .name = "compact",
    .label = "Compact session",
    .description = "Summarize earlier conversation",
};

/// Dispatches the functions of extension actions asynchronously.
pub const Caller = struct {
    pub const Changed = struct {
        ctx: *anyopaque,
        notify: *const fn (ctx: *anyopaque) void,
    };

    ctx: *anyopaque,
    /// Starts `function` with optional `args_json` without blocking. Invokes
    /// `ended` from any task when finished.
    call: *const fn (ctx: *anyopaque, function: i32, args_json: []const u8, ended: Ended) error{OutOfMemory}!void,
    /// Stops all running action functions.
    stop: *const fn (ctx: *anyopaque) void,
    /// Returns registered extension actions allocated in `arena`.
    list: ?*const fn (ctx: *anyopaque, arena: Allocator) Allocator.Error![]const Available = null,
    /// Looks up a registered extension action's function ref by `name`.
    lookup: ?*const fn (ctx: *anyopaque, name: []const u8) ?i32 = null,
    /// Registers or clears the callback invoked when extension actions change.
    set_changed: ?*const fn (ctx: *anyopaque, changed: ?Changed) void = null,
};
