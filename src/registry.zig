//! Immutable tool and hook registry for a core, populated through `Builder`
//! during startup.

const std = @import("std");
const system_prompt = @import("prompt.zig");
const tools = @import("tools.zig");

const Allocator = std.mem.Allocator;
const Tool = tools.Tool;
const Abort = @import("abort.zig").Abort;

/// Tools that come while the core runs, such as those of MCP servers. Each
/// tool lives as long as the registry.
pub const Dynamic = struct {
    ctx: *anyopaque,
    /// The tools there are now, in `arena`.
    list: *const fn (ctx: *anyopaque, arena: Allocator) Allocator.Error![]const *const Tool,
    /// Waits until the tools that are still coming have come, `timeout` is
    /// over, or `abort` is set.
    settle: *const fn (ctx: *anyopaque, abort: *Abort, timeout: std.Io.Duration) void,
};

/// A call that a model or other code makes.
pub const Call = struct {
    name: []const u8,
    args_json: []const u8,
    /// The run that makes the call.
    run: tools.Context.Metadata = .{},
};

/// System prompt sections and tool definitions sent on one provider request.
pub const Prompt = struct {
    /// The sections of the system prompt, apart from the guidelines of the tools.
    sections: []const system_prompt.Section,
    /// Tools offered in order. Hooks can remove or edit tool definitions but
    /// cannot add new ones.
    tools: []const tools.Definition = &.{},
    /// The run that makes the request.
    run: tools.Context.Metadata = .{},
};

/// A UI that attaches: its name and its options as JSON.
pub const Ui = struct { name: []const u8, options_json: []const u8 };

/// Lifecycle hook with optional callbacks. Errors emit a notice, with the
/// text of the `Diagnostics` of the call except for `tool_call` and
/// `tool_result`. A failing `tool_call` blocks the call; a failing
/// `tool_result` withholds the result; other hook errors are ignored.
pub const Hook = struct {
    /// Names the hook in a notice.
    name: []const u8,
    ctx: ?*anyopaque = null,
    /// Mutates `prompt` for a single request without altering conversation
    /// state. Any added slices must live at least as long as `arena`.
    before_request: ?*const fn (
        ctx: ?*anyopaque,
        arena: Allocator,
        prompt: *Prompt,
        diagnostics: *Diagnostics,
    ) anyerror!void = null,
    /// Returns why the call must not run, or null to let it run. The caller
    /// gets the reason as a failed result.
    tool_call: ?*const fn (
        ctx: ?*anyopaque,
        arena: Allocator,
        call: Call,
        diagnostics: *Diagnostics,
    ) anyerror!?[]const u8 = null,
    /// Can change the result of a call that ran.
    tool_result: ?*const fn (
        ctx: ?*anyopaque,
        arena: Allocator,
        call: Call,
        result: *tools.Result,
        diagnostics: *Diagnostics,
    ) anyerror!void = null,
    /// A prompt ended, for any reason.
    run_end: ?*const fn (ctx: ?*anyopaque, diagnostics: *Diagnostics) anyerror!void = null,
    /// Mutates attaching UI options. Added slices must live at least as long
    /// as `arena`.
    ui_attach: ?*const fn (
        ctx: ?*anyopaque,
        arena: Allocator,
        ui: *Ui,
        diagnostics: *Diagnostics,
    ) anyerror!void = null,
};

/// Why a function of a hook failed, for the notice. Each call of a function
/// gets its own.
pub const Diagnostics = struct {
    buffer: [256]u8 = undefined,
    len: u16 = 0,

    /// Keeps as much of `text` as fits.
    pub fn set(self: *Diagnostics, text: []const u8) void {
        const len: u16 = @intCast(@min(text.len, self.buffer.len));
        @memcpy(self.buffer[0..len], text[0..len]);
        self.len = len;
    }

    /// Empty when the function gave no text.
    pub fn message(self: *const Diagnostics) []const u8 {
        return self.buffer[0..self.len];
    }
};

