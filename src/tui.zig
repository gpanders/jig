const std = @import("std");
const testing = std.testing;

const vaxis = @import("vaxis");
const vxfw = vaxis.vxfw;

const agent = @import("agent.zig");
const protocol = @import("protocol.zig");
const editors = @import("editor.zig");
const tools = @import("tools.zig");
const transcripts = @import("transcript.zig");
const View = @import("view/root.zig").View;

pub const Event = union(enum) {
    key_press: vaxis.Key,
    mouse: vaxis.Mouse,
    winsize: vaxis.Winsize,
    paste_start,
    paste_end,
    /// An agent event. The TUI frees it.
    agent: protocol.core.Event,
    /// The timer of this widget expired.
    tick: vxfw.Widget,
};

/// The one queue the TUI reads: input, agent events and timers all arrive here.
pub const Queue = vaxis.Queue(Event, 512);

pub const Action = enum {
    none,
    submit,
    interrupt,
    clear_prompt,
    quit,
    page_up,
    page_down,
    insert_newline,
    toggle_expanded,

    const TerminalState = struct {
        working: bool,
        has_text: bool,
    };

    /// Get the Action for the given key, depending on the current terminal state.
    pub fn forKey(key: vaxis.Key, state: TerminalState) Action {
        if (key.matches('c', .{ .ctrl = true })) {
            if (state.working) {
                return .interrupt;
            }

            return if (state.has_text) .clear_prompt else .quit;
        }

        if (key.matches('o', .{ .ctrl = true })) {
            return .toggle_expanded;
        }

        if (key.matches(vaxis.Key.escape, .{})) {
            return if (state.working) .interrupt else .none;
        }

        if (key.matches(vaxis.Key.enter, .{ .shift = true }) or key.matches(vaxis.Key.enter, .{ .alt = true })) {
            return .insert_newline;
        }

        if (key.matches(vaxis.Key.enter, .{})) {
            return .submit;
        }

        if (key.matches(vaxis.Key.page_up, .{})) {
            return .page_up;
        }

        if (key.matches(vaxis.Key.page_down, .{})) {
            return .page_down;
        }

        return .none;
    }
};

/// Collects the per-character key events that vaxis delivers between paste_start
/// and paste_end, so that a bracketed paste becomes one editor insert.
const PasteBuffer = struct {
    gpa: std.mem.Allocator,
    text: std.ArrayList(u8) = .empty,
    active: bool = false,

    fn init(gpa: std.mem.Allocator) PasteBuffer {
        return .{ .gpa = gpa };
    }

    fn deinit(self: *PasteBuffer) void {
        self.text.deinit(self.gpa);
    }

    /// Handles paste events. Returns true when the event belongs to a paste and
    /// the caller must not run the key action table.
    fn handle(self: *PasteBuffer, event: Event, editor: *editors.Editor) !bool {
        switch (event) {
            .paste_start => {
                self.active = true;
                self.text.clearRetainingCapacity();
                return true;
            },
            .paste_end => {
                if (!self.active) return false;
                self.active = false;
                try editor.insertPaste(self.text.items);
                self.text.clearRetainingCapacity();
                return true;
            },
            .key_press => |key| {
                if (!self.active) return false;
                if (key.text) |text| {
                    try self.text.appendSlice(self.gpa, text);
                } else if (key.matches(vaxis.Key.enter, .{}) or key.matches('j', .{ .ctrl = true })) {
                    try self.text.append(self.gpa, '\n');
                } else if (key.matches(vaxis.Key.tab, .{})) {
                    try self.text.append(self.gpa, '\t');
                }
                return true;
            },
            else => return false,
        }
    }
};

