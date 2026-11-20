//! Actions and the keys bound to them.
//!
//! A UI runs its own actions, which it names when it attaches. An action of
//! the core can run only at times: `interrupt` while a run goes on, `compact`
//! while none does, and the actions of the running call, named `tool.action`.

const std = @import("std");

const keys = @import("keys.zig");

const Allocator = std.mem.Allocator;

/// An action of the core that can run now.
pub const Available = struct {
    /// Such as `interrupt` or `bash.background`.
    name: []const u8,
    /// What a person reads, in lower case, such as `run in background`.
    label: []const u8,
};

/// An action that a UI runs itself, with the keys that it binds by default.
pub const UiAction = struct {
    name: []const u8,
    keys: []const []const u8 = &.{},
};

/// A copy of `list` that `freeUiActions` frees.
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

pub const interrupt: Available = .{ .name = "interrupt", .label = "interrupt" };
/// Gives the prompts that wait back to the editor, while the run goes on.
pub const recall: Available = .{ .name = "recall", .label = "recall queued" };
/// Takes `{ instructions = "..." }` as its arguments.
pub const compact: Available = .{ .name = "compact", .label = "compact" };

/// The key bindings of the core, oldest first, so that a newer one is tried
/// first. A UI binds the keys of its own actions when it attaches.
pub const defaults = [_]struct { []const u8, []const u8 }{
    .{ "ctrl+c", "interrupt" },
    .{ "esc", "interrupt" },
    .{ "alt+up", "recall" },
    .{ "alt+x", "bash.stop" },
    .{ "alt+b", "bash.background" },
};

/// What a key does.
pub const Action = union(enum) {
    /// The name of an action.
    name: []const u8,
    /// A function of an extension, which the extension knows by this number.
    function: i32,
};

pub const Binding = struct {
    /// Never used again for another binding.
    id: u32,
    key: keys.Key,
    action: Action,
    /// The arguments of the action as JSON. Empty for none.
    args_json: []const u8 = "",
    /// A default key of an action of the UI.
    of_ui: bool = false,
};

/// Runs a function of an extension that a key is bound to, with the
/// arguments of the binding.
pub const Caller = struct {
    ctx: *anyopaque,
    call: *const fn (ctx: *anyopaque, function: i32, args_json: []const u8) void,
};

