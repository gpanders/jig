//! Actions and key bindings.
//!
//! UIs register their own actions on attach. Core actions activate by state:
//! `interrupt` during a run, `compact` while idle, `recall` while prompts are
//! queued, and active tool actions as `tool.action`.

const std = @import("std");

const keys = @import("keys.zig");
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

/// Action handled locally by a UI along with its default key bindings.
pub const UiAction = struct {
    name: []const u8,
    keys: []const []const u8 = &.{},
};

pub fn dupeUiActions(gpa: Allocator, list: []const UiAction) Allocator.Error![]const UiAction {
    const copy = try gpa.alloc(UiAction, list.len);
    var made: usize = 0;
    errdefer {
        for (copy[0..made]) |action| freeUiAction(gpa, action);
        gpa.free(copy);
    }
    for (list, copy) |action, *out| {
        const name = try gpa.dupe(u8, action.name);
        errdefer gpa.free(name);
        const bound = try gpa.alloc([]const u8, action.keys.len);
        var duped: usize = 0;
        errdefer {
            for (bound[0..duped]) |key| gpa.free(key);
            gpa.free(bound);
        }
        for (action.keys, bound) |key, *slot| {
            slot.* = try gpa.dupe(u8, key);
            duped += 1;
        }
        out.* = .{ .name = name, .keys = bound };
        made += 1;
    }
    return copy;
}

pub fn freeUiActions(gpa: Allocator, list: []const UiAction) void {
    for (list) |action| freeUiAction(gpa, action);
    gpa.free(list);
}

fn freeUiAction(gpa: Allocator, action: UiAction) void {
    for (action.keys) |key| gpa.free(key);
    gpa.free(action.keys);
    gpa.free(action.name);
}

pub const interrupt: Available = .{ .name = "interrupt", .label = "Interrupt", .description = "Stop the active run" };
/// Returns queued prompts to the editor while the current run continues.
pub const recall: Available = .{
    .name = "recall",
    .label = "Recall queued",
    .description = "Return queued prompts to the editor",
};
/// Accepts `{ instructions = "..." }` as JSON arguments.
pub const compact: Available = .{
    .name = "compact",
    .label = "Compact session",
    .description = "Summarize earlier conversation",
};

/// Default core key bindings, oldest first (newer bindings take precedence).
pub const defaults = [_]struct { []const u8, []const u8 }{
    .{ "ctrl+c", "interrupt" },
    .{ "esc", "interrupt" },
    .{ "alt+up", "recall" },
    .{ "alt+x", "bash.stop" },
    .{ "alt+b", "bash.background" },
};

/// Target invoked by a key binding.
pub const Action = union(enum) {
    name: []const u8,
    /// Lua registry reference for a bound extension function.
    function: i32,
};

pub const Binding = struct {
    /// Monotonic binding ID, never reused.
    id: u32,
    key: keys.Key,
    action: Action,
    args_json: []const u8 = "",
    of_ui: bool = false,
};

/// Dispatches key-bound and named extension action functions asynchronously.
pub const Caller = struct {
    ctx: *anyopaque,
    /// Starts `function` with optional `args_json` without blocking. Invokes
    /// `ended` from any task when finished.
    call: *const fn (ctx: *anyopaque, function: i32, args_json: []const u8, ended: Ended) error{OutOfMemory}!void,
    /// Stops all running key-bound and action functions.
    stop: *const fn (ctx: *anyopaque) void,
    /// Returns registered extension actions allocated in `arena`.
    list: ?*const fn (ctx: *anyopaque, arena: Allocator) Allocator.Error![]const Available = null,
    /// Looks up a registered extension action's function ref by `name`.
    lookup: ?*const fn (ctx: *anyopaque, name: []const u8) ?i32 = null,
};