pub const Registry = struct {
    /// In the order that a request lists them.
    tools: []const *const Tool,
    /// One for each tool, in the same order.
    definitions: []const tools.Definition,
    /// In the order they run.
    hooks: []const Hook = &.{},
    /// Listed after `tools`. A tool in `tools` with the same name wins.
    dynamic: ?Dynamic = null,

    /// The built-in tools and no hook.
    pub const builtin: Registry = .{ .tools = &tools.builtin, .definitions = &tools.definitions };

    pub fn find(self: *const Registry, name: []const u8) ?*const Tool {
        for (self.tools) |tool| {
            if (std.mem.eql(u8, tool.name, name)) {
                return tool;
            }
        }
        const more = self.dynamic orelse return null;
        var buffer: [16 * 1024]u8 = undefined;
        var fixed: std.heap.FixedBufferAllocator = .init(&buffer);
        const listed = more.list(more.ctx, fixed.allocator()) catch return null;
        for (listed) |tool| {
            if (std.mem.eql(u8, tool.name, name)) return tool;
        }
        return null;
    }

    /// The definitions of the tools there are now, in `arena`.
    pub fn definitionsNow(self: *const Registry, arena: Allocator) Allocator.Error![]const tools.Definition {
        const more = self.dynamic orelse return self.definitions;
        const listed = try more.list(more.ctx, arena);
        if (listed.len == 0) return self.definitions;
        const all = try arena.alloc(tools.Definition, self.definitions.len + listed.len);
        @memcpy(all[0..self.definitions.len], self.definitions);
        var count = self.definitions.len;
        for (listed) |tool| {
            if (self.findStatic(tool.name)) continue;
            all[count] = .{ .name = tool.name, .description = tool.description, .parameters_json = tool.parameters_json };
            count += 1;
        }
        return all[0..count];
    }

    fn findStatic(self: *const Registry, name: []const u8) bool {
        for (self.tools) |tool| {
            if (std.mem.eql(u8, tool.name, name)) return true;
        }
        return false;
    }

    /// Waits for tools that are still coming, as `Dynamic.settle` does.
    pub fn settle(self: *const Registry, abort: *Abort, timeout: std.Io.Duration) void {
        const more = self.dynamic orelse return;
        more.settle(more.ctx, abort, timeout);
    }

    /// Executes tool `name` through hooks. Allocates into `arena` and returns
    /// slices backed by it.
    pub fn call(self: *const Registry, ctx: tools.Context, arena: Allocator, name: []const u8, args_json: []const u8) tools.Result {
        return self.run(ctx, arena, name, self.find(name), args_json);
    }

    /// Runs `tool` through the hooks, as `call` runs the tool of its name.
    pub fn callTool(self: *const Registry, ctx: tools.Context, arena: Allocator, tool: *const Tool, args_json: []const u8) tools.Result {
        return self.run(ctx, arena, tool.name, tool, args_json);
    }

    fn run(self: *const Registry, ctx: tools.Context, arena: Allocator, name: []const u8, found: ?*const Tool, args_json: []const u8) tools.Result {
        const made: Call = .{ .name = name, .args_json = args_json, .run = ctx.metadata };
        for (self.hooks) |hook| {
            const check = hook.tool_call orelse continue;
            var diagnostics: Diagnostics = .{};
            const reason = check(hook.ctx, arena, made, &diagnostics) catch |err| {
                failed(ctx.notify, hook, "tool_call", err, &diagnostics);
                return tools.fail(arena, "not run: the hook {s} failed in tool_call", .{hook.name});
            };
            if (reason) |text| {
                return tools.plainResult(arena, text, true);
            }
        }
        // The user can interrupt while a hook waits for an answer.
        if (ctx.abort.isSet()) return tools.plainResult(arena, "not run: aborted by user", true);
        var result = if (found) |tool|
            tool.execute(tool, ctx, arena, args_json)
        else
            tools.fail(arena, "unknown tool: {s}", .{name});
        for (self.hooks) |hook| {
            const change = hook.tool_result orelse continue;
            var changed = result;
            var diagnostics: Diagnostics = .{};
            if (change(hook.ctx, arena, made, &changed, &diagnostics)) {
                result = changed;
            } else |err| {
                failed(ctx.notify, hook, "tool_result", err, &diagnostics);
                return tools.fail(arena, "the result is withheld: the hook {s} failed in tool_result", .{hook.name});
            }
        }
        return result;
    }

    /// How a UI shows a call: the tool's own form, which is null when it
    /// shows nothing of the call, or the raw arguments when the tool is
    /// unknown or has none.
    pub fn renderCall(
        self: *const Registry,
        arena: Allocator,
        ctx: tools.RenderContext,
        name: []const u8,
        args_json: []const u8,
    ) Allocator.Error!?tools.RenderedCall {
        if (self.find(name)) |tool| if (tool.render_call) |show| {
            return show(tool, ctx, arena, args_json);
        };
        return .{ .summary = try tools.content.text(arena, args_json) };
    }

    /// Applies all `before_request` hooks to `prompt` and returns the result.
    pub fn beforeRequest(
        self: *const Registry,
        arena: Allocator,
        prompt: Prompt,
        notify: ?tools.Notify,
    ) Prompt {
        var current = prompt;
        for (self.hooks) |hook| {
            const change = hook.before_request orelse continue;
            var changed = current;
            var diagnostics: Diagnostics = .{};
            if (change(hook.ctx, arena, &changed, &diagnostics)) {
                current = changed;
            } else |err| {
                failed(notify, hook, "before_request", err, &diagnostics);
            }
        }
        return current;
    }

    /// The options of a UI that attaches, after each hook changed them.
    pub fn uiAttach(self: *const Registry, arena: Allocator, ui: Ui, notify: ?tools.Notify) Ui {
        var current = ui;
        for (self.hooks) |hook| {
            const change = hook.ui_attach orelse continue;
            var changed = current;
            var diagnostics: Diagnostics = .{};
            if (change(hook.ctx, arena, &changed, &diagnostics)) {
                current = changed;
            } else |err| {
                failed(notify, hook, "ui_attach", err, &diagnostics);
            }
        }
        return current;
    }

    pub fn runEnd(self: *const Registry, notify: ?tools.Notify) void {
        for (self.hooks) |hook| {
            const tell = hook.run_end orelse continue;
            var diagnostics: Diagnostics = .{};
            tell(hook.ctx, &diagnostics) catch |err| failed(notify, hook, "run_end", err, &diagnostics);
        }
    }

    fn failed(
        notify: ?tools.Notify,
        hook: Hook,
        comptime function: []const u8,
        err: anyerror,
        diagnostics: *const Diagnostics,
    ) void {
        const sink = notify orelse return;
        var buffer: [256]u8 = undefined;
        var writer: std.Io.Writer = .fixed(&buffer);
        // The detail of a hook that controls a call can hold its arguments or its result.
        const controls = comptime std.mem.eql(u8, function, "tool_call") or std.mem.eql(u8, function, "tool_result");
        const detail = if (controls) "" else diagnostics.message();
        writer.print("the hook {s} failed in " ++ function ++ ": {s}", .{ hook.name, if (detail.len > 0) detail else @errorName(err) }) catch {};
        sink.send(sink.ctx, .err, writer.buffered());
    }

    /// Collects tools and hooks (seeded with built-ins). Uses `arena` for
    /// storage; registered values must outlive the built `Registry`.
    pub const Builder = struct {
        arena: Allocator,
        tools: std.ArrayList(*const Tool) = .empty,
        definitions: std.ArrayList(tools.Definition) = .empty,
        hooks: std.ArrayList(Hook) = .empty,

        pub fn init(arena: Allocator) Allocator.Error!Builder {
            var self: Builder = .{ .arena = arena };
            try self.tools.appendSlice(arena, builtin.tools);
            try self.definitions.appendSlice(arena, builtin.definitions);
            return self;
        }

        /// Registers a tool. Replacing an existing name chains the prior tool
        /// via `previous`.
        pub fn register(self: *Builder, tool: Tool) Allocator.Error!void {
            const kept = try self.arena.create(Tool);
            kept.* = tool;
            kept.previous = null;
            const definition: tools.Definition = .{ .name = tool.name, .description = tool.description, .parameters_json = tool.parameters_json, .prompt = tool.prompt };
            for (self.tools.items, self.definitions.items) |*slot, *described| {
                if (std.mem.eql(u8, slot.*.name, tool.name)) {
                    kept.previous = slot.*;
                    slot.* = kept;
                    described.* = definition;
                    return;
                }
            }
            try self.tools.append(self.arena, kept);
            try self.definitions.append(self.arena, definition);
        }

        pub fn hook(self: *Builder, added: Hook) Allocator.Error!void {
            try self.hooks.append(self.arena, added);
        }

        /// Valid until the next registration.
        pub fn registry(self: *const Builder) Registry {
            return .{ .tools = self.tools.items, .definitions = self.definitions.items, .hooks = self.hooks.items };
        }
    };
};

