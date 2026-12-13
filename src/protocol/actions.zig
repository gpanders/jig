//! Actions available to UIs and extensions.
//!
//! UIs register their own action names on attach. Core actions activate by
//! state: `interrupt` during a run, `compact` while idle, `stop` while an
//! agent runs or has jobs, `recall` while the user's prompts are queued, and
//! `send_now` while prompts are queued during a run. A running call offers
//! its actions as `tool.action`.

const std = @import("std");
const owned = @import("../base/owned.zig");

pub const Ended = @import("Ended.zig");

const Allocator = std.mem.Allocator;

/// An action of the core that can run now.
pub const Available = struct {
    /// Action name (e.g. `interrupt` or `tool.background`).
    name: []const u8,
    /// Human-readable label (e.g. `Run in background`).
    label: []const u8,
    /// Optional longer description shown in pickers and palettes.
    description: []const u8 = "",
    /// Where the action was registered.
    source: Source = .core,

    /// Where an action comes from.
    pub const Source = enum {
        /// The core or one of its tools, while their state allows it.
        core,
        /// A command that an extension registered.
        extension,
    };
};

/// One extension action with its optional UI name scope (empty means every UI).
pub const Scoped = struct {
    available: Available,
    ui: []const []const u8 = &.{},

    pub fn allows(self: Scoped, ui_name: ?[]const u8) bool {
        if (self.ui.len == 0) return true;
        const name = ui_name orelse return false;
        for (self.ui) |allowed| {
            if (std.mem.eql(u8, allowed, name)) return true;
        }
        return false;
    }
};

pub fn sameAvailable(x: Available, y: Available) bool {
    return std.mem.eql(u8, x.name, y.name) and
        std.mem.eql(u8, x.label, y.label) and
        std.mem.eql(u8, x.description, y.description) and
        x.source == y.source;
}

pub fn sameList(a: []const Available, b: []const Available) bool {
    if (a.len != b.len) return false;
    for (a, b) |x, y| {
        if (!sameAvailable(x, y)) return false;
    }
    return true;
}

pub fn sameScopedList(a: []const Scoped, b: []const Scoped) bool {
    if (a.len != b.len) return false;
    for (a, b) |x, y| {
        if (!sameAvailable(x.available, y.available)) return false;
        if (x.ui.len != y.ui.len) return false;
        for (x.ui, y.ui) |ux, uy| {
            if (!std.mem.eql(u8, ux, uy)) return false;
        }
    }
    return true;
}

pub fn copyScopedList(gpa: Allocator, list: []const Scoped) Allocator.Error![]const Scoped {
    return owned.dupe(gpa, list);
}

pub fn freeScopedList(gpa: Allocator, list: []const Scoped) void {
    owned.deinit(gpa, list);
}

pub fn allows(action: Available, ui_name: ?[]const u8, scoped: []const Scoped) bool {
    if (action.source != .extension) return true;
    for (scoped) |entry| {
        if (std.mem.eql(u8, entry.available.name, action.name)) return entry.allows(ui_name);
    }
    return true;
}

pub fn filterForUi(
    gpa: Allocator,
    list: []const Available,
    ui_name: ?[]const u8,
    scoped: []const Scoped,
) Allocator.Error![]Available {
    var count: usize = 0;
    for (list) |action| {
        if (allows(action, ui_name, scoped)) count += 1;
    }
    const out = try gpa.alloc(Available, count);
    var made: usize = 0;
    errdefer {
        for (out[0..made]) |action| owned.deinit(gpa, action);
        gpa.free(out);
    }
    for (list) |action| {
        if (!allows(action, ui_name, scoped)) continue;
        out[made] = try owned.dupe(gpa, action);
        made += 1;
    }
    return out;
}

pub fn copyList(gpa: Allocator, list: []const Available) Allocator.Error![]Available {
    return copyConcat(gpa, list, &.{});
}

