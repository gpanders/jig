const std = @import("std");
const testing = std.testing;

const vaxis = @import("vaxis");
const vxfw = vaxis.vxfw;

const agent = @import("agent.zig");
const editors = @import("editor.zig");
const Provider = @import("provider.zig").Provider;
const tools = @import("tools.zig");
const transcripts = @import("transcript.zig");
const view = @import("view.zig");
const mailbox = @import("mailbox.zig");

pub const Event = union(enum) {
    key_press: vaxis.Key,
    mouse: vaxis.Mouse,
    winsize: vaxis.Winsize,
    paste: []const u8,
    paste_start,
    paste_end,
    /// A thread queued work in a mailbox; drain it before the next frame.
    wake,
};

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
            return if (state.working) .none else .submit;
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

/// Owns the TUI state: the transcript, the editor, the widgets, the ticker and
/// the agent. The terminal and the event loop stay in `run`, so a test can build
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
    view: view.root.View,
    paste: PasteBuffer,
    ticker: Ticker,
    tick_mailbox: TickMailbox,
    agent_mailbox: agent.Mailbox,
    agent_state: agent.Agent,
    ctx: vxfw.EventContext,

    pub fn init(
        self: *Tui,
        gpa: std.mem.Allocator,
        io: std.Io,
        provider: Provider,
        // TODO: `model` should not be owned by Tui.init, likely not `cwd`
        // either (these are both state of the core, not the TUI, so these
        // parameters should be sent to the TUI by the core)
        model: []const u8,
        cwd: []const u8,
        system_prompt: []const u8,
    ) void {
        self.* = undefined;
        self.io = io;
        self.gpa = gpa;
        self.transcript = .init(gpa);
        self.editor = .init(gpa);
        self.view = .init(gpa, io, &self.transcript, &self.editor);
        self.view.model = model;
        self.view.cwd = cwd;
        self.paste = PasteBuffer.init(gpa);
        self.tick_mailbox = .{ .io = io };
        self.ticker = Ticker.init(io, &self.tick_mailbox);
        self.agent_mailbox = .{ .io = io };
        self.agent_state = .init(gpa, io, provider, &self.agent_mailbox, system_prompt);
        self.ctx = .{
            .io = io,
            .alloc = gpa,
            .phase = .capturing,
            .cmds = .empty,
            .consume_event = false,
            .redraw = false,
            .quit = false,
        };
    }

    pub fn deinit(self: *Tui) void {
        self.stop();
        self.ctx.cmds.deinit(self.gpa);
        self.agent_state.deinit();
        self.tick_mailbox.close();
        self.agent_mailbox.close();
        self.paste.deinit();
        self.view.deinit();
        self.editor.deinit();
        self.transcript.deinit();
    }

    /// Wakes both mailboxes into the loop and starts the agent and ticker threads.
    pub fn start(self: *Tui, loop: *vaxis.Loop(Event)) !void {
        self.agent_mailbox.wake = .{ .ctx = loop, .notify = wake };
        self.tick_mailbox.wake = .{ .ctx = loop, .notify = wake };
        try self.agent_state.start();
        try self.ticker.start();
    }

    /// Wakes the loop after a thread queues a message. A dropped wake is harmless:
    /// the next message wakes the loop again.
    fn wake(ctx: *const anyopaque) void {
        const loop: *vaxis.Loop(Event) = @ptrCast(@alignCast(@constCast(ctx)));
        _ = loop.tryPostEvent(.wake) catch {};
    }

    /// Stops the threads and frees events that were never applied.
    pub fn stop(self: *Tui) void {
        self.agent_state.stop();
        self.ticker.stop();
        var pending = self.agent_mailbox.drain();
        defer pending.deinit();
        while (pending.next()) |event| event.deinit(self.gpa);
    }

    pub fn interrupt(self: *Tui) void {
        self.agent_state.interrupt();
    }

    /// Drain events posted to the TUI's mailboxes.
    pub fn drainEvents(self: *Tui) !void {
        var agent_events = self.agent_mailbox.drain();
        defer agent_events.deinit();
        while (agent_events.next()) |event| switch (event) {
            // The agent reports when it picks work up and when it runs out, so
            // the spinner follows the run and not the submit.
            .run_start => {
                if (self.view.setWorking(true)) |tick| self.ticker.arm(tick);
            },
            .run_end => self.ticker.arm(self.view.setWorking(false)),
            .text_delta,
            .thinking_delta,
            .tool_call,
            .tool_result,
            .notice,
            => self.transcript.apply(event),
        };

        var ticks = self.tick_mailbox.drain();
        defer ticks.deinit();
        while (ticks.next()) |tick| {
            self.ctx.consume_event = false;
            self.ctx.redraw = true;
            self.ctx.phase = .at_target;
            try tick.widget.handleEvent(&self.ctx, .tick);
        }

        for (self.ctx.cmds.items) |command| switch (command) {
            .tick => |next| self.ticker.arm(next),
            else => {},
        };

        self.ctx.cmds.clearRetainingCapacity();
    }

    /// Sends the prompt in the editor to the agent, or reports why not.
    pub fn submit(self: *Tui) !void {
        if (self.editor.isEmpty()) return;
        const prompt = try self.editor.take();
        if (self.agent_state.submit(prompt)) {
            // The transcript shows the text the agent receives.
            const user = try self.gpa.dupe(u8, prompt);
            errdefer self.gpa.free(prompt);

            try self.transcript.items.append(self.gpa, .{ .user = user });
            self.view.toBottom();
        } else {
            self.gpa.free(prompt);
            const notice = try self.gpa.dupe(u8, "the agent is busy; the prompt was dropped");
            errdefer self.gpa.free(notice);

            try self.transcript.items.append(self.gpa, .{ .notice = .{ .level = .err, .text = notice } });
        }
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
    }

    pub fn draw(self: *Tui, win: vaxis.Window) !void {
        try self.view.render(win);
    }
};