/// The key bindings. Safe to use from any task.
pub const Bindings = struct {
    gpa: Allocator,
    io: std.Io,
    lock: std.Io.Mutex = .init,
    list: std.ArrayList(Binding) = .empty,
    next_id: u32 = 1,
    /// Hears that the bindings changed, after the change.
    changed: ?Changed = null,

    pub const Changed = struct {
        ctx: *anyopaque,
        notify: *const fn (ctx: *anyopaque) void,
    };

    /// Bindings with the defaults of jig.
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
    }

    fn free(self: *Bindings, binding: Binding) void {
        switch (binding.action) {
            .name => |name| self.gpa.free(name),
            .function => {},
        }
        self.gpa.free(binding.args_json);
    }

    /// Binds `key` to `action`. Copies the strings.
    pub fn bind(self: *Bindings, key: keys.Key, action: Action, args_json: []const u8) Allocator.Error!void {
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
            try self.list.append(self.gpa, .{ .id = self.next_id, .key = key, .action = owned, .args_json = args });
            self.next_id += 1;
        }
        self.notify();
    }

    /// Binds the default keys of the actions of the UI `ui` to `ui:name`,
    /// older than the other bindings, in place of the defaults of the UI
    /// before. Skips a key that it cannot read, and one that `unbind` removed.
    pub fn bindUi(self: *Bindings, ui: []const u8, list: []const UiAction) Allocator.Error!void {
        {
            self.lock.lockUncancelable(self.io);
            defer self.lock.unlock(self.io);
            var removed = false;
            var index: usize = 0;
            while (index < self.list.items.len) {
                if (self.list.items[index].of_ui) {
                    self.free(self.list.orderedRemove(index));
                    removed = true;
                } else {
                    index += 1;
                }
            }
            var at: usize = 0;
            for (list) |action| {
                for (action.keys) |text| {
                    const key = keys.parse(text) catch continue;
                    const name = try std.fmt.allocPrint(self.gpa, "{s}:{s}", .{ ui, action.name });
                    errdefer self.gpa.free(name);
                    if (try self.isRemoved(key, name)) {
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
            if (at == 0 and !removed) return;
        }
        self.notify();
    }

    /// Removes the bindings of `key`, or only those to the action `name`.
    /// A UI that attaches later does not bind them either. Returns how many
    /// it removed.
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
                const matches = binding.key.eql(key) and !isNoop(binding) and action_matches;
                if (matches) {
                    self.free(self.list.orderedRemove(index));
                    removed += 1;
                } else {
                    index += 1;
                }
            }
            const args = try noopArgs(self.gpa, name);
            errdefer self.gpa.free(args);
            const known = for (self.list.items) |binding| {
                const same = std.mem.eql(u8, binding.args_json, args);
                if (isNoop(binding) and binding.key.eql(key) and same) break true;
            } else false;
            if (known) {
                self.gpa.free(args);
            } else {
                const action = try self.gpa.dupe(u8, noop);
                errdefer self.gpa.free(action);
                try self.list.append(self.gpa, .{
                    .id = self.next_id,
                    .key = key,
                    .action = .{ .name = action },
                    .args_json = args,
                });
                self.next_id += 1;
            }
        }
        if (removed > 0) self.notify();
        return removed;
    }

    /// The hidden action of a key that `unbind` removed, so that a UI that
    /// attaches later does not bind it. Its arguments name the one action
    /// that it removed, if any.
    const noop = "noop";

    fn isNoop(binding: Binding) bool {
        return binding.action == .name and std.mem.eql(u8, binding.action.name, noop);
    }

    fn noopArgs(gpa: Allocator, name: ?[]const u8) Allocator.Error![]const u8 {
        const action = name orelse return "";
        return std.json.Stringify.valueAlloc(gpa, .{ .action = action }, .{});
    }

    /// Whether `unbind` removed `key`, or `key` to the action `name`.
    fn isRemoved(self: *Bindings, key: keys.Key, name: []const u8) Allocator.Error!bool {
        const args = try noopArgs(self.gpa, name);
        defer self.gpa.free(args);
        for (self.list.items) |binding| {
            if (!isNoop(binding) or !binding.key.eql(key)) continue;
            if (binding.args_json.len == 0 or std.mem.eql(u8, binding.args_json, args)) return true;
        }
        return false;
    }

    fn notify(self: *Bindings) void {
        if (self.changed) |changed| changed.notify(changed.ctx);
    }

    /// A copy of every binding that a key runs, oldest first, in `arena`.
    pub fn snapshot(self: *Bindings, arena: Allocator) Allocator.Error![]const Binding {
        self.lock.lockUncancelable(self.io);
        defer self.lock.unlock(self.io);
        var copy: std.ArrayList(Binding) = .empty;
        for (self.list.items) |binding| {
            if (!isNoop(binding)) try copy.append(arena, try dupe(arena, binding));
        }
        return copy.toOwnedSlice(arena);
    }

    /// A copy of the binding with this id, in `arena`. Null when there is none.
    pub fn get(self: *Bindings, arena: Allocator, id: u32) Allocator.Error!?Binding {
        self.lock.lockUncancelable(self.io);
        defer self.lock.unlock(self.io);
        for (self.list.items) |binding| {
            if (binding.id == id) return try dupe(arena, binding);
        }
        return null;
    }

    /// The key of the newest binding to the action `name`, in `arena`. Null
    /// when no key is bound to it.
    pub fn keyOf(self: *Bindings, arena: Allocator, name: []const u8) Allocator.Error!?[]const u8 {
        self.lock.lockUncancelable(self.io);
        defer self.lock.unlock(self.io);
        var index = self.list.items.len;
        while (index > 0) {
            index -= 1;
            const binding = self.list.items[index];
            switch (binding.action) {
                .name => |bound| if (std.mem.eql(u8, bound, name)) return try spell(arena, binding.key),
                .function => {},
            }
        }
        return null;
    }

    fn dupe(arena: Allocator, binding: Binding) Allocator.Error!Binding {
        var copy = binding;
        copy.args_json = try arena.dupe(u8, binding.args_json);
        if (binding.action == .name) copy.action = .{ .name = try arena.dupe(u8, binding.action.name) };
        return copy;
    }
};

/// The one spelling of `key`, in `arena`.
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

test "the key of an action is the newest that is bound to it, and unbind removes all bindings of a key or those to one action" {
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
    try bindings.bindUi("tui", &.{
        .{ .name = "suspend", .keys = &.{"ctrl+z"} },
        .{ .name = "submit", .keys = &.{"enter"} },
        .{ .name = "newline", .keys = &.{ "enter", "alt+enter" } },
    });

    const bound = try bindings.snapshot(arena);
    var names: std.ArrayList([]const u8) = .empty;
    for (bound) |binding| {
        try names.append(arena, try std.fmt.allocPrint(arena, "{s} {s}", .{ try spell(arena, binding.key), binding.action.name }));
    }
    try testing.expectEqualDeep(@as([]const []const u8, &.{ "enter tui:newline", "alt+enter tui:newline" }), names.items[0..2]);
    try testing.expectEqualStrings("ctrl+z tui:quit", names.items[names.items.len - 1]);
    try testing.expectEqual(before + 3, bound.len);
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

test "a change of the bindings is heard, and an unbind that removes nothing is not" {
    var bindings: Bindings = try .init(testing.allocator, testing.io);
    defer bindings.deinit();
    var counter: Counter = .{};
    bindings.changed = .{ .ctx = &counter, .notify = Counter.notify };
    try bindings.bind(parsed("f1"), .{ .name = "quit" }, "");
    _ = try bindings.unbind(parsed("f1"), null);
    _ = try bindings.unbind(parsed("f1"), null);
    try testing.expectEqual(@as(usize, 2), counter.count);
}