const testing = std.testing;

/// Collects the notices of failed hooks.
const Notices = struct {
    texts: std.ArrayList([]const u8) = .empty,

    fn notify(self: *Notices) tools.Notify {
        return .{ .ctx = self, .send = send };
    }

    fn send(ctx: *anyopaque, _: tools.Notify.Level, text: []const u8) void {
        const self: *Notices = @ptrCast(@alignCast(ctx));
        self.texts.append(testing.allocator, testing.allocator.dupe(u8, text) catch return) catch return;
    }

    fn deinit(self: *Notices) void {
        for (self.texts.items) |text| testing.allocator.free(text);
        self.texts.deinit(testing.allocator);
        self.* = undefined;
    }
};

fn shout(tool: *const Tool, ctx: tools.Context, arena: Allocator, args_json: []const u8) tools.Result {
    _ = ctx;
    return tools.plainResult(arena, arena.print("{s}!{s}", .{ tool.name, args_json }) catch "", false);
}

test "the built-in registry has the five tools and runs them" {
    var dir = try tools.TestDir.init();
    defer dir.deinit();
    const path = try dir.write("a.txt", "hello\n");

    try testing.expectEqual(5, Registry.builtin.tools.len);
    try testing.expectEqualStrings("read", Registry.builtin.definitions[0].name);
    try testing.expectEqual(null, Registry.builtin.find("nope"));
    const result = Registry.builtin.call(dir.context(), dir.arena(), "read", try dir.arena().print("{{\"path\":\"{s}\"}}", .{path}));
    try testing.expect(!result.is_error);
    try testing.expect(std.mem.find(u8, result.text, "hello") != null);
    try testing.expect(Registry.builtin.call(dir.context(), dir.arena(), "nope", "{}").is_error);
}