pub fn run(
    gpa: std.mem.Allocator,
    io: std.Io,
    env_map: *std.process.Environ.Map,
    model: []const u8,
    provider: Provider,
    cwd: []const u8,
    system_prompt: []const u8,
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

    var tui: Tui = undefined;
    tui.init(gpa, io, provider, model, cwd, system_prompt);
    defer tui.deinit();
    try tui.start(&loop);

    while (true) {
        const event = try loop.nextEvent();
        // vaxis sends a bracketed paste as paste_start, one key per character and
        // paste_end. Collect it so the paste is one insert and never reaches the
        // key action table, where an Enter inside it would submit the prompt.
        if (!try tui.paste.handle(event, &tui.editor)) {
            switch (event) {
                .key_press => |key| {
                    const action = Action.forKey(key, .{
                        .working = tui.view.working,
                        .has_text = !tui.editor.isEmpty(),
                    });

                    switch (action) {
                        .quit => return,
                        .interrupt => tui.interrupt(),
                        .clear_prompt => tui.editor.clear(),
                        .submit => try tui.submit(),
                        .insert_newline => try tui.editor.newline(),
                        .toggle_expanded => tui.transcript.toggleExpanded(),
                        .page_up => tui.view.pageUp(),
                        .page_down => tui.view.pageDown(),
                        .none => try tui.editor.handleKey(key, vx.window().width),
                    }
                },
                .mouse => |mouse| switch (mouse.button) {
                    // TODO: make scroll size/rate configurable
                    .wheel_up => tui.view.scrollUp(3),
                    .wheel_down => tui.view.scrollDown(3),
                    else => try tui.click(mouse),
                },
                .winsize => |size| try vx.resize(gpa, tty.writer(), size),
                .paste => |text| try tui.editor.insertPaste(text),
                .paste_start, .paste_end => {}, // Handled by paste.handle
                .wake => try tui.drainEvents(),
            }
        }

        // One redraw when the paste ends instead of one per pasted character.
        if (tui.paste.active) {
            continue;
        }

        try tui.draw(vx.window());
        try vx.render(tty.writer());
    }
}
/// One tick is enough: a newer deadline replaces an undelivered tick.
const TickMailbox = mailbox.Mailbox(vxfw.Tick, 1);