/// Thread-safe key binding table.
pub const Bindings = struct {
    gpa: Allocator,
    io: std.Io,
    lock: std.Io.Mutex = .init,
    list: std.ArrayList(Binding) = .empty,
    /// Keys or `(key, action)` pairs removed by `unbind`, skipped when a UI attaches later.
    removed: std.ArrayList(Removed) = .empty,
    next_id: u32 = 1,
    changed: ?Changed = null,

    const Removed = struct {
        key: keys.Key,
        /// Null removes every UI default on `key`; otherwise only that action.
        action: ?[]const u8 = null,
    };

    pub const Changed = struct {
        ctx: *anyopaque,
        notify: *const fn (ctx: *anyopaque) void,
    };

    pub fn init(gpa: Allocator, io: std.Io) Allocator.Error!Bindings {
        var self: Bindings = .{ .gpa = gpa, .io = io };
        errdefer self.deinit();
        for (defaults) |entry| {
            try self.bind(keys.parse(entry[0]) catch unreachable, .{ .name = entry[1] }, "");
        }
        return self;
    }

    pub fn deinit(self: *Bindings) void {
        for (self.list.items) |binding| self.free(binding);
        self.list.deinit(self.gpa);
        for (self.removed.items) |entry| {
            if (entry.action) |action| self.gpa.free(action);
        }
        self.removed.deinit(self.gpa);
        self.* = undefined;
    }

    fn free(self: *Bindings, binding: Binding) void {
        switch (binding.action) {
            .name => |name| self.gpa.free(name),
            .function => {},
        }
        self.gpa.free(binding.args_json);
    }

    /// Binds `key` to `action`. Copies the strings.
    pub fn bind(
        self: *Bindings,
        key: keys.Key,
        action: Action,
        args_json: []const u8,
    ) Allocator.Error!void {
        const owned: Action = switch (action) {
            .name => |name| .{ .name = try self.gpa.dupe(u8, name) },
            .function => action,
        };
        errdefer if (owned == .name) self.gpa.free(owned.name);
        const args = try self.gpa.dupe(u8, args_json);
        errdefer self.gpa.free(args);
        {
            self.lock.lockUncancelable(self.io);
            defer self.lock.unlock(self.io);
            try self.list.append(self.gpa, .{
                .id = self.next_id,
                .key = key,
                .action = owned,
                .args_json = args,
            });
            self.next_id += 1;
        }
        self.notify();
    }

    /// Registers default bindings for `ui`'s actions under `ui:name` at lowest
    /// priority, replacing any prior UI defaults. Skips invalid keys and keys
    /// explicitly unbound via `unbind`. Does not fire `changed` because the
    /// caller broadcasts the new bindings.
    pub fn bindUi(self: *Bindings, ui: []const u8, list: []const UiAction) Allocator.Error!void {
        self.lock.lockUncancelable(self.io);
        defer self.lock.unlock(self.io);
        var index: usize = 0;
        while (index < self.list.items.len) {
            if (self.list.items[index].of_ui) {
                self.free(self.list.orderedRemove(index));
            } else {
                index += 1;
            }
        }
        if (ui.len == 0) return;
        var at: usize = 0;
        for (list) |action| {
            for (action.keys) |text| {
                const key = keys.parse(text) catch continue;
                const name = try self.gpa.print("{s}:{s}", .{ ui, action.name });
                errdefer self.gpa.free(name);
                if (self.isRemoved(key, name)) {
                    self.gpa.free(name);
                    continue;
                }
                try self.list.insert(self.gpa, at, .{
                    .id = self.next_id,
                    .key = key,
                    .action = .{ .name = name },
                    .of_ui = true,
                });
                self.next_id += 1;
                at += 1;
            }
        }
    }

    /// Removes bindings for `key` (or only those targeting `name`) and records
    /// them so later UI attaches skip matching defaults. Returns the removed count.
    pub fn unbind(self: *Bindings, key: keys.Key, name: ?[]const u8) Allocator.Error!usize {
        var removed: usize = 0;
        {
            self.lock.lockUncancelable(self.io);
            defer self.lock.unlock(self.io);
            var index: usize = 0;
            while (index < self.list.items.len) {
                const binding = self.list.items[index];
                const action_matches = if (name) |wanted| switch (binding.action) {
                    .name => |bound| std.mem.eql(u8, bound, wanted),
                    .function => false,
                } else true;
                if (binding.key.eql(key) and action_matches) {
                    self.free(self.list.orderedRemove(index));
                    removed += 1;
                } else {
                    index += 1;
                }
            }
            const known = for (self.removed.items) |entry| {
                if (!entry.key.eql(key)) continue;
                const same = if (entry.action) |a|
                    (if (name) |b| std.mem.eql(u8, a, b) else false)
                else
                    name == null;
                if (same) break true;
            } else false;
            if (!known) {
                const action = if (name) |wanted| try self.gpa.dupe(u8, wanted) else null;
                errdefer if (action) |owned| self.gpa.free(owned);
                try self.removed.append(self.gpa, .{ .key = key, .action = action });
            }
        }
        if (removed > 0) self.notify();
        return removed;
    }

    fn isRemoved(self: *const Bindings, key: keys.Key, name: []const u8) bool {
        for (self.removed.items) |entry| {
            if (!entry.key.eql(key)) continue;
            const action = entry.action orelse return true;
            if (std.mem.eql(u8, action, name)) return true;
        }
        return false;
    }

    fn notify(self: *Bindings) void {
        if (self.changed) |changed| changed.notify(changed.ctx);
    }

    /// Returns a cloned snapshot of all bindings in `arena`, oldest first.
    pub fn snapshot(self: *Bindings, arena: Allocator) Allocator.Error![]const Binding {
        self.lock.lockUncancelable(self.io);
        defer self.lock.unlock(self.io);
        const copy = try arena.alloc(Binding, self.list.items.len);
        for (self.list.items, copy) |binding, *out| out.* = try dupe(arena, binding);
        return copy;
    }

    /// Returns a copy of the binding with `id` in `arena`, or null if missing.
    pub fn get(self: *Bindings, arena: Allocator, id: u32) Allocator.Error!?Binding {
        self.lock.lockUncancelable(self.io);
        defer self.lock.unlock(self.io);
        for (self.list.items) |binding| {
            if (binding.id == id) {
                const value = try dupe(arena, binding);
                return value;
            }
        }
        return null;
    }

    /// Returns the canonical key spelling of the newest binding to `name`, or null.
    pub fn keyOf(
        self: *Bindings,
        arena: Allocator,
        name: []const u8,
    ) Allocator.Error!?[]const u8 {
        self.lock.lockUncancelable(self.io);
        defer self.lock.unlock(self.io);
        var index = self.list.items.len;
        while (index > 0) {
            index -= 1;
            const binding = self.list.items[index];
            switch (binding.action) {
                .name => |bound| if (std.mem.eql(u8, bound, name)) {
                    return try spell(arena, binding.key);
                },
                .function => {},
            }
        }
        return null;
    }

    fn dupe(arena: Allocator, binding: Binding) Allocator.Error!Binding {
        var copy = binding;
        copy.args_json = try arena.dupe(u8, binding.args_json);
        if (binding.action == .name) {
            copy.action = .{ .name = try arena.dupe(u8, binding.action.name) };
        }
        return copy;
    }
};