test "a registered tool is listed after the built-in ones and runs" {
    var dir = try tools.TestDir.init();
    defer dir.deinit();
    var builder: Registry.Builder = try .init(dir.arena());
    try builder.register(.{ .name = "shout", .description = "Shouts.", .parameters_json = "{\"type\":\"object\"}", .execute = shout });
    const registry = builder.registry();

    try testing.expectEqual(6, registry.definitions.len);
    try testing.expectEqualStrings("shout", registry.definitions[5].name);
    try testing.expectEqualStrings("Shouts.", registry.definitions[5].description);
    try testing.expectEqualStrings("shout!{}", registry.call(dir.context(), dir.arena(), "shout", "{}").text);
    // A tool without a form of its own, and an unknown tool, show the raw arguments.
    const shown = (try registry.renderCall(dir.arena(), .{}, "shout", "{\"a\":1}")).?;
    const plain = (try registry.renderCall(dir.arena(), .{}, "nope", "{\"a\":1}")).?;
    try testing.expectEqualStrings("{\"a\":1}", shown.summary[0].text);
    try testing.expectEqualStrings("{\"a\":1}", plain.summary[0].text);
    // The constant registry does not change.
    try testing.expectEqual(5, Registry.builtin.tools.len);
}

fn countingRead(tool: *const Tool, ctx: tools.Context, arena: Allocator, args_json: []const u8) tools.Result {
    const count: *usize = @ptrCast(@alignCast(tool.ctx.?));
    count.* += 1;
    var result = tool.previous.?.execute(tool.previous.?, ctx, arena, args_json);
    result.text = arena.print("[{d}] {s}", .{ count.*, result.text }) catch result.text;
    return result;
}