/// Owns the TUI state: the transcript, the editor, the widgets and the timers,
/// and drives an agent. The terminal and the event loop stay in `run`, so a test can build
/// one of these without a pty.
///
/// Never copy or move a `Tui` after `init`: the view holds pointers into the
/// transcript and the editor. `init` takes the pointer so that cannot happen by
/// accident.
pub const Tui = struct {
    io: std.Io,
    gpa: std.mem.Allocator,
    transcript: transcripts.Transcript,
    editor: editors.Editor,
    /// Prompts that wait to run, in queue order.
    queued: std.ArrayList([]const u8),
    view: View,
    paste: PasteBuffer,
    queue: *Queue,
    timers: Timers,
    agent: *agent.Agent,
    ctx: vxfw.EventContext,
    /// True when an event changed what the next frame shows.
    dirty: bool,

    pub fn init(
        self: *Tui,
        gpa: std.mem.Allocator,
        io: std.Io,
        queue: *Queue,
        core: *agent.Agent,
        // TODO: `model` should not be owned by Tui.init, likely not `cwd`
        // either (these are both state of the core, not the TUI, so these
        // parameters should be sent to the TUI by the core)
        model: []const u8,
        cwd: []const u8,
    ) void {
        self.* = undefined;
        self.io = io;
        self.gpa = gpa;
        self.transcript = .init(gpa);
        self.editor = .init(gpa);
        self.queued = .empty;
        self.view = .init(gpa, io);
        self.view.model = model;
        self.view.cwd = cwd;
        self.paste = PasteBuffer.init(gpa);
        self.queue = queue;
        self.timers = .init(gpa, io, queue);
        self.agent = core;
        self.ctx = .{
            .io = io,
            .alloc = gpa,
            .phase = .capturing,
            .cmds = .empty,
            .consume_event = false,
            .redraw = false,
            .quit = false,
        };
        self.dirty = true;
    }

    /// Closes the queue, stops the agent and the timers, and frees the events nobody read.
    pub fn deinit(self: *Tui) void {
        // The agent and the timers wait while the queue is full, so it closes before they stop.
        self.queue.close(error.Closed);
        self.agent.stop();
        self.timers.deinit();
        while (self.queue.tryPop() catch null) |event| switch (event) {
            .agent => |unread| unread.deinit(self.gpa),
            else => {},
        };
        self.ctx.cmds.deinit(self.gpa);
        self.paste.deinit();
        self.view.deinit();
        self.editor.deinit();
        for (self.queued.items) |prompt| self.gpa.free(prompt);
        self.queued.deinit(self.gpa);
        self.transcript.deinit();
    }

    /// Starts the agent and the timers.
    pub fn start(self: *Tui) !void {
        try self.agent.start(.{ .ctx = self.queue, .sendFn = sendAgentEvent, .tryPushFn = tryPushAgentEvent });
        try self.timers.start();
    }

    fn sendAgentEvent(ctx: *anyopaque, event: protocol.core.Event) bool {
        const queue: *Queue = @ptrCast(@alignCast(ctx));
        queue.push(.{ .agent = event }) catch |err| {
            // A provider task that is canceled during the push must still stop.
            if (err == error.Canceled) queue.io.recancel();
            return false;
        };
        return true;
    }

    fn tryPushAgentEvent(ctx: *anyopaque, event: protocol.core.Event) bool {
        const queue: *Queue = @ptrCast(@alignCast(ctx));
        return queue.tryPush(.{ .agent = event }) catch false;
    }

    /// Applies one event. Returns false when the user quits. A resize is the
    /// caller's, because it needs the terminal.
    pub fn handle(self: *Tui, event: Event, width: u16) !bool {
        if (event != .mouse) self.dirty = true;
        // vaxis sends a bracketed paste as paste_start, one key per character and
        // paste_end. Collect it so the paste is one insert and never reaches the
        // key action table, where an Enter inside it would submit the prompt.
        if (try self.paste.handle(event, &self.editor)) return true;
        switch (event) {
            .key_press => |key| {
                const action = Action.forKey(key, .{
                    .working = self.view.working,
                    .has_text = !self.editor.isEmpty(),
                });
                switch (action) {
                    .quit => return false,
                    .interrupt => self.agent.interrupt(),
                    .clear_prompt => self.editor.clear(),
                    .submit => try self.submit(),
                    .insert_newline => try self.editor.newline(),
                    .toggle_expanded => self.transcript.toggleExpanded(),
                    .page_up => self.view.pageUp(),
                    .page_down => self.view.pageDown(),
                    .none => try self.editor.handleKey(key, width),
                }
            },
            .mouse => |mouse| switch (mouse.button) {
                // TODO: make scroll size/rate configurable
                .wheel_up, .wheel_down => |button| {
                    if (button == .wheel_up) self.view.scrollUp(3) else self.view.scrollDown(3);
                    self.dirty = true;
                },
                else => try self.click(mouse),
            },
            .winsize, .paste_start, .paste_end => {},
            .agent => |update| switch (update) {
                // The agent reports when it picks work up and when it runs out, so
                // the spinner follows the run and not the submit.
                .run_start => if (self.view.setWorking(true)) |tick| try self.timers.arm(tick),
                .run_end => _ = self.view.setWorking(false),
                .prompt_queued => |prompt| self.queued.append(self.gpa, prompt) catch |err| {
                    self.gpa.free(prompt);
                    return err;
                },
                .prompt_start => {
                    const prompt = self.queued.orderedRemove(0);
                    self.transcript.items.append(self.gpa, .{ .user = prompt }) catch |err| {
                        self.gpa.free(prompt);
                        return err;
                    };
                    self.view.toBottom();
                },
                .prompts_returned => |returned| {
                    defer self.gpa.free(returned.text);
                    for (self.queued.items[0..returned.count]) |prompt| self.gpa.free(prompt);
                    self.queued.replaceRangeAssumeCapacity(0, returned.count, &.{});
                    try self.restore(returned.text);
                },
                .text_delta,
                .thinking_delta,
                .tool_call,
                .tool_result,
                .notice,
                => self.transcript.apply(update),
            },
            .tick => |widget| {
                self.ctx.consume_event = false;
                self.ctx.redraw = true;
                self.ctx.phase = .at_target;
                try widget.handleEvent(&self.ctx, .tick);
                try self.runCommands();
            },
        }
        return true;
    }

    fn runCommands(self: *Tui) !void {
        defer self.ctx.cmds.clearRetainingCapacity();
        for (self.ctx.cmds.items) |command| switch (command) {
            .tick => |next| try self.timers.arm(next),
            else => {},
        };
    }

    /// Sends the prompt in the editor to the agent, or keeps it in the editor
    /// and reports why not.
    pub fn submit(self: *Tui) !void {
        if (self.editor.isEmpty()) return;
        const prompt = try self.editor.expand();
        if (self.agent.trySubmit(prompt)) {
            self.editor.clear();
            return;
        }
        self.gpa.free(prompt);
        const notice = try self.gpa.dupe(u8, "the agent is busy; try again");
        errdefer self.gpa.free(notice);
        try self.transcript.items.append(self.gpa, .{ .notice = .{ .level = .err, .text = notice } });
    }

    /// Puts returned prompt text before the editor text, a blank line between
    /// the parts, and leaves out parts that are only whitespace.
    fn restore(self: *Tui, text: []const u8) !void {
        if (std.mem.trim(u8, text, &std.ascii.whitespace).len == 0) return;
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

    /// Hands a click to the widget under the pointer, so a tool block expands.
    fn click(self: *Tui, mouse: vaxis.Mouse) !void {
        if (mouse.type != .press or mouse.button != .left) return;
        if (mouse.row < 0 or mouse.col < 0) return;
        var hits: std.ArrayList(vxfw.HitResult) = .empty;
        defer hits.deinit(self.gpa);
        try self.view.hitTest(self.gpa, .{ .row = @intCast(mouse.row), .col = @intCast(mouse.col) }, &hits);
        const target = hits.getLastOrNull() orelse return;
        self.ctx.consume_event = false;
        self.ctx.redraw = false;
        self.ctx.phase = .at_target;
        try target.widget.handleEvent(&self.ctx, .{ .mouse = mouse });
        if (self.ctx.redraw) self.dirty = true;
        try self.runCommands();
    }

    pub fn draw(self: *Tui, win: vaxis.Window) !void {
        self.dirty = false;
        self.view.queued = self.queued.items;
        try self.view.render(win, &self.transcript, &self.editor);
    }
};

pub fn run(
    gpa: std.mem.Allocator,
    io: std.Io,
    env_map: *std.process.Environ.Map,
    model: []const u8,
    core: *agent.Agent,
    cwd: []const u8,
) !void {
    var tty_buffer: [4096]u8 = undefined;
    var tty = try vaxis.Tty.init(io, &tty_buffer);
    defer tty.deinit();

    var vx = try vaxis.init(io, gpa, env_map, .{});
    defer vx.deinit(gpa, tty.writer());

    var loop: vaxis.Loop(Event) = .init(io, &tty, &vx);
    try loop.start();
    defer loop.stop();

    try vx.enterAltScreen(tty.writer());
    try vx.setMouseMode(tty.writer(), true);
    try vx.setBracketedPaste(tty.writer(), true);
    try vx.queryTerminal(tty.writer(), .fromSeconds(1));
    // A terminal with in-band resize reports sizes itself; others need SIGWINCH.
    const signal_resize = !vx.state.in_band_resize;
    if (signal_resize) try loop.installResizeHandler();
    defer if (signal_resize) loop.uninstallResizeHandler();

    var tui: Tui = undefined;
    tui.init(gpa, io, &loop.queue, core, model, cwd);
    defer tui.deinit();
    try tui.start();

    while (true) {
        // Apply the queued events, then draw once. The limit keeps a flood of
        // events from delaying the frame forever.
        var next: ?Event = try loop.nextEvent();
        var budget: usize = 512;
        while (next) |event| : (next = if (budget == 0) null else try loop.tryEvent()) {
            budget -= 1;
            switch (event) {
                .winsize => |size| {
                    try vx.resize(gpa, tty.writer(), size);
                    tui.dirty = true;
                },
                else => if (!try tui.handle(event, vx.window().width)) return,
            }
        }

        // One redraw when the paste ends instead of one per pasted character.
        if (tui.paste.active or !tui.dirty) continue;

        try tui.draw(vx.window());
        try vx.render(tty.writer());
    }
}

/// Posts a `.tick` event when the deadline of a widget's timer passes. A
/// widget has at most one timer: arming it again moves the deadline.
const Timers = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    queue: *Queue,
    armed: std.ArrayList(vxfw.Tick) = .empty,
    mutex: std.Io.Mutex = .init,
    changed: std.Io.Condition = .init,
    task: ?std.Io.Future(std.Io.Cancelable!void) = null,

    fn init(gpa: std.mem.Allocator, io: std.Io, queue: *Queue) Timers {
        return .{ .gpa = gpa, .io = io, .queue = queue };
    }

    /// Stops the task. Close the queue first if it can be full.
    fn deinit(self: *Timers) void {
        if (self.task) |*task| task.cancel(self.io) catch {};
        self.armed.deinit(self.gpa);
    }

    fn start(self: *Timers) !void {
        self.task = try self.io.concurrent(taskMain, .{self});
    }

    fn arm(self: *Timers, tick: vxfw.Tick) !void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        for (self.armed.items) |*armed| {
            if (armed.widget.eql(tick.widget)) {
                armed.deadline = tick.deadline;
                break;
            }
        } else try self.armed.append(self.gpa, tick);
        self.changed.signal(self.io);
    }

    fn taskMain(self: *Timers) std.Io.Cancelable!void {
        try self.mutex.lock(self.io);
        defer self.mutex.unlock(self.io);
        while (true) {
            if (self.armed.items.len == 0) {
                try self.changed.wait(self.io, &self.mutex);
                continue;
            }
            var first: usize = 0;
            for (self.armed.items, 0..) |armed, index| {
                if (armed.deadline.nanoseconds < self.armed.items[first].deadline.nanoseconds) first = index;
            }
            const due = self.armed.items[first];
            if (std.Io.Timestamp.now(self.io, .awake).durationTo(due.deadline).nanoseconds > 0) {
                // Wakes early when a timer changes; a spurious wakeup only loops.
                self.changed.waitTimeout(self.io, &self.mutex, .{ .deadline = .{ .raw = due.deadline, .clock = .awake } }) catch |err| switch (err) {
                    error.Canceled => return error.Canceled,
                    error.Timeout => {},
                };
                continue;
            }
            _ = self.armed.swapRemove(first);
            self.mutex.unlock(self.io);
            defer self.mutex.lockUncancelable(self.io);
            self.queue.push(.{ .tick = due.widget }) catch |err| if (err == error.Canceled) return error.Canceled;
        }
    }
};

