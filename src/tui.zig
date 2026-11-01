const std = @import("std");
const vaxis = @import("vaxis");

const agent = @import("agent.zig");
const editors = @import("editor.zig");
const transcripts = @import("transcript.zig");
const tools = @import("tools.zig");
const view = @import("view.zig");

const Provider = @import("provider.zig").Provider;

pub const Event = union(enum) {
    key_press: vaxis.Key,
    mouse: vaxis.Mouse,
    winsize: vaxis.Winsize,
    paste: []const u8,
    paste_start,
    paste_end,
    agent: agent.Event,
    tick,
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
            self.mutex.lockUncancelable(self.io);
            self.stopping = true;
            self.condition.signal(self.io);
            self.mutex.unlock(self.io);
            if (self.thread) |thread| thread.join();
            self.thread = null;
        }

        fn waitForWork(self: *Self) void {
            self.mutex.lockUncancelable(self.io);
            while (true) {
                while (self.prompt == null and !self.stopping) self.condition.waitUncancelable(self.io, &self.mutex);
                const prompt = self.prompt orelse {
                    self.mutex.unlock(self.io);
                    return;
                };
                self.prompt = null;
                self.mutex.unlock(self.io);
                self.run(self.context, prompt);
                self.gpa.free(prompt);
                self.mutex.lockUncancelable(self.io);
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
    var worker: Worker(*RunContext) = .{ .io = io, .gpa = gpa, .context = &run_context, .run = RunContext.run };
    try worker.start();

    // Every exit path, including an error, stops the worker before the terminal closes.
    defer {
        abort.set(io);
        worker.stop();
    }

    var ticker: Ticker(*vaxis.Loop(Event)) = .{ .io = io, .poster = &loop, .post = postTick };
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
                                try transcript.items.append(gpa, .{ .user = try gpa.dupe(u8, prompt) });
                                view_state.setWorking(true);
                                ticker.setWorking(true);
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
                        view_state.setWorking(false);
                        ticker.setWorking(false);
                    } else {
                        transcript.apply(agent_event);
                    }
                },
                .tick => view_state.tick(),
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

/// The agent run that the worker thread performs for one prompt.
const RunContext = struct {
    agent_state: *agent.Agent,
    sink: *Sink,

    fn run(self: *RunContext, prompt: []const u8) void {
        self.agent_state.run(prompt, .{ .ctx = self.sink, .send = Sink.send });
    }
};

fn postTick(loop: *vaxis.Loop(Event)) void {
    loop.postEvent(.tick) catch {};
}

/// Posts a tick every 80 ms while the agent works and waits on a condition
/// while it is idle, so the thread does not wake for nothing.
fn Ticker(comptime Poster: type) type {
    return struct {
        const Self = @This();

        io: std.Io,
        poster: Poster,
        post: *const fn (Poster) void,
        interval: std.Io.Duration = .fromMilliseconds(80),
        mutex: std.Io.Mutex = .init,
        condition: std.Io.Condition = .init,
        working: bool = false,
        stopping: bool = false,
        thread: ?std.Thread = null,

        fn start(self: *Self) !void {
            self.thread = try std.Thread.spawn(.{}, tickLoop, .{self});
        }

        /// Wakes the ticker when a run starts and parks it when a run ends.
        fn setWorking(self: *Self, working: bool) void {
            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);
            self.working = working;
            self.condition.signal(self.io);
        }

        fn stop(self: *Self) void {
            self.mutex.lockUncancelable(self.io);
            self.stopping = true;
            self.condition.signal(self.io);
            self.mutex.unlock(self.io);
            if (self.thread) |thread| thread.join();
            self.thread = null;
        }

        fn tickLoop(self: *Self) void {
            self.mutex.lockUncancelable(self.io);
            while (true) {
                while (!self.working and !self.stopping) self.condition.waitUncancelable(self.io, &self.mutex);
                if (self.stopping) {
                    self.mutex.unlock(self.io);
                    return;
                }
                // Posted under the lock, so no tick arrives after setWorking(false).
                self.post(self.poster);
                self.mutex.unlock(self.io);
                self.io.sleep(self.interval, .awake) catch {};
                self.mutex.lockUncancelable(self.io);
            }
        }
    };
}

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

const testing = std.testing;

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

const StubPoster = struct {
    io: std.Io,
    mutex: std.Io.Mutex = .init,
    condition: std.Io.Condition = .init,
    ticks: usize = 0,

    fn post(self: *StubPoster) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        self.ticks += 1;
        self.condition.broadcast(self.io);
    }

    fn waitForTicks(self: *StubPoster, ticks: usize) !void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        while (self.ticks < ticks) {
            try self.condition.waitTimeout(self.io, &self.mutex, .{ .duration = .{ .raw = std.Io.Duration.fromSeconds(5), .clock = .awake } });
        }
    }

    fn idleFor(self: *StubPoster, duration: std.Io.Duration) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        self.condition.waitTimeout(self.io, &self.mutex, .{ .duration = .{ .raw = duration, .clock = .awake } }) catch {};
    }
};

test "the ticker posts ticks only while the agent works" {
    var stub: StubPoster = .{ .io = testing.io };
    var ticker: Ticker(*StubPoster) = .{
        .io = testing.io,
        .poster = &stub,
        .post = StubPoster.post,
        .interval = .fromMilliseconds(2),
    };
    try ticker.start();
    defer ticker.stop();

    // While idle the thread waits on the condition and posts nothing.
    stub.idleFor(.fromMilliseconds(30));
    try testing.expectEqual(@as(usize, 0), stub.ticks);

    ticker.setWorking(true);
    try stub.waitForTicks(2);

    ticker.setWorking(false);
    const ticks = stub.ticks;
    stub.idleFor(.fromMilliseconds(30));
    try testing.expectEqual(ticks, stub.ticks);
}