test "a tool that replaces read keeps its place, runs in its stead and can run the tool it replaced" {
    var dir = try tools.TestDir.init();
    defer dir.deinit();
    const path = try dir.write("a.txt", "hello\n");
    const args = try dir.arena().print("{{\"path\":\"{s}\"}}", .{path});
    var count: usize = 0;

    var builder: Registry.Builder = try .init(dir.arena());
    try builder.register(.{ .name = "read", .description = "Reads and counts.", .parameters_json = "{}", .ctx = &count, .execute = countingRead });
    try builder.register(.{ .name = "read", .description = "Reads and counts twice.", .parameters_json = "{}", .ctx = &count, .execute = countingRead });
    const registry = builder.registry();

    try testing.expectEqual(5, registry.tools.len);
    try testing.expectEqualStrings("read", registry.definitions[0].name);
    try testing.expectEqualStrings("Reads and counts twice.", registry.definitions[0].description);
    const result = registry.call(dir.context(), dir.arena(), "read", args);
    try testing.expect(!result.is_error);
    try testing.expectEqual(2, count);
    // Each of the two replacements ran once and added its mark.
    try testing.expect(std.mem.startsWith(u8, result.text, "[2] [2] "));
    try testing.expect(std.mem.find(u8, result.text, "hello") != null);
    // The replacement has no form of its own, and the first read still has one.
    try testing.expect(registry.find("read").?.previous.?.previous.?.render_call != null);
}

const TestHook = struct {
    blocked: usize = 0,
    ended: usize = 0,

    fn hook(self: *TestHook) Hook {
        return .{ .name = "test", .ctx = self, .before_request = before, .tool_call = check, .tool_result = change, .run_end = end };
    }

    fn before(_: ?*anyopaque, arena: Allocator, prompt: *Prompt, _: *Diagnostics) anyerror!void {
        const first = prompt.sections[0];
        const lines = try std.mem.concat(arena, []const u8, &.{ first.lines, &.{"Be kind."} });
        prompt.sections = try arena.dupe(system_prompt.Section, &.{.{ .name = first.name, .lines = lines }});
    }

    fn check(ctx: ?*anyopaque, _: Allocator, call: Call, _: *Diagnostics) anyerror!?[]const u8 {
        const self: *TestHook = @ptrCast(@alignCast(ctx.?));
        if (std.mem.eql(u8, call.name, "bash")) {
            self.blocked += 1;
            return "bash is not allowed here";
        }
        return null;
    }

    fn change(_: ?*anyopaque, arena: Allocator, call: Call, result: *tools.Result, _: *Diagnostics) anyerror!void {
        result.text = try arena.print("{s} said: {s}", .{ call.name, result.text });
    }

    fn end(ctx: ?*anyopaque, _: *Diagnostics) anyerror!void {
        const self: *TestHook = @ptrCast(@alignCast(ctx.?));
        self.ended += 1;
    }
};

const BrokenHook = struct {
    ran: usize = 0,

    fn tool(self: *BrokenHook) Tool {
        return .{ .name = "count", .description = "", .parameters_json = "{}", .ctx = self, .execute = count };
    }

    fn count(tool_: *const Tool, _: tools.Context, arena: Allocator, _: []const u8) tools.Result {
        const self: *BrokenHook = @ptrCast(@alignCast(tool_.ctx.?));
        self.ran += 1;
        return tools.plainResult(arena, "secret", false);
    }

    fn before(_: ?*anyopaque, _: Allocator, prompt: *Prompt, _: *Diagnostics) anyerror!void {
        prompt.sections = &.{};
        return error.Broken;
    }

    /// Fails with a reason that holds a secret of the call.
    fn check(_: ?*anyopaque, _: Allocator, _: Call, diagnostics: *Diagnostics) anyerror!?[]const u8 {
        diagnostics.set("sk-1");
        return error.Broken;
    }

    fn change(_: ?*anyopaque, _: Allocator, _: Call, result: *tools.Result, diagnostics: *Diagnostics) anyerror!void {
        result.text = "half done";
        diagnostics.set("sk-1");
        return error.Broken;
    }

    fn end(_: ?*anyopaque, diagnostics: *Diagnostics) anyerror!void {
        diagnostics.set("the run is gone");
        return error.Broken;
    }

    const hook: Hook = .{ .name = "broken", .before_request = before, .run_end = end };
    const guard: Hook = .{ .name = "guard", .tool_call = check };
    const redact: Hook = .{ .name = "redact", .tool_result = change };

    /// Allows the call, as the user interrupts it.
    fn allowLate(ctx: ?*anyopaque, _: Allocator, _: Call, _: *Diagnostics) anyerror!?[]const u8 {
        const abort: *@import("abort.zig").Abort = @ptrCast(@alignCast(ctx.?));
        abort.set(testing.io);
        return null;
    }
};