const Ticker = struct {
    io: std.Io,
    sink: *TickMailbox,
    tick: ?vxfw.Tick = null,
    mutex: std.Io.Mutex = .init,
    condition: std.Io.Condition = .init,
    stopping: bool = false,
    thread: ?std.Thread = null,

    fn init(io: std.Io, sink: *TickMailbox) Ticker {
        return .{ .io = io, .sink = sink };
    }

    fn run(self: *Ticker) void {
        while (true) {
            const tick = tick: {
                self.mutex.lockUncancelable(self.io);
                defer self.mutex.unlock(self.io);
                if (self.stopping) return;

                const timeout: std.Io.Timeout = if (self.tick) |armed| timeout: {
                    const now = std.Io.Timestamp.now(self.io, .awake);
                    const remaining = now.durationTo(armed.deadline);
                    if (remaining.nanoseconds <= 0) break :tick armed;
                    break :timeout .{ .duration = .{ .raw = remaining, .clock = .awake } };
                } else .none;

                self.condition.waitTimeout(self.io, &self.mutex, timeout) catch {
                    const armed = self.tick orelse continue;
                    const now = std.Io.Timestamp.now(self.io, .awake);
                    if (now.durationTo(armed.deadline).nanoseconds > 0) continue;
                    self.tick = null;
                    break :tick armed;
                };
                continue;
            };

            // Dropped when a tick is already waiting: the next one carries the
            // newer deadline, and the loop wakes on the one that is queued.
            _ = self.sink.send(tick, .instant);
        }
    }

    fn start(self: *Ticker) !void {
        self.thread = try std.Thread.spawn(.{}, Ticker.run, .{self});
    }

    /// Arms the next tick, or parks the thread when there is none.
    fn arm(self: *Ticker, tick: ?vxfw.Tick) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        self.tick = tick;
        self.condition.signal(self.io);
    }

    fn stop(self: *Ticker) void {
        {
            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);
            self.stopping = true;
            self.condition.signal(self.io);
        }
        if (self.thread) |thread| thread.join();
        self.thread = null;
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