test "the key table maps the interrupt and quit keys" {
    try testing.expectEqual(Action.interrupt, Action.forKey(.{
        .codepoint = 'c',
        .mods = .{ .ctrl = true },
    }, .{
        .working = true,
        .has_text = false,
    }));

    try testing.expectEqual(Action.quit, Action.forKey(.{
        .codepoint = 'c',
        .mods = .{ .ctrl = true },
    }, .{
        .working = false,
        .has_text = false,
    }));

    try testing.expectEqual(Action.clear_prompt, Action.forKey(.{
        .codepoint = 'c',
        .mods = .{ .ctrl = true },
    }, .{
        .working = false,
        .has_text = true,
    }));

    try testing.expectEqual(Action.interrupt, Action.forKey(.{ .codepoint = vaxis.Key.escape }, .{
        .working = true,
        .has_text = false,
    }));

    try testing.expectEqual(Action.none, Action.forKey(.{ .codepoint = vaxis.Key.escape }, .{
        .working = false,
        .has_text = false,
    }));
}

test "ctrl o toggles the expanded state" {
    for ([_]bool{ false, true }) |working| {
        try testing.expectEqual(Action.toggle_expanded, Action.forKey(.{
            .codepoint = 'o',
            .mods = .{ .ctrl = true },
        }, .{
            .working = working,
            .has_text = true,
        }));
    }
}