test "a call that was interrupted while its hooks ran does not start" {
    var dir = try tools.TestDir.init();
    defer dir.deinit();
    var counted: BrokenHook = .{};
    var later: TestHook = .{};
    var builder: Registry.Builder = try .init(dir.arena());
    try builder.register(counted.tool());
    try builder.hook(.{ .name = "late", .ctx = &dir.abort, .tool_call = BrokenHook.allowLate });
    try builder.hook(later.hook());
    const result = builder.registry().call(dir.context(), dir.arena(), "count", "{}");
    try testing.expect(result.is_error);
    try testing.expectEqualStrings("not run: aborted by user", result.text);
    try testing.expectEqual(0, counted.ran);
}

test "a hook changes the prompt of a request, blocks a call, changes a result and hears that a run ended" {
    var dir = try tools.TestDir.init();
    defer dir.deinit();
    var state: TestHook = .{};
    var builder: Registry.Builder = try .init(dir.arena());
    try builder.register(.{ .name = "shout", .description = "", .parameters_json = "{}", .execute = shout });
    try builder.hook(state.hook());
    const registry = builder.registry();

    const prompt = registry.beforeRequest(dir.arena(), .{ .sections = &.{.{ .name = "jig", .lines = &.{"system."} }} }, null);
    try testing.expectEqualDeep(&[_][]const u8{ "system.", "Be kind." }, prompt.sections[0].lines);

    const blocked = registry.call(dir.context(), dir.arena(), "bash", "{\"command\":\"touch made\",\"cwd\":\".\",\"timeout\":5}");
    try testing.expect(blocked.is_error);
    // The reason is all that the caller gets: no hook changes it, and the tool did not run.
    try testing.expectEqualStrings("bash is not allowed here", blocked.text);
    try testing.expectEqual(1, state.blocked);

    try testing.expectEqualStrings("shout said: shout!{}", registry.call(dir.context(), dir.arena(), "shout", "{}").text);

    registry.runEnd(null);
    try testing.expectEqual(1, state.ended);
}

test "hooks run in registration order while failing request/end hooks emit notices" {
    var dir = try tools.TestDir.init();
    defer dir.deinit();
    var notices: Notices = .{};
    defer notices.deinit();
    var first: TestHook = .{};
    var last: TestHook = .{};
    var builder: Registry.Builder = try .init(dir.arena());
    try builder.register(.{ .name = "shout", .description = "", .parameters_json = "{}", .execute = shout });
    try builder.hook(first.hook());
    try builder.hook(BrokenHook.hook);
    try builder.hook(last.hook());
    const registry = builder.registry();
    var ctx = dir.context();
    ctx.notify = notices.notify();

    const prompt = registry.beforeRequest(dir.arena(), .{ .sections = &.{.{ .name = "jig", .lines = &.{"system."} }} }, notices.notify());
    try testing.expectEqualDeep(&[_][]const u8{ "system.", "Be kind.", "Be kind." }, prompt.sections[0].lines);

    try testing.expectEqualStrings("shout said: shout said: shout!{}", registry.call(ctx, dir.arena(), "shout", "{}").text);

    // The first hook that blocks ends the search.
    try testing.expect(registry.call(ctx, dir.arena(), "bash", "{}").is_error);
    try testing.expectEqual(1, first.blocked);
    try testing.expectEqual(0, last.blocked);

    registry.runEnd(notices.notify());
    try testing.expectEqual(1, first.ended);
    try testing.expectEqual(1, last.ended);

    const want = [_][]const u8{
        "the hook broken failed in before_request: Broken",
        "the hook broken failed in run_end: the run is gone",
    };
    try testing.expectEqual(want.len, notices.texts.items.len);
    for (want, notices.texts.items) |expected, text| try testing.expectEqualStrings(expected, text);
}