/// Formats `key` in canonical spelling into `arena`.
pub fn spell(arena: Allocator, key: keys.Key) Allocator.Error![]const u8 {
    var out: std.Io.Writer.Allocating = .init(arena);
    key.format(&out.writer) catch return error.OutOfMemory;
    return out.toOwnedSlice();
}

const testing = std.testing;

fn parsed(text: []const u8) keys.Key {
    return keys.parse(text) catch unreachable;
}

test "the defaults bind the actions of the core that jig has" {
    var bindings: Bindings = try .init(testing.allocator, testing.io);
    defer bindings.deinit();
    const arena = testing.allocator;
    for ([_][]const u8{ "interrupt", "recall", "bash.stop", "bash.background" }) |name| {
        const bound = (try bindings.keyOf(arena, name)).?;
        arena.free(bound);
    }
}

test "keyOf returns newest binding while unbind removes key or specific action" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var bindings: Bindings = try .init(testing.allocator, testing.io);
    defer bindings.deinit();

    try testing.expectEqualStrings("esc", (try bindings.keyOf(arena, "interrupt")).?);
    try bindings.bind(parsed("ctrl+g"), .{ .name = "interrupt" }, "");
    try testing.expectEqualStrings("ctrl+g", (try bindings.keyOf(arena, "interrupt")).?);

    try bindings.bind(parsed("ctrl+c"), .{ .name = "quit" }, "");
    try bindings.bind(parsed("ctrl+c"), .{ .name = "clear_prompt" }, "");
    try testing.expectEqual(@as(usize, 1), try bindings.unbind(parsed("ctrl+c"), "quit"));
    try testing.expectEqual(null, try bindings.keyOf(arena, "quit"));
    try testing.expectEqual(@as(usize, 2), try bindings.unbind(parsed("ctrl+c"), null));
    try testing.expectEqual(null, try bindings.keyOf(arena, "clear_prompt"));
    try testing.expectEqual(@as(usize, 0), try bindings.unbind(parsed("ctrl+c"), null));
    try testing.expectEqual(null, try bindings.keyOf(arena, "fly"));
}