test "enter submits and shift enter inserts a newline" {
    try testing.expectEqual(Action.submit, Action.forKey(.{ .codepoint = vaxis.Key.enter }, .{
        .working = false,
        .has_text = false,
    }));

    try testing.expectEqual(Action.submit, Action.forKey(.{ .codepoint = vaxis.Key.enter }, .{
        .working = true,
        .has_text = false,
    }));

    try testing.expectEqual(Action.insert_newline, Action.forKey(.{ .codepoint = vaxis.Key.enter, .mods = .{ .shift = true } }, .{
        .working = false,
        .has_text = false,
    }));

    try testing.expectEqual(Action.page_up, Action.forKey(.{ .codepoint = vaxis.Key.page_up }, .{
        .working = false,
        .has_text = false,
    }));
}

test "a bracketed paste inserts once and never submits" {
    var paste = PasteBuffer.init(testing.allocator);
    defer paste.deinit();

    var editor = editors.Editor.init(testing.allocator);
    defer editor.deinit();

    // Keys outside a paste belong to the key action table.
    try testing.expect(!try paste.handle(.{ .key_press = .{ .codepoint = 'x', .text = "x" } }, &editor));
    try testing.expectEqualStrings("", editor.slice());

    // vaxis sends paste_start, one key per character (a newline is Enter) and paste_end.
    const events = [_]Event{
        .paste_start,
        .{ .key_press = .{ .codepoint = 'a', .text = "a" } },
        .{ .key_press = .{ .codepoint = vaxis.Key.enter } },
        .{ .key_press = .{ .codepoint = 'b', .text = "b" } },
        .paste_end,
    };
    for (events) |event| try testing.expect(try paste.handle(event, &editor));

    try testing.expect(!paste.active);
    try testing.expectEqualStrings("a\nb", editor.slice());
}

test "a paste maps control keys to text and ignores the rest" {
    var paste = PasteBuffer.init(testing.allocator);
    defer paste.deinit();

    var editor = editors.Editor.init(testing.allocator);
    defer editor.deinit();

    const events = [_]Event{
        .paste_start,
        .{ .key_press = .{ .codepoint = 'a', .text = "a" } },
        .{ .key_press = .{ .codepoint = 'j', .mods = .{ .ctrl = true } } },
        .{ .key_press = .{ .codepoint = vaxis.Key.tab } },
        .{ .key_press = .{ .codepoint = vaxis.Key.left } },
        .{ .key_press = .{ .codepoint = 'b', .text = "b" } },
        .paste_end,
    };
    for (events) |event| try testing.expect(try paste.handle(event, &editor));

    // insertPaste expands tabs, so the tab arrives as four spaces.
    try testing.expectEqualStrings("a\n    b", editor.slice());
}

