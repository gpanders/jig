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

const TerminalState = struct {
    working: bool,
    has_text: bool,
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

    /// Get the Action for the given key, depending on the current terminal state.
    pub fn forKey(key: vaxis.Key, state: TerminalState) Action {
        if (key.matches('c', .{ .ctrl = true })) {
            if (state.working) {
                return .interrupt;
            }

            return if (state.has_text) .clear_prompt else .quit;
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

/// Wakes the loop after a thread queues a message. A dropped wake is harmless:
/// the next message wakes the loop again.
fn wakeLoop(ctx: *const anyopaque) void {
    const loop: *vaxis.Loop(Event) = @ptrCast(@alignCast(@constCast(ctx)));
    _ = loop.tryPostEvent(.wake) catch {};
}

/// Runs prompts on one long-lived thread. The queue holds at most one prompt;
/// Enter is ignored while the agent works, so a second submit cannot arrive
/// before the worker takes the first. The worker frees each prompt it runs.
fn Worker(comptime Context: type) type {
    return struct {
        const Self = @This();

        io: std.Io,
        gpa: std.mem.Allocator,
        context: Context,
        run: *const fn (Context, []const u8) void,
        mutex: std.Io.Mutex = .init,
        condition: std.Io.Condition = .init,
        prompt: ?[]const u8 = null,
        stopping: bool = false,
        thread: ?std.Thread = null,

        fn start(self: *Self) !void {
            self.thread = try std.Thread.spawn(.{}, waitForWork, .{self});
        }

        fn submit(self: *Self, prompt: []const u8) void {
            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);
            std.debug.assert(self.prompt == null);
            self.prompt = prompt;
            self.condition.signal(self.io);
        }

        /// Runs the prompt in flight, then joins the thread.
        fn stop(self: *Self) void {
            {
                self.mutex.lockUncancelable(self.io);
                defer self.mutex.unlock(self.io);
                self.stopping = true;
                self.condition.signal(self.io);
            }
            if (self.thread) |thread| thread.join();
            self.thread = null;
        }

        fn waitForWork(self: *Self) void {
            while (true) {
                const prompt = blk: {
                    self.mutex.lockUncancelable(self.io);
                    defer self.mutex.unlock(self.io);

                    while (self.prompt == null and !self.stopping) {
                        self.condition.waitUncancelable(self.io, &self.mutex);
                    }

                    const prompt = self.prompt orelse return;
                    self.prompt = null;
                    break :blk prompt;
                };

                self.run(self.context, prompt);
                self.gpa.free(prompt);
            }
        }
    };
}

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

    var abort: tools.Abort = .{};
    defer abort.set(io);

    var transcript = transcripts.Transcript.init(gpa);
    defer transcript.deinit();

    var editor = editors.Editor.init(gpa);
    defer editor.deinit();

    var agent_state = agent.Agent.init(gpa, io, provider, &abort, system_prompt);
    defer agent_state.deinit();

    var view_state: view.root.View = .init(gpa, io, &transcript, &editor);
    defer view_state.deinit();
    view_state.model = model;
    view_state.cwd = cwd;

    var paste = PasteBuffer.init(gpa);
    defer paste.deinit();

    var agent_mailbox: agent.Mailbox = .{ .io = io, .wake = .{ .ctx = &loop, .notify = wakeLoop } };
    defer agent_mailbox.close();
    var tick_mailbox: TickMailbox = .{ .io = io, .wake = .{ .ctx = &loop, .notify = wakeLoop } };

    var run_context: RunContext = .{ .agent_state = &agent_state, .sink = agent_mailbox.sender() };
    var worker: Worker(*RunContext) = .{
        .io = io,
        .gpa = gpa,
        .context = &run_context,
        .run = RunContext.run,
    };
    try worker.start();
    // Closing the mailbox first releases the worker if it waits for room.
    defer {
        abort.set(io);
        agent_mailbox.close();
        var pending = agent_mailbox.drain();
        defer pending.deinit();
        while (pending.next()) |agent_event| agent.freeEvent(gpa, agent_event);
        worker.stop();
    }

    var ctx: vxfw.EventContext = .{
        .io = io,
        .alloc = gpa,
        .phase = .capturing,
        .cmds = .empty,
        .consume_event = false,
        .redraw = false,
        .quit = false,
    };
    defer ctx.cmds.deinit(gpa);

    var ticker: Ticker = .init(io, tick_mailbox.sender());
    try ticker.start();
    defer ticker.stop();

    while (true) {
        const event = try loop.nextEvent();
        // vaxis sends a bracketed paste as paste_start, one key per character and
        // paste_end. Collect it so the paste is one insert and never reaches the
        // key action table, where an Enter inside it would submit the prompt.
        if (!try paste.handle(event, &editor)) {
            switch (event) {
                .key_press => |key| {
                    const action = Action.forKey(key, .{
                        .working = view_state.working,
                        .has_text = !editor.isEmpty(),
                    });

                    switch (action) {
                        .quit => return,
                        .interrupt => abort.set(io),
                        .clear_prompt => editor.clear(),
                        .submit => {
                            if (!editor.isEmpty()) {
                                const prompt = try editor.take();
                                errdefer gpa.free(prompt);
                                // The transcript shows the text the agent receives.
                                const user = try gpa.dupe(u8, prompt);
                                errdefer gpa.free(user);
                                try transcript.items.append(gpa, .{ .user = user });
                                ticker.arm(view_state.setWorking(true));
                                view_state.toBottom();
                                abort.reset();
                                worker.submit(prompt);
                            }
                        },
                        .insert_newline => try editor.newline(),
                        .page_up => view_state.pageUp(),
                        .page_down => view_state.pageDown(),
                        .none => try editor.handleKey(key, vx.window().width),
                    }
                },
                .mouse => |mouse| switch (mouse.button) {
                    // TODO: make scroll size/rate configurable
                    .wheel_up => view_state.scrollUp(3),
                    .wheel_down => view_state.scrollDown(3),
                    else => {},
                },
                .winsize => |size| try vx.resize(gpa, tty.writer(), size),
                .paste => |text| try editor.insertPaste(text),
                .paste_start, .paste_end => {}, // Handled by paste.handle
                .wake => {
                    // Deliver the newest tick, if one is waiting, then the agent
                    // events. One redraw follows for the whole batch.
                    var ticks = tick_mailbox.drain();
                    const due = ticks.next();
                    ticks.deinit();
                    if (due) |tick| {
                        ctx.consume_event = false;
                        ctx.redraw = true;
                        ctx.phase = .at_target;
                        try tick.widget.handleEvent(&ctx, .tick);
                        for (ctx.cmds.items) |command| switch (command) {
                            .tick => |next| ticker.arm(next),
                            else => {},
                        };
                        ctx.cmds.clearRetainingCapacity();
                    }

                    var pending = agent_mailbox.drain();
                    defer pending.deinit();
                    while (pending.next()) |agent_event| {
                        if (agent_event == .run_end) {
                            ticker.arm(view_state.setWorking(false));
                        } else {
                            transcript.apply(agent_event);
                        }
                        agent.freeEvent(gpa, agent_event);
                    }
                },
            }
        }

        // One redraw when the paste ends instead of one per pasted character.
        if (paste.active) {
            continue;
        }

        try view_state.render(vx.window());
        try vx.render(tty.writer());
    }
}

const RunContext = struct {
    agent_state: *agent.Agent,
    sink: agent.Sink,

    fn run(self: *RunContext, prompt: []const u8) void {
        self.agent_state.run(prompt, self.sink);
    }
};

/// Posts the ticks the view asks for. A tick carries the widget that armed it, so
/// Posts the ticks the view asks for. A tick carries the widget that armed it, so
/// the loop can hand it back to that widget, as `vxfw.App` does with its timers.
/// One tick is enough: a newer deadline replaces an undelivered tick.
const TickMailbox = mailbox.Mailbox(vxfw.Tick, 1);

const Ticker = struct {
    io: std.Io,
    sink: TickMailbox.Sender,
    tick: ?vxfw.Tick = null,
    mutex: std.Io.Mutex = .init,
    condition: std.Io.Condition = .init,
    stopping: bool = false,
    thread: ?std.Thread = null,

    fn init(io: std.Io, sink: TickMailbox.Sender) Ticker {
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

const StubRun = struct {
    io: std.Io,
    mutex: std.Io.Mutex = .init,
    condition: std.Io.Condition = .init,
    runs: usize = 0,
    text: [32]u8 = undefined,
    len: usize = 0,

    fn run(self: *StubRun, prompt: []const u8) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        self.runs += 1;
        self.len = @min(prompt.len, self.text.len);
        @memcpy(self.text[0..self.len], prompt[0..self.len]);
        self.condition.broadcast(self.io);
    }

    fn waitForRuns(self: *StubRun, runs: usize) !void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        while (self.runs < runs) {
            try self.condition.waitTimeout(self.io, &self.mutex, .{ .duration = .{ .raw = std.Io.Duration.fromSeconds(5), .clock = .awake } });
        }
    }
};

test "one worker thread runs the queued prompts until it is stopped" {
    var stub: StubRun = .{ .io = testing.io };
    var worker: Worker(*StubRun) = .{
        .io = testing.io,
        .gpa = testing.allocator,
        .context = &stub,
        .run = StubRun.run,
    };
    try worker.start();
    defer worker.stop();

    worker.submit(try testing.allocator.dupe(u8, "first"));
    try stub.waitForRuns(1);
    try testing.expectEqualStrings("first", stub.text[0..stub.len]);

    // The same thread serves the next prompt, so the app spawns no thread per run.
    worker.submit(try testing.allocator.dupe(u8, "second"));
    try stub.waitForRuns(2);
    try testing.expectEqualStrings("second", stub.text[0..stub.len]);
}

test "the worker stops without work and frees a prompt queued at shutdown" {
    var stub: StubRun = .{ .io = testing.io };
    var worker: Worker(*StubRun) = .{
        .io = testing.io,
        .gpa = testing.allocator,
        .context = &stub,
        .run = StubRun.run,
    };
    try worker.start();
    worker.submit(try testing.allocator.dupe(u8, "queued"));
    worker.stop();

    try stub.waitForRuns(1);
    try testing.expectEqualStrings("queued", stub.text[0..stub.len]);
}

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

    fn sender(self: *TickQueue) TickMailbox.Sender {
        return self.mailbox.sender();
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
    var ticker = Ticker.init(testing.io, queue.sender());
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
    var ticker = Ticker.init(testing.io, queue.sender());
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
    var ticker = Ticker.init(testing.io, queue.sender());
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
    var ticker = Ticker.init(testing.io, queue.sender());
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
    var ticker = Ticker.init(testing.io, queue.sender());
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