test "enter submits only while idle and shift enter inserts a newline" {
    try testing.expectEqual(Action.submit, Action.forKey(.{ .codepoint = vaxis.Key.enter }, .{
        .working = false,
        .has_text = false,
    }));

    try testing.expectEqual(Action.none, Action.forKey(.{ .codepoint = vaxis.Key.enter }, .{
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

    // Enter alone submits the prompt, so a paste must keep it away from the table.
    try testing.expectEqual(Action.submit, Action.forKey(.{ .codepoint = vaxis.Key.enter }, .{
        .working = false,
        .has_text = true,
    }));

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

/// A tick mailbox that signals a condition when a tick arrives, so tests wait
/// for the wake instead of polling.
const TickQueue = struct {
    io: std.Io,
    mailbox: TickMailbox = undefined,
    mutex: std.Io.Mutex = .init,
    condition: std.Io.Condition = .init,
    arrivals: usize = 0,

    fn init(self: *TickQueue) void {
        self.* = .{ .io = testing.io };
        self.mailbox = .{ .io = self.io, .wake = .{ .ctx = self, .notify = notify } };
    }

    fn notify(ctx: *const anyopaque) void {
        const self: *TickQueue = @ptrCast(@alignCast(@constCast(ctx)));
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        self.arrivals += 1;
        self.condition.broadcast(self.io);
    }

    /// Waits for the next tick, then drains the mailbox.
    fn next(self: *TickQueue, timeout: std.Io.Duration) !vxfw.Tick {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        while (self.arrivals == 0) {
            try self.condition.waitTimeout(self.io, &self.mutex, .{
                .duration = .{ .raw = timeout, .clock = .awake },
            });
        }
        self.arrivals -= 1;

        var pending = self.mailbox.drain();
        defer pending.deinit();
        return pending.next() orelse error.NoTick;
    }

    fn count(self: *TickQueue) usize {
        return self.mailbox.count();
    }

    fn idleFor(self: *TickQueue, duration: std.Io.Duration) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        self.condition.waitTimeout(self.io, &self.mutex, .{
            .duration = .{ .raw = duration, .clock = .awake },
        }) catch {};
    }
};

test "the ticker queues the armed tick when its deadline passes" {
    var widget_state: RearmingWidget = .{};
    var queue: TickQueue = undefined;
    queue.init();
    var ticker = Ticker.init(testing.io, &queue.mailbox);
    try ticker.start();
    defer ticker.stop();

    const armed = tickIn(10, widget_state.widget());
    ticker.arm(armed);

    const posted = try queue.next(.fromSeconds(5));
    try testing.expect(posted.widget.eql(armed.widget));
    try testing.expectEqual(armed.deadline.nanoseconds, posted.deadline.nanoseconds);
}

test "the ticker queues nothing while it has no armed tick" {
    var widget_state: RearmingWidget = .{};
    var queue: TickQueue = undefined;
    queue.init();
    var ticker = Ticker.init(testing.io, &queue.mailbox);
    try ticker.start();
    defer ticker.stop();

    queue.idleFor(.fromMilliseconds(40));
    try testing.expectEqual(@as(usize, 0), queue.count());

    ticker.arm(tickIn(10, widget_state.widget()));
    _ = try queue.next(.fromSeconds(5));

    ticker.arm(null);
    queue.idleFor(.fromMilliseconds(40));
    try testing.expectEqual(@as(usize, 0), queue.count());
}

test "a moved deadline takes effect before the old one expires" {
    var widget_state: RearmingWidget = .{};
    var queue: TickQueue = undefined;
    queue.init();
    var ticker = Ticker.init(testing.io, &queue.mailbox);
    try ticker.start();
    defer ticker.stop();

    ticker.arm(tickIn(10_000, widget_state.widget()));
    testing.io.sleep(.fromMilliseconds(10), .awake) catch {};
    ticker.arm(tickIn(10, widget_state.widget()));

    _ = try queue.next(.fromSeconds(5));
}

test "stopping the ticker interrupts a long wait and queues nothing" {
    var widget_state: RearmingWidget = .{};
    var queue: TickQueue = undefined;
    queue.init();
    var ticker = Ticker.init(testing.io, &queue.mailbox);
    try ticker.start();

    ticker.arm(tickIn(10_000, widget_state.widget()));
    testing.io.sleep(.fromMilliseconds(10), .awake) catch {};
    ticker.stop();

    try testing.expectEqual(@as(usize, 0), queue.count());
}

test "a tick re-arms the ticker through the command the widget returns" {
    var widget_state: RearmingWidget = .{};
    var queue: TickQueue = undefined;
    queue.init();
    var ticker = Ticker.init(testing.io, &queue.mailbox);
    try ticker.start();
    defer ticker.stop();

    var ctx: vxfw.EventContext = .{
        .io = testing.io,
        .alloc = testing.allocator,
        .cmds = .empty,
    };
    defer ctx.cmds.deinit(testing.allocator);

    // The path the event loop takes for a tick event.
    const armed = tickIn(0, widget_state.widget());
    try armed.widget.handleEvent(&ctx, .tick);
    try testing.expectEqual(@as(usize, 1), widget_state.calls);
    try testing.expectEqual(@as(usize, 1), ctx.cmds.items.len);

    const next = ctx.cmds.items[0].tick;
    try testing.expect(next.deadline.nanoseconds > armed.deadline.nanoseconds);

    ticker.arm(next);
    const posted = try queue.next(.fromSeconds(5));
    try testing.expect(posted.widget.eql(armed.widget));
}
const Fixture = @import("view/testing.zig").Fixture;
const Fake = @import("providers/fake.zig").Fake;

fn setEvent(ctx: *const anyopaque) void {
    const event: *std.Io.Event = @ptrCast(@alignCast(@constCast(ctx)));
    event.set(testing.io);
}

/// Applies agent events until the agent is idle and the transcript ends with `answer`.
fn applyUntilAnswer(tui: *Tui, arrived: *std.Io.Event, answer: []const u8) !void {
    const timeout: std.Io.Timeout = .{ .duration = .{ .raw = .fromSeconds(10), .clock = .awake } };
    const deadline = timeout.toDeadline(testing.io);
    while (true) {
        arrived.reset();
        try tui.drainEvents();
        const items = tui.transcript.items.items;
        const last = if (items.len > 0) items[items.len - 1] else null;
        const answered = last != null and last.? == .assistant and std.mem.eql(u8, last.?.assistant, answer);
        if (answered and !tui.view.working) return;
        arrived.waitTimeout(testing.io, deadline) catch |err| switch (err) {
            // A spurious wakeup also reports a timeout.
            error.Timeout => if (@import("abort.zig").expired(testing.io, deadline)) return error.Timeout,
            error.Canceled => unreachable,
        };
    }
}

test "the tools prompt shows every tool call as done and then the answer" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var dir = try tools.TestDir.init();
    defer dir.deinit();

    var fake: Fake = .{ .io = testing.io, .cwd = dir.root };
    var tui: Tui = undefined;
    tui.init(testing.allocator, testing.io, fake.asProvider(), "fake", dir.root, "system");
    defer tui.deinit();
    var arrived: std.Io.Event = .unset;
    tui.agent_mailbox.wake = .{ .ctx = &arrived, .notify = setEvent };
    try tui.agent_state.start();

    try tui.editor.insert("tools");
    try tui.submit();
    try applyUntilAnswer(&tui, &arrived, "done");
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