test "a paste of more than ten lines becomes one marker that expands for the agent" {
    var paste = PasteBuffer.init(testing.allocator);
    defer paste.deinit();

    var editor = editors.Editor.init(testing.allocator);
    defer editor.deinit();

    try testing.expect(try paste.handle(.paste_start, &editor));
    var buf: [1]u8 = undefined;
    for ("abcdefghijkl", 0..) |char, index| {
        if (index > 0) try testing.expect(try paste.handle(.{ .key_press = .{ .codepoint = vaxis.Key.enter } }, &editor));
        buf[0] = char;
        try testing.expect(try paste.handle(.{ .key_press = .{ .codepoint = char, .text = &buf } }, &editor));
    }
    try testing.expect(try paste.handle(.paste_end, &editor));

    // A single insert produces the marker; one insert per character would not.
    try testing.expectEqualStrings("[paste #1 +12 lines]", editor.slice());
    try testing.expectEqual(@as(usize, 1), editor.pasteCount());

    const taken = try editor.take();
    defer testing.allocator.free(taken);
    try testing.expectEqualStrings("a\nb\nc\nd\ne\nf\ng\nh\ni\nj\nk\nl", taken);
}

/// A widget that re-arms itself, like the spinner does.
const RearmingWidget = struct {
    calls: usize = 0,

    fn widget(self: *RearmingWidget) vxfw.Widget {
        return .{ .userdata = self, .eventHandler = handle, .drawFn = draw };
    }

    fn handle(ptr: *anyopaque, ctx: *vxfw.EventContext, event: vxfw.Event) anyerror!void {
        const self: *RearmingWidget = @ptrCast(@alignCast(ptr));
        switch (event) {
            .tick => {
                self.calls += 1;
                try ctx.tick(5, self.widget());
            },
            else => {},
        }
    }

    fn draw(ptr: *anyopaque, ctx: vxfw.DrawContext) std.mem.Allocator.Error!vxfw.Surface {
        const self: *RearmingWidget = @ptrCast(@alignCast(ptr));
        return vxfw.Surface.init(ctx.arena, self.widget(), .{ .width = 1, .height = 1 });
    }
};

fn tickIn(ms: u32, widget: vxfw.Widget) vxfw.Tick {
    const deadline = std.Io.Timestamp.now(testing.io, .awake).addDuration(.fromMilliseconds(ms));
    return .{ .deadline = deadline, .widget = widget };
}

/// Closes a queue after a while, so a test that waits for an event fails and
/// does not hang.
const Watchdog = struct {
    future: std.Io.Future(void),

    fn start(queue: *Queue) !Watchdog {
        return .{ .future = try testing.io.concurrent(closeLater, .{queue}) };
    }

    fn stop(self: *Watchdog) void {
        self.future.cancel(testing.io);
    }

    fn closeLater(queue: *Queue) void {
        testing.io.sleep(.fromSeconds(10), .awake) catch return;
        queue.close(error.Timeout);
    }
};

/// Started timers that post into their own queue. Do not move it after `init`.
const TimerTest = struct {
    queue: Queue,
    timers: Timers,
    watchdog: Watchdog,

    fn init(self: *TimerTest) !void {
        self.queue = .init(testing.io);
        self.timers = .init(testing.allocator, testing.io, &self.queue);
        try self.timers.start();
        self.watchdog = try .start(&self.queue);
    }

    fn deinit(self: *TimerTest) void {
        self.watchdog.stop();
        self.queue.close(error.Closed);
        self.timers.deinit();
    }

    fn expectTick(self: *TimerTest, widget: vxfw.Widget) !void {
        const event = try self.queue.pop();
        try testing.expect(event == .tick and event.tick.eql(widget));
    }
};

test "a timer posts a tick for its widget when its deadline passes" {
    var widget: RearmingWidget = .{};
    var timers: TimerTest = undefined;
    try timers.init();
    defer timers.deinit();

    try timers.timers.arm(tickIn(10, widget.widget()));
    try timers.expectTick(widget.widget());
}

test "a fired timer does not fire again" {
    var first: RearmingWidget = .{};
    var second: RearmingWidget = .{};
    var timers: TimerTest = undefined;
    try timers.init();
    defer timers.deinit();

    try timers.timers.arm(tickIn(0, first.widget()));
    try timers.expectTick(first.widget());
    try timers.timers.arm(tickIn(20, second.widget()));
    try timers.expectTick(second.widget());
}

test "timers fire in deadline order" {
    var late: RearmingWidget = .{};
    var early: RearmingWidget = .{};
    var timers: TimerTest = undefined;
    try timers.init();
    defer timers.deinit();

    try timers.timers.arm(tickIn(40, late.widget()));
    try timers.timers.arm(tickIn(0, early.widget()));
    try timers.expectTick(early.widget());
    try timers.expectTick(late.widget());
}