test "unbind keeps a UI from binding the key, or the key to one action, when it attaches later" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var bindings: Bindings = try .init(testing.allocator, testing.io);
    defer bindings.deinit();
    const before = (try bindings.snapshot(arena)).len;

    _ = try bindings.unbind(parsed("ctrl+z"), null);
    _ = try bindings.unbind(parsed("ctrl+z"), null);
    _ = try bindings.unbind(parsed("enter"), "tui:submit");
    try bindings.bind(parsed("ctrl+z"), .{ .name = "tui:quit" }, "");
    try bindings.bind(parsed("f2"), .{ .name = "noop" }, "");
    try bindings.bindUi("", &.{.{ .name = "ignored", .keys = &.{"f3"} }});
    try bindings.bindUi("tui", &.{
        .{ .name = "suspend", .keys = &.{"ctrl+z"} },
        .{ .name = "submit", .keys = &.{"enter"} },
        .{ .name = "newline", .keys = &.{ "enter", "alt+enter" } },
    });

    const bound = try bindings.snapshot(arena);
    var names: std.ArrayList([]const u8) = .empty;
    for (bound) |binding| {
        try names.append(
            arena,
            try arena.print("{s} {s}", .{
                try spell(arena, binding.key),
                binding.action.name,
            }),
        );
    }
    try testing.expectEqualDeep(
        @as([]const []const u8, &.{ "enter tui:newline", "alt+enter tui:newline" }),
        names.items[0..2],
    );
    try testing.expectEqualStrings("ctrl+z tui:quit", names.items[names.items.len - 2]);
    try testing.expectEqualStrings("f2 noop", names.items[names.items.len - 1]);
    try testing.expectEqualStrings("f2", (try bindings.keyOf(arena, "noop")).?);
    try testing.expectEqual(before + 4, bound.len);
    try testing.expectEqual(@as(usize, 1), try bindings.unbind(parsed("f2"), "noop"));
    try testing.expectEqual(null, try bindings.keyOf(arena, "noop"));
}

test "each binding has an id of its own that finds it until it is gone" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var bindings: Bindings = try .init(testing.allocator, testing.io);
    defer bindings.deinit();

    try bindings.bind(parsed("f5"), .{ .function = 7 }, "{\"n\":1}");
    const all = try bindings.snapshot(arena);
    const last = all[all.len - 1];
    try testing.expectEqual(@as(i32, 7), last.action.function);
    for (all[0 .. all.len - 1]) |earlier| try testing.expect(earlier.id != last.id);
    try testing.expectEqualStrings("{\"n\":1}", (try bindings.get(arena, last.id)).?.args_json);
    _ = try bindings.unbind(parsed("f5"), null);
    try testing.expectEqual(null, try bindings.get(arena, last.id));
    try bindings.bind(parsed("f5"), .{ .name = "quit" }, "");
    try testing.expect((try bindings.snapshot(arena))[all.len - 1].id != last.id);
}

const Counter = struct {
    count: usize = 0,
    fn notify(ctx: *anyopaque) void {
        const self: *Counter = @ptrCast(@alignCast(ctx));
        self.count += 1;
    }
};

test "binding changes notify listener while no-op unbind does not" {
    var bindings: Bindings = try .init(testing.allocator, testing.io);
    defer bindings.deinit();
    var counter: Counter = .{};
    bindings.changed = .{ .ctx = &counter, .notify = Counter.notify };
    try bindings.bind(parsed("f1"), .{ .name = "quit" }, "");
    _ = try bindings.unbind(parsed("f1"), null);
    _ = try bindings.unbind(parsed("f1"), null);
    try bindings.bindUi("tui", &.{.{ .name = "submit", .keys = &.{"enter"} }});
    try testing.expectEqual(@as(usize, 2), counter.count);
}