test "failing tool_call hook blocks call while failing tool_result withholds result" {
    var dir = try tools.TestDir.init();
    defer dir.deinit();
    var notices: Notices = .{};
    defer notices.deinit();
    var counted: BrokenHook = .{};
    var later: TestHook = .{};
    var ctx = dir.context();
    ctx.notify = notices.notify();

    var guarded: Registry.Builder = try .init(dir.arena());
    try guarded.register(counted.tool());
    try guarded.hook(BrokenHook.guard);
    try guarded.hook(later.hook());
    const blocked = guarded.registry().call(ctx, dir.arena(), "count", "{\"key\":\"sk-1\"}");
    try testing.expect(blocked.is_error);
    try testing.expectEqualStrings("not run: the hook guard failed in tool_call", blocked.text);
    try testing.expectEqual(0, counted.ran);

    var redacted: Registry.Builder = try .init(dir.arena());
    try redacted.register(counted.tool());
    try redacted.hook(BrokenHook.redact);
    try redacted.hook(later.hook());
    const withheld = redacted.registry().call(ctx, dir.arena(), "count", "{}");
    try testing.expect(withheld.is_error);
    // Neither the raw result nor what the hook left half done gets out, and the tool ran once.
    try testing.expectEqualStrings("the result is withheld: the hook redact failed in tool_result", withheld.text);
    try testing.expectEqualStrings(withheld.text, withheld.expanded[0].text);
    try testing.expectEqual(1, counted.ran);

    // The detail of the error can hold the arguments or the result, so the notice leaves it out.
    const want = [_][]const u8{
        "the hook guard failed in tool_call: Broken",
        "the hook redact failed in tool_result: Broken",
    };
    try testing.expectEqual(want.len, notices.texts.items.len);
    for (want, notices.texts.items) |expected, text| try testing.expectEqualStrings(expected, text);
}

const Coming = struct {
    tools: []const *const Tool,
    settled: bool = false,

    fn dynamic(self: *Coming) Dynamic {
        return .{ .ctx = self, .list = list, .settle = settle };
    }

    fn list(ctx: *anyopaque, _: Allocator) Allocator.Error![]const *const Tool {
        const self: *Coming = @ptrCast(@alignCast(ctx));
        return self.tools;
    }

    fn settle(ctx: *anyopaque, _: *Abort, _: std.Io.Duration) void {
        const self: *Coming = @ptrCast(@alignCast(ctx));
        self.settled = true;
    }
};

test "dynamic tools append after static tools without shadowing existing names" {
    var dir = try tools.TestDir.init();
    defer dir.deinit();
    const remote: Tool = .{ .name = "work__search", .description = "Finds.", .parameters_json = "{}", .execute = shout };
    const clash: Tool = .{ .name = "read", .description = "Not the read tool.", .parameters_json = "{}", .execute = shout };
    var coming: Coming = .{ .tools = &.{ &remote, &clash } };
    var registry = Registry.builtin;
    registry.dynamic = coming.dynamic();

    const definitions = try registry.definitionsNow(dir.arena());
    try testing.expectEqual(6, definitions.len);
    try testing.expectEqualStrings("work__search", definitions[5].name);
    try testing.expectEqualStrings("work__search!{}", registry.call(dir.context(), dir.arena(), "work__search", "{}").text);
    try testing.expect(registry.find("read") != &clash);
    var abort: Abort = .{};
    registry.settle(&abort, .fromSeconds(1));
    try testing.expect(coming.settled);
}