test "arming a widget again replaces its deadline" {
    var moved: RearmingWidget = .{};
    var other: RearmingWidget = .{};
    var timers: TimerTest = undefined;
    try timers.init();
    defer timers.deinit();

    try timers.timers.arm(tickIn(200, moved.widget()));
    try timers.timers.arm(tickIn(60_000, moved.widget()));
    try timers.timers.arm(tickIn(400, other.widget()));
    try timers.expectTick(other.widget());
}

const Fixture = @import("view/testing.zig").Fixture;
const Fake = @import("providers/fake.zig").Fake;
const Scripted = @import("testing.zig").Scripted;

/// Applies queued events until the agent is idle and the transcript ends with `answer`.
fn applyUntilAnswer(tui: *Tui, answer: []const u8) !void {
    var watchdog: Watchdog = try .start(tui.queue);
    defer watchdog.stop();
    while (true) {
        _ = try tui.handle(try tui.queue.pop(), 80);
        const items = tui.transcript.items.items;
        const last = if (items.len > 0) items[items.len - 1] else null;
        const answered = last != null and last.? == .assistant and std.mem.eql(u8, last.?.assistant.items, answer);
        if (answered and !tui.view.working) return;
    }
}

test "the tools prompt shows every tool call as done and then the answer" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var dir = try tools.TestDir.init();
    defer dir.deinit();

    var fake: Fake = .{ .io = testing.io, .cwd = dir.root };
    var queue: Queue = .init(testing.io);
    var tui: Tui = undefined;
    var core: agent.Agent = undefined;
    core.init(testing.allocator, testing.io, testing.environ, fake.asProvider(), "system");
    defer core.deinit();
    tui.init(testing.allocator, testing.io, &queue, &core, "fake", dir.root);
    defer tui.deinit();
    try tui.start();

    try tui.editor.insert("tools");
    try tui.submit();
    try applyUntilAnswer(&tui, "done");
    try testing.expectEqualStrings("ho", try dir.read("fake.txt"));

    var screen: Fixture = undefined;
    try screen.init(40, 240);
    defer screen.deinit();
    try tui.draw(screen.win);

    const user_bg = 8;
    const ok_bg = 2;
    const expected = [_]struct { prefix: []const u8, bg: ?u8 }{
        .{ .prefix = " tools ", .bg = user_bg },
        .{ .prefix = "running the tools ", .bg = null },
        .{ .prefix = " write ", .bg = ok_bg },
        .{ .prefix = " read ", .bg = ok_bg },
        .{ .prefix = " 1 file(s), 1 lines ", .bg = ok_bg },
        .{ .prefix = " edit ", .bg = ok_bg },
        .{ .prefix = " bash cat fake.txt ", .bg = ok_bg },
        .{ .prefix = " exit 0, ", .bg = ok_bg },
        .{ .prefix = "done ", .bg = null },
    };
    var found: usize = 0;
    var line: u16 = 0;
    while (line < screen.win.height and found < expected.len) : (line += 1) {
        const want = expected[found];
        if (!std.mem.startsWith(u8, try screen.row(line, arena), want.prefix)) continue;
        if (want.bg) |bg| try testing.expectEqual(vaxis.Color{ .index = bg }, screen.style(0, line).bg);
        found += 1;
    }
    try testing.expectEqual(expected.len, found);
}

test "a tick runs its widget and arms the timer the widget asks for" {
    var fake: Fake = .{ .io = testing.io, .cwd = "." };
    var queue: Queue = .init(testing.io);
    var tui: Tui = undefined;
    var core: agent.Agent = undefined;
    core.init(testing.allocator, testing.io, testing.environ, fake.asProvider(), "system");
    defer core.deinit();
    tui.init(testing.allocator, testing.io, &queue, &core, "fake", ".");
    defer tui.deinit();
    try tui.start();
    var watchdog: Watchdog = try .start(&queue);
    defer watchdog.stop();

    var widget: RearmingWidget = .{};
    try testing.expect(try tui.handle(.{ .tick = widget.widget() }, 80));
    try testing.expectEqual(@as(usize, 1), widget.calls);
    const event = try queue.pop();
    try testing.expect(event == .tick and event.tick.eql(widget.widget()));
}

test "closing the TUI while the agent waits for room in the queue frees every event" {
    const deltas: [2 * 512][]const u8 = @splat("x");
    var script: Scripted = .init(&.{.{ .text = &deltas }});
    defer script.deinit();
    var queue: Queue = .init(testing.io);
    var tui: Tui = undefined;
    var core: agent.Agent = undefined;
    core.init(testing.allocator, testing.io, testing.environ, script.asProvider(), "system");
    defer core.deinit();
    tui.init(testing.allocator, testing.io, &queue, &core, "fake", ".");
    defer tui.deinit();
    try tui.start();

    try tui.editor.insert("go");
    try tui.submit();
    // A watchdog alive during deinit would close the queue and hide a wrong
    // shutdown order, so that failure shows as a hang.
    var watchdog: Watchdog = try .start(&queue);
    defer watchdog.stop();
    const queued = try queue.pop();
    defer queued.agent.deinit(testing.allocator);
    try testing.expect(queued == .agent and queued.agent == .prompt_queued);
    const first = try queue.pop();
    try testing.expect(first == .agent and first.agent == .run_start);
}