pub fn copyConcat(gpa: Allocator, first: []const Available, second: []const Available) Allocator.Error![]Available {
    const copied = try gpa.alloc(Available, first.len + second.len);
    var made: usize = 0;
    errdefer {
        for (copied[0..made]) |action| owned.deinit(gpa, action);
        gpa.free(copied);
    }
    for ([_][]const Available{ first, second }) |slice| {
        for (slice) |action| {
            copied[made] = try owned.dupe(gpa, action);
            made += 1;
        }
    }
    return copied;
}

pub fn freeList(gpa: Allocator, list: []const Available) void {
    owned.deinit(gpa, list);
}

/// Action handled locally by a UI.
pub const UiAction = struct {
    /// Action name without the UI prefix.
    name: []const u8,
};

pub fn dupeUiActions(gpa: Allocator, list: []const UiAction) Allocator.Error![]const UiAction {
    return owned.dupe(gpa, list);
}

pub fn freeUiActions(gpa: Allocator, list: []const UiAction) void {
    owned.deinit(gpa, list);
}

pub const interrupt: Available = .{ .name = "interrupt", .label = "Interrupt", .description = "Stop the active run" };
/// Ends the run and stops the jobs of the agent.
pub const stop: Available = .{ .name = "stop", .label = "Stop", .description = "Stop the agent and its jobs" };
/// Returns the user's queued prompts to the editor while the current run
/// continues.
pub const recall: Available = .{
    .name = "recall",
    .label = "Recall queued",
    .description = "Return queued prompts to the editor",
};
/// Interrupts the active turn and sends queued prompts immediately.
pub const send_now: Available = .{
    .name = "send_now",
    .label = "Send now",
    .description = "Interrupt and send queued prompts",
};
/// Accepts `{ instructions = "..." }` as JSON arguments.
pub const compact: Available = .{
    .name = "compact",
    .label = "Compact",
    .description = "Summarize earlier conversation",
};
/// Stops a running foreground tool call without aborting the turn.
pub const tool_stop: Available = .{
    .name = "tool.stop",
    .label = "Stop",
    .description = "Stop the running tool call",
};
/// Moves a running foreground tool call to a background job.
pub const tool_background: Available = .{
    .name = "tool.background",
    .label = "Run in background",
    .description = "Move running tool to background",
};

/// Dispatches the functions of extension actions asynchronously.
pub const Caller = struct {
    pub const Changed = struct {
        ctx: *anyopaque,
        notify: *const fn (ctx: *anyopaque) void,
    };

    pub const Outcome = union(enum) {
        /// JSON-encoded return value, or empty when the action returned nothing.
        ok: []const u8,
        /// Error message when the action failed or was interrupted.
        err: []const u8,
    };

    pub const Done = struct {
        ctx: *anyopaque,
        run: *const fn (ctx: *anyopaque, outcome: Outcome) void,

        pub const nobody: Done = .{ .ctx = undefined, .run = ignore };

        pub fn call(self: Done, outcome: Outcome) void {
            self.run(self.ctx, outcome);
        }

        fn ignore(_: *anyopaque, _: Outcome) void {}
    };

    ctx: *anyopaque,
    /// Starts `function` with optional `args_json`, the invoking client's
    /// serial (null when triggered internally) and the id of the agent
    /// that it runs for, without blocking. Invokes `done` from any task
    /// when finished.
    call: *const fn (
        ctx: *anyopaque,
        function: i32,
        args_json: []const u8,
        peer: ?u32,
        agent: []const u8,
        done: Done,
    ) error{OutOfMemory}!void,
    /// Stops all running action functions.
    stop: *const fn (ctx: *anyopaque) void,
    /// Returns registered extension actions allocated in `arena`.
    list: ?*const fn (ctx: *anyopaque, arena: Allocator) Allocator.Error![]const Scoped = null,
    /// Looks up a registered extension action's function ref by `name`.
    lookup: ?*const fn (ctx: *anyopaque, name: []const u8) ?i32 = null,
    /// Registers or clears the callback invoked when extension actions change.
    set_changed: ?*const fn (ctx: *anyopaque, changed: ?Changed) void = null,
};
