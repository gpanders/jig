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

pub const Event = union(enum) {
    key_press: vaxis.Key,
    mouse: vaxis.Mouse,
    winsize: vaxis.Winsize,
    paste: []const u8,
    paste_start,
    paste_end,
    agent: agent.Event,
    tick: vxfw.Tick,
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

const Sink = struct {
    loop: *vaxis.Loop(Event),
    gpa: std.mem.Allocator,

    fn send(ctx: *anyopaque, event: agent.Event) void {
        const self: *Sink = @ptrCast(@alignCast(ctx));
        self.loop.postEvent(.{ .agent = event }) catch agent.freeEvent(self.gpa, event);
    }
};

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

    var sink: Sink = .{ .loop = &loop, .gpa = gpa };
    var run_context: RunContext = .{ .agent_state = &agent_state, .sink = &sink };
    var worker: Worker(*RunContext) = .{
        .io = io,
        .gpa = gpa,
        .context = &run_context,
        .run = RunContext.run,
    };
    try worker.start();
    defer worker.stop();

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

    var ticker: Ticker = .{ .io = io, .loop = &loop };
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
                .agent => |agent_event| {
                    if (agent_event == .run_end) {
                        ticker.arm(view_state.setWorking(false));
                    } else {
                        transcript.apply(agent_event);
                    }
                },
                .tick => |tick| {
                    ctx.consume_event = false;
                    ctx.redraw = true;
                    ctx.phase = .at_target;
                    try tick.widget.handleEvent(&ctx, .tick);
                    for (ctx.cmds.items) |command| switch (command) {
                        .tick => |next| ticker.arm(next),
                        else => {},
                    };
                    ctx.cmds.clearRetainingCapacity();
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
    sink: *Sink,

    fn run(self: *RunContext, prompt: []const u8) void {
        self.agent_state.run(prompt, .{ .ctx = self.sink, .send = Sink.send });
    }
};

/// Posts the ticks the view asks for. A tick carries the widget that armed it, so
/// the loop can hand it back to that widget, as `vxfw.App` does with its timers.
const Ticker = struct {
    io: std.Io,
    loop: *vaxis.Loop(Event),
    tick: ?vxfw.Tick = null,
    mutex: std.Io.Mutex = .init,
    condition: std.Io.Condition = .init,
    stopping: bool = false,
    thread: ?std.Thread = null,

    fn run(self: *Ticker) void {
        while (true) {
            const tick = tick: {
                self.mutex.lockUncancelable(self.io);
                defer self.mutex.unlock(self.io);
                if (self.stopping) {
                    return;
                }

                const timeout: std.Io.Timeout = if (self.tick) |tick| timeout: {
                    const now = std.Io.Timestamp.now(self.io, .awake);
                    const duration = now.durationTo(tick.deadline);
                    if (duration.nanoseconds <= 0) {
                        break :tick tick;
                    }

                    break :timeout .{ .duration = .{ .raw = duration, .clock = .awake } };
                } else .none;

                if (self.condition.waitTimeout(self.io, &self.mutex, timeout)) {
                    // Condition variable was signaled, did not reach deadline.
                    continue;
                } else |_| {
                    // Timeout expired, deadline reached.
                    const tick = self.tick.?;
                    self.tick = null;
                    break :tick tick;
                }
            };

            self.loop.postEvent(.{ .tick = tick }) catch {};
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

/// Records the ticks a ticker posts, so its timing can be tested without a terminal.
const StubPoster = struct {
    io: std.Io,
    mutex: std.Io.Mutex = .init,
    condition: std.Io.Condition = .init,
    ticks: usize = 0,
    last: ?vxfw.Tick = null,

    fn post(ctx: *anyopaque, tick: vxfw.Tick) void {
        const self: *StubPoster = @ptrCast(@alignCast(ctx));
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        self.ticks += 1;
        self.last = tick;
        self.condition.broadcast(self.io);
    }

    fn waitForTicks(self: *StubPoster, ticks: usize) !void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        while (self.ticks < ticks) {
            try self.condition.waitTimeout(self.io, &self.mutex, .{
                .duration = .{ .raw = std.Io.Duration.fromSeconds(5), .clock = .awake },
            });
        }
    }

    fn idleFor(self: *StubPoster, duration: std.Io.Duration) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        self.condition.waitTimeout(self.io, &self.mutex, .{
            .duration = .{ .raw = duration, .clock = .awake },
        }) catch {};
    }

    fn count(self: *StubPoster) usize {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        return self.ticks;
    }
};

/// A widget that re-arms itself once, like the spinner does.
const RearmingWidget = struct {
    calls: usize = 0,

    fn widget(self: *RearmingWidget) vxfw.Widget {
        return .{ .userdata = self, .eventHandler = handle, .drawFn = draw };
    }

    fn handle(ctx_ptr: *anyopaque, ectx: *vxfw.EventContext, event: vxfw.Event) anyerror!void {
        const self: *RearmingWidget = @ptrCast(@alignCast(ctx_ptr));
        switch (event) {
            .tick => {
                self.calls += 1;
                try ectx.tick(5, self.widget());
            },
            else => {},
        }
    }

    fn draw(ctx_ptr: *anyopaque, dctx: vxfw.DrawContext) std.mem.Allocator.Error!vxfw.Surface {
        const self: *RearmingWidget = @ptrCast(@alignCast(ctx_ptr));
        return vxfw.Surface.init(dctx.arena, self.widget(), .{ .width = 1, .height = 1 });
    }
};

fn deadlineIn(io: std.Io, ms: u32) std.Io.Timestamp {
    return std.Io.Timestamp.now(io, .awake).addDuration(.fromMilliseconds(ms));
}

fn tickIn(io: std.Io, ms: u32, widget: vxfw.Widget) vxfw.Tick {
    return .{ .deadline = deadlineIn(io, ms), .widget = widget };
}

test "the ticker posts the armed tick when its deadline passes" {
    var widget_state: RearmingWidget = .{};
    var stub: StubPoster = .{ .io = testing.io };
    var ticker: Ticker = .{ .io = testing.io, .ctx = &stub, .post = StubPoster.post };
    try ticker.start();
    defer ticker.stop();

    const armed = tickIn(testing.io, 10, widget_state.widget());
    ticker.arm(armed);
    try stub.waitForTicks(1);

    try testing.expect(stub.last.?.widget.eql(armed.widget));
}

test "the ticker posts nothing while it has no armed tick" {
    var stub: StubPoster = .{ .io = testing.io };
    var ticker: Ticker = .{ .io = testing.io, .ctx = &stub, .post = StubPoster.post };
    try ticker.start();
    defer ticker.stop();

    stub.idleFor(.fromMilliseconds(40));
    try testing.expectEqual(@as(usize, 0), stub.count());

    var widget_state: RearmingWidget = .{};
    ticker.arm(tickIn(testing.io, 10, widget_state.widget()));
    try stub.waitForTicks(1);

    ticker.arm(null);
    const ticks = stub.count();
    stub.idleFor(.fromMilliseconds(40));
    try testing.expectEqual(ticks, stub.count());
}

test "a moved deadline takes effect before the old one expires" {
    var widget_state: RearmingWidget = .{};
    var stub: StubPoster = .{ .io = testing.io };
    var ticker: Ticker = .{ .io = testing.io, .ctx = &stub, .post = StubPoster.post };
    try ticker.start();
    defer ticker.stop();

    ticker.arm(tickIn(testing.io, 10_000, widget_state.widget()));
    stub.idleFor(.fromMilliseconds(10));
    ticker.arm(tickIn(testing.io, 10, widget_state.widget()));
    try stub.waitForTicks(1);
}

test "stopping the ticker interrupts a long wait and posts nothing" {
    var widget_state: RearmingWidget = .{};
    var stub: StubPoster = .{ .io = testing.io };
    var ticker: Ticker = .{ .io = testing.io, .ctx = &stub, .post = StubPoster.post };
    try ticker.start();

    ticker.arm(tickIn(testing.io, 10_000, widget_state.widget()));
    stub.idleFor(.fromMilliseconds(10));
    ticker.stop();

    try testing.expectEqual(@as(usize, 0), stub.count());
}

test "a tick re-arms the ticker through the command the widget returns" {
    var widget_state: RearmingWidget = .{};
    var stub: StubPoster = .{ .io = testing.io };
    var ticker: Ticker = .{ .io = testing.io, .ctx = &stub, .post = StubPoster.post };
    try ticker.start();
    defer ticker.stop();

    var ctx: vxfw.EventContext = .{
        .io = testing.io,
        .alloc = testing.allocator,
        .cmds = .empty,
    };
    defer ctx.cmds.deinit(testing.allocator);

    // The same path the event loop takes for a tick event.
    const armed = tickIn(testing.io, 0, widget_state.widget());
    try armed.widget.handleEvent(&ctx, .tick);
    try testing.expectEqual(@as(usize, 1), widget_state.calls);
    try testing.expectEqual(@as(usize, 1), ctx.cmds.items.len);

    const next = ctx.cmds.items[0].tick;
    try testing.expect(next.deadline.nanoseconds > armed.deadline.nanoseconds);

    ticker.arm(next);
    try stub.waitForTicks(1);
    try testing.expect(stub.last.?.widget.eql(armed.widget));
}