test "run_start arms the spinner timer" {
    var script: Scripted = .init(&.{.{ .text = &.{"a"}, .hold = true }});
    defer script.deinit();
    var queue: Queue = .init(testing.io);
    var tui: Tui = undefined;
    var core: agent.Agent = undefined;
    core.init(testing.allocator, testing.io, testing.environ, script.asProvider(), "system");
    defer core.deinit();
    tui.init(testing.allocator, testing.io, &queue, &core, "fake", ".");
    defer tui.deinit();
    defer script.release();
    try tui.start();

    try tui.editor.insert("go");
    try tui.submit();
    var watchdog: Watchdog = try .start(&queue);
    defer watchdog.stop();
    while (true) {
        const event = try queue.pop();
        _ = try tui.handle(event, 80);
        if (event == .tick) break;
    }
    try testing.expect(tui.view.working);
}

/// Applies queued events up to and including the next agent event with `tag`.
fn applyUntil(tui: *Tui, tag: std.meta.Tag(protocol.core.Event)) !void {
    var watchdog: Watchdog = try .start(tui.queue);
    defer watchdog.stop();
    while (true) {
        const event = try tui.queue.pop();
        const found = event == .agent and event.agent == tag;
        _ = try tui.handle(event, 80);
        if (found) return;
    }
}

const enter: Event = .{ .key_press = .{ .codepoint = vaxis.Key.enter } };

test "a prompt submitted during a run waits dim below the transcript and then runs" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    var script: Scripted = .init(&.{ .{ .text = &.{"one"}, .hold = true }, .{ .text = &.{"two"} } });
    defer script.deinit();
    var queue: Queue = .init(testing.io);
    var tui: Tui = undefined;
    var core: agent.Agent = undefined;
    core.init(testing.allocator, testing.io, testing.environ, script.asProvider(), "system");
    defer core.deinit();
    tui.init(testing.allocator, testing.io, &queue, &core, "fake", ".");
    defer tui.deinit();
    defer script.release();
    try tui.start();

    try tui.editor.insert("first");
    _ = try tui.handle(enter, 80);
    try applyUntil(&tui, .text_delta);
    try tui.editor.insert("second");
    _ = try tui.handle(enter, 80);
    try applyUntil(&tui, .prompt_queued);

    try testing.expect(tui.editor.isEmpty());
    try testing.expectEqual(@as(usize, 1), tui.queued.items.len);
    try testing.expectEqualStrings("second", tui.queued.items[0]);
    try testing.expectEqualStrings("first", tui.transcript.items.items[0].user);
    try testing.expectEqual(@as(usize, 2), tui.transcript.items.items.len);

    var screen: Fixture = undefined;
    try screen.init(10, 40);
    defer screen.deinit();
    try tui.draw(screen.win);
    var line: u16 = 0;
    while (!std.mem.startsWith(u8, try screen.row(line, arena_state.allocator()), "second")) line += 1;
    try testing.expect(screen.style(0, line).dim);
    try testing.expectEqualStrings("one", std.mem.trimEnd(u8, try screen.row(line - 1, arena_state.allocator()), " "));

    script.release();
    try applyUntilAnswer(&tui, "two");
    try testing.expectEqual(@as(usize, 0), tui.queued.items.len);
    try testing.expectEqualStrings("second", tui.transcript.items.items[2].user);
}

test "a prompt that the event queue has no room for stays in the editor" {
    var script: Scripted = .init(&.{});
    defer script.deinit();
    var queue: Queue = .init(testing.io);
    var tui: Tui = undefined;
    var core: agent.Agent = undefined;
    core.init(testing.allocator, testing.io, testing.environ, script.asProvider(), "system");
    defer core.deinit();
    tui.init(testing.allocator, testing.io, &queue, &core, "fake", ".");
    defer tui.deinit();
    try tui.start();

    while (try queue.tryPush(.paste_start)) {}
    try tui.editor.insert("go");
    try tui.submit();

    try testing.expectEqualStrings("go", tui.editor.slice());
    try testing.expectEqual(@as(usize, 0), tui.queued.items.len);
    try testing.expectEqual(@as(usize, 0), core.waiting);
    const notice = tui.transcript.items.items[0].notice;
    try testing.expectEqualStrings("the agent is busy; try again", notice.text);
    try testing.expectEqual(@as(usize, 0), script.requests.items.len);
}

test "an interrupt returns the queued prompts to the editor in order and runs none of them" {
    var script: Scripted = .init(&.{.{ .text = &.{"par"}, .wait_for_abort = true }});
    defer script.deinit();
    var queue: Queue = .init(testing.io);
    var tui: Tui = undefined;
    var core: agent.Agent = undefined;
    core.init(testing.allocator, testing.io, testing.environ, script.asProvider(), "system");
    defer core.deinit();
    tui.init(testing.allocator, testing.io, &queue, &core, "fake", ".");
    defer tui.deinit();
    try tui.start();

    try tui.editor.insert("first");
    _ = try tui.handle(enter, 80);
    try applyUntil(&tui, .text_delta);
    try tui.editor.insert("second");
    _ = try tui.handle(enter, 80);
    try tui.editor.insert("  ");
    _ = try tui.handle(enter, 80);
    try tui.editor.insert("third");
    _ = try tui.handle(enter, 80);
    try tui.editor.insert("draft");
    _ = try tui.handle(.{ .key_press = .{ .codepoint = vaxis.Key.escape } }, 80);
    try applyUntil(&tui, .run_end);

    try testing.expectEqualStrings("second\n\nthird\n\ndraft", tui.editor.slice());
    try testing.expectEqual(@as(usize, 0), tui.queued.items.len);
    try testing.expectEqual(@as(usize, 1), script.requests.items.len);
}

test "returned prompts replace a draft that is only whitespace" {
    var fake: Fake = .{ .io = testing.io, .cwd = "." };
    var queue: Queue = .init(testing.io);
    var tui: Tui = undefined;
    var core: agent.Agent = undefined;
    core.init(testing.allocator, testing.io, testing.environ, fake.asProvider(), "system");
    defer core.deinit();
    tui.init(testing.allocator, testing.io, &queue, &core, "fake", ".");
    defer tui.deinit();

    try tui.editor.insert(" \n");
    try tui.restore("a");
    try testing.expectEqualStrings("a", tui.editor.slice());
    try tui.restore("");
    try testing.expectEqualStrings("a", tui.editor.slice());
}

fn appendTool(tui: *Tui) !void {
    try tui.transcript.items.append(testing.allocator, .{ .tool = .{
        .id = try testing.allocator.dupe(u8, "call"),
        .state = .ok,
        .call = try .init(testing.allocator, &.{.{ .text = "bash" }}),
        .collapsed = try .init(testing.allocator, &.{.{ .text = "exit 0" }}),
        .expanded = try .init(testing.allocator, &.{.{ .text = "out" }}),
    } });
}

test "a click expands the tool block under the pointer and motion needs no redraw" {
    var fake: Fake = .{ .io = testing.io, .cwd = "." };
    var queue: Queue = .init(testing.io);
    var tui: Tui = undefined;
    var core: agent.Agent = undefined;
    core.init(testing.allocator, testing.io, testing.environ, fake.asProvider(), "system");
    defer core.deinit();
    tui.init(testing.allocator, testing.io, &queue, &core, "fake", ".");
    defer tui.deinit();
    try appendTool(&tui);
    var screen: Fixture = undefined;
    try screen.init(12, 40);
    defer screen.deinit();
    try tui.draw(screen.win);

    try testing.expect(try tui.handle(.{ .mouse = .{ .col = 2, .row = 1, .button = .none, .mods = .{}, .type = .motion } }, 40));
    try testing.expect(!tui.dirty);
    try testing.expect(!tui.transcript.items.items[0].tool.open);

    try testing.expect(try tui.handle(.{ .mouse = .{ .col = 2, .row = 1, .button = .left, .mods = .{}, .type = .press } }, 40));
    try testing.expect(tui.dirty);
    try testing.expect(tui.transcript.items.items[0].tool.open);
}

test "the wheel scrolls the transcript" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var fake: Fake = .{ .io = testing.io, .cwd = "." };
    var queue: Queue = .init(testing.io);
    var tui: Tui = undefined;
    var core: agent.Agent = undefined;
    core.init(testing.allocator, testing.io, testing.environ, fake.asProvider(), "system");
    defer core.deinit();
    tui.init(testing.allocator, testing.io, &queue, &core, "fake", ".");
    defer tui.deinit();
    const lines = "0\n1\n2\n3\n4\n5\n6\n7\n8\n9\n10\n11\n12\n13\n14\n15";
    try tui.transcript.items.append(testing.allocator, .{ .assistant = .fromOwnedSlice(try testing.allocator.dupe(u8, lines)) });
    var screen: Fixture = undefined;
    try screen.init(12, 40);
    defer screen.deinit();
    // The transcript shows eight rows above the prompt.
    try tui.draw(screen.win);
    try testing.expect(std.mem.startsWith(u8, try screen.row(0, arena), "8 "));

    try testing.expect(try tui.handle(.{ .mouse = .{ .col = 2, .row = 1, .button = .wheel_up, .mods = .{}, .type = .press } }, 40));
    try testing.expect(tui.dirty);
    try tui.draw(screen.win);
    try testing.expect(std.mem.startsWith(u8, try screen.row(0, arena), "5 "));

    try testing.expect(try tui.handle(.{ .mouse = .{ .col = 2, .row = 1, .button = .wheel_down, .mods = .{}, .type = .press } }, 40));
    try tui.draw(screen.win);
    try testing.expect(std.mem.startsWith(u8, try screen.row(0, arena), "8 "));
}
