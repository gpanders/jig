const std = @import("std");
const testing = std.testing;

const vaxis = @import("vaxis");
const vxfw = vaxis.vxfw;

const protocol = @import("protocol.zig");
const editors = @import("editor.zig");
const transcripts = @import("transcript.zig");
const View = @import("view/root.zig").View;

pub const Event = union(enum) {
    key_press: vaxis.Key,
    mouse: vaxis.Mouse,
    winsize: vaxis.Winsize,
    paste_start,
    paste_end,
    /// A core event. The TUI frees it.
    core: protocol.core.Event,
    /// The timer of this widget expired.
    tick: vxfw.Widget,
};

/// The one queue the TUI reads: input, core events and timers all arrive here.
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
                if (!self.active) {
                    return false;
                }
                self.active = false;
                try editor.insertPaste(self.text.items);
                self.text.clearRetainingCapacity();
                return true;
            },
            .key_press => |key| {
                if (!self.active) {
                    return false;
                }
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

/// Owns the TUI state: the transcript, the editor, the widgets, the timers and
/// the terminal. A test can use the state without `open`, and then nothing
/// touches the terminal.
pub const Tui = struct {
    io: std.Io,
    gpa: std.mem.Allocator,
    transcript: transcripts.Transcript,
    editor: editors.Editor,
    /// Prompts that wait to run, in queue order.
    queued: std.ArrayList([]const u8) = .empty,
    view: View,
    paste: PasteBuffer,
    timers: Timers,
    ctx: vxfw.EventContext,
    /// True when an event changed what the next frame shows.
    dirty: bool = true,
    /// Terminal columns, from the last resize.
    width: u16 = 0,
    session: ?protocol.core.Session = null,
    /// Where the TUI sends its events. `run` sets it.
    core: protocol.Sink(protocol.ui.Event) = undefined,
    tty_buffer: [4096]u8 = undefined,
    tty: vaxis.Tty = undefined,
    vx: vaxis.Vaxis = undefined,
    /// Its queue is the one queue the TUI reads, also before `open`.
    loop: vaxis.Loop(Event),
    signal_resize: bool = false,

    /// Allocates the TUI with `gpa`. `deinit` frees it.
    pub fn init(gpa: std.mem.Allocator, io: std.Io) !*Tui {
        const self = try gpa.create(Tui);
        self.* = .{
            .io = io,
            .gpa = gpa,
            .transcript = .init(gpa),
            .editor = .init(gpa),
            .view = .init(gpa, io),
            .paste = .init(gpa),
            .timers = .init(gpa, io),
            .ctx = .{
                .io = io,
                .alloc = gpa,
                .phase = .capturing,
                .cmds = .empty,
                .consume_event = false,
                .redraw = false,
                .quit = false,
            },
            .loop = .init(io, undefined, undefined),
        };
        return self;
    }

    /// Frees the TUI, its state and the events nobody read.
    pub fn deinit(self: *Tui) void {
        self.timers.deinit();
        while (self.loop.queue.tryPop() catch null) |event| switch (event) {
            .core => |unread| unread.deinit(self.gpa),
            else => {},
        };
        self.ctx.cmds.deinit(self.gpa);
        self.paste.deinit();
        self.view.deinit();
        self.editor.deinit();
        for (self.queued.items) |prompt| self.gpa.free(prompt);
        self.queued.deinit(self.gpa);
        self.transcript.deinit();
        if (self.session) |session| {
            session.deinit(self.gpa);
        }
        self.gpa.destroy(self);
    }

    /// Takes over the terminal and starts reading input and the timers.
    pub fn open(self: *Tui, env_map: *std.process.Environ.Map) !void {
        self.tty = try vaxis.Tty.init(self.io, &self.tty_buffer);
        errdefer self.tty.deinit();
        self.vx = try vaxis.init(self.io, self.gpa, env_map, .{});
        errdefer self.vx.deinit(self.gpa, self.tty.writer());

        self.loop.tty = &self.tty;
        self.loop.vaxis = &self.vx;
        try self.loop.start();
        errdefer self.loop.stop();

        const writer = self.tty.writer();
        try self.vx.enterAltScreen(writer);
        try self.vx.setMouseMode(writer, true);
        try self.vx.setBracketedPaste(writer, true);
        try self.vx.queryTerminal(writer, .fromSeconds(1));
        // A terminal with in-band resize reports sizes itself; others need SIGWINCH.
        self.signal_resize = !self.vx.state.in_band_resize;
        if (self.signal_resize) {
            try self.loop.installResizeHandler();
        }
        errdefer if (self.signal_resize) {
            self.loop.uninstallResizeHandler();
        };

        try self.timers.start(&self.loop.queue);
    }

    /// Stops the timers and the input and gives the terminal back.
    pub fn close(self: *Tui) void {
        self.timers.stop();
        if (self.signal_resize) {
            self.loop.uninstallResizeHandler();
        }
        self.loop.stop();
        self.vx.deinit(self.gpa, self.tty.writer());
        self.tty.deinit();
    }

    /// Where the core sends its events. Blocks while the queue of unread
    /// events is full. Refuses events after `run` returns.
    pub fn sink(self: *Tui) protocol.Sink(protocol.core.Event) {
        return .{ .ctx = &self.loop.queue, .sendFn = sendCoreEvent };
    }

    fn sendCoreEvent(ctx: *anyopaque, event: protocol.core.Event) bool {
        const queue: *Queue = @ptrCast(@alignCast(ctx));
        queue.push(.{ .core = event }) catch |err| {
            // A provider task that is canceled during the push must still stop.
            if (err == error.Canceled) {
                queue.io.recancel();
            }
            return false;
        };
        return true;
    }

    /// Reads input and core events and draws until the user quits. Sends the
    /// TUI events to `core`. Call it after `open`. When it returns, `sink`
    /// takes no more events.
    pub fn run(self: *Tui, core: protocol.Sink(protocol.ui.Event)) !void {
        self.core = core;
        // A core that waits for room in the queue could not stop otherwise.
        defer self.loop.queue.close(error.Closed);
        while (true) {
            // Apply the queued events, then draw once. The limit keeps a flood of
            // events from delaying the frame forever.
            var next: ?Event = try self.loop.nextEvent();
            var budget: usize = 512;
            while (next) |event| : (next = if (budget == 0) null else try self.loop.tryEvent()) {
                budget -= 1;
                if (!try self.handle(event)) {
                    return;
                }
            }

            // One redraw when the paste ends instead of one per pasted character.
            if (self.paste.active or !self.dirty) {
                continue;
            }

            try self.draw(self.vx.window());
            try self.vx.render(self.tty.writer());
        }
    }

    /// Applies one event. Returns false when the user quits. A resize needs
    /// the terminal from `open`.
    pub fn handle(self: *Tui, event: Event) !bool {
        if (event != .mouse) {
            self.dirty = true;
        }
        // vaxis sends a bracketed paste as paste_start, one key per character and
        // paste_end. Collect it so the paste is one insert and never reaches the
        // key action table, where an Enter inside it would submit the prompt.
        if (try self.paste.handle(event, &self.editor)) {
            return true;
        }
        switch (event) {
            .key_press => |key| {
                const action = Action.forKey(key, .{
                    .working = self.view.working,
                    .has_text = !self.editor.isEmpty(),
                });
                switch (action) {
                    .quit => return false,
                    .interrupt => if (!self.core.send(.interrupt)) {
                        try self.notify(busy);
                    },
                    .clear_prompt => self.editor.clear(),
                    .submit => try self.submit(),
                    .insert_newline => try self.editor.newline(),
                    .toggle_expanded => self.transcript.toggleExpanded(),
                    .page_up => self.view.pageUp(),
                    .page_down => self.view.pageDown(),
                    .none => try self.editor.handleKey(key, self.width),
                }
            },
            .mouse => |mouse| switch (mouse.button) {
                // TODO: make scroll size/rate configurable
                .wheel_up, .wheel_down => |button| {
                    if (button == .wheel_up) {
                        self.view.scrollUp(3);
                    } else {
                        self.view.scrollDown(3);
                    }
                    self.dirty = true;
                },
                else => try self.click(mouse),
            },
            .winsize => |size| {
                try self.vx.resize(self.gpa, self.tty.writer(), size);
                self.width = size.cols;
            },
            .paste_start, .paste_end => {},
            .core => |update| switch (update) {
                // The core reports when it picks work up and when it runs out, so
                // the spinner follows the run and not the submit.
                .agent_start => if (self.view.setWorking(true)) |tick| {
                    try self.timers.arm(tick);
                },
                .agent_end => _ = self.view.setWorking(false),
                .session => |session| {
                    if (self.session) |old| {
                        old.deinit(self.gpa);
                    }
                    self.session = session;
                    self.view.model = session.model;
                    self.view.cwd = session.cwd;
                },
                .prompt_queued => |prompt| self.queued.append(self.gpa, prompt) catch |err| {
                    self.gpa.free(prompt);
                    return err;
                },
                .prompt_refused => |prompt| {
                    defer self.gpa.free(prompt);
                    try self.restore(prompt);
                    try self.notify("too many queued prompts; try again later");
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

    const busy = "the agent is busy; try again";

    /// Sends the prompt in the editor to the core, or keeps it in the editor
    /// and reports why not.
    fn submit(self: *Tui) !void {
        if (self.editor.isEmpty()) {
            return;
        }
        const prompt = try self.editor.expand();
        if (self.core.send(.{ .submit = prompt })) {
            self.editor.clear();
            return;
        }
        self.gpa.free(prompt);
        try self.notify(busy);
    }

    fn notify(self: *Tui, text: []const u8) !void {
        const notice = try self.gpa.dupe(u8, text);
        errdefer self.gpa.free(notice);
        try self.transcript.items.append(self.gpa, .{ .notice = .{ .kind = .err, .text = notice } });
    }

    /// Puts returned prompt text before the editor text, a blank line between
    /// the parts, and leaves out parts that are only whitespace.
    fn restore(self: *Tui, text: []const u8) !void {
        if (std.mem.trim(u8, text, &std.ascii.whitespace).len == 0) {
            return;
        }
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

    /// Hands a click to the widget under the pointer.
    fn click(self: *Tui, mouse: vaxis.Mouse) !void {
        if (mouse.type != .press or mouse.button != .left) {
            return;
        }
        if (mouse.row < 0 or mouse.col < 0) {
            return;
        }
        var hits: std.ArrayList(vxfw.HitResult) = .empty;
        defer hits.deinit(self.gpa);
        try self.view.hitTest(self.gpa, .{ .row = @intCast(mouse.row), .col = @intCast(mouse.col) }, &hits);
        const target = hits.getLastOrNull() orelse return;
        self.ctx.consume_event = false;
        self.ctx.redraw = false;
        self.ctx.phase = .at_target;
        try target.widget.handleEvent(&self.ctx, .{ .mouse = mouse });
        if (self.ctx.redraw) {
            self.dirty = true;
        }
        try self.runCommands();
    }

    pub fn draw(self: *Tui, win: vaxis.Window) !void {
        self.dirty = false;
        self.view.queued = self.queued.items;
        try self.view.render(win, &self.transcript, &self.editor);
    }
};

/// Posts a `.tick` event when the deadline of a widget's timer passes. A
/// widget has at most one timer: arming it again moves the deadline.
const Timers = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    queue: *Queue = undefined,
    armed: std.ArrayList(vxfw.Tick) = .empty,
    mutex: std.Io.Mutex = .init,
    changed: std.Io.Condition = .init,
    task: ?std.Io.Future(std.Io.Cancelable!void) = null,

    fn init(gpa: std.mem.Allocator, io: std.Io) Timers {
        return .{ .gpa = gpa, .io = io };
    }

    fn deinit(self: *Timers) void {
        self.stop();
        self.armed.deinit(self.gpa);
    }

    /// Starts posting ticks to `queue`.
    fn start(self: *Timers, queue: *Queue) !void {
        self.queue = queue;
        self.task = try self.io.concurrent(taskMain, .{self});
    }

    fn stop(self: *Timers) void {
        if (self.task) |*task| {
            task.cancel(self.io) catch {};
        }
        self.task = null;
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
                if (armed.deadline.nanoseconds < self.armed.items[first].deadline.nanoseconds) {
                    first = index;
                }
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
            self.queue.push(.{ .tick = due.widget }) catch |err| if (err == error.Canceled) {
                return error.Canceled;
            };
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
        if (index > 0) {
            try testing.expect(try paste.handle(.{ .key_press = .{ .codepoint = vaxis.Key.enter } }, &editor));
        }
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

const helpers = @import("testing.zig");
const Watchdog = helpers.Watchdog(Queue);

/// Started timers that post into their own queue. Do not move it after `init`.
const TimerTest = struct {
    queue: Queue,
    timers: Timers,
    watchdog: Watchdog,

    fn init(self: *TimerTest) !void {
        self.queue = .init(testing.io);
        self.timers = .init(testing.allocator, testing.io);
        try self.timers.start(&self.queue);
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
const Sent = helpers.EventLog(protocol.ui.Event);

/// A TUI without a terminal. It records the events it sends to the core.
const Harness = struct {
    sent: Sent,
    tui: *Tui,

    fn init(self: *Harness) !void {
        self.sent = .{};
        self.tui = try Tui.init(testing.allocator, testing.io);
        self.tui.core = self.sent.sink();
        self.tui.width = 80;
    }

    fn deinit(self: *Harness) void {
        self.tui.deinit();
        self.sent.deinit();
    }

    fn apply(self: *Harness, event: protocol.core.Event) !void {
        try testing.expect(try self.tui.handle(.{ .core = event }));
    }

    fn key(self: *Harness, codepoint: u21) !void {
        try testing.expect(try self.tui.handle(.{ .key_press = .{ .codepoint = codepoint } }));
    }

    /// Checks the prompts submitted so far.
    fn expectSubmitted(self: *Harness, prompts: []const []const u8) !void {
        self.sent.collect();
        const events = self.sent.events.items;
        try testing.expectEqual(prompts.len, events.len);
        for (prompts, events) |prompt, event| try testing.expectEqualStrings(prompt, event.submit);
    }

    /// Applies queued events up to and including a tick.
    fn applyUntilTick(self: *Harness) !void {
        var watchdog: Watchdog = try .start(&self.tui.loop.queue);
        defer watchdog.stop();
        while (true) {
            const event = try self.tui.loop.queue.pop();
            _ = try self.tui.handle(event);
            if (event == .tick) {
                return;
            }
        }
    }
};

fn dupe(text: []const u8) ![]const u8 {
    return testing.allocator.dupe(u8, text);
}

fn refuse(_: *anyopaque, _: protocol.ui.Event) bool {
    return false;
}

const refusing: protocol.Sink(protocol.ui.Event) = .{ .ctx = undefined, .sendFn = refuse };

test "a tick runs its widget and arms the timer the widget asks for" {
    var harness: Harness = undefined;
    try harness.init();
    defer harness.deinit();
    try harness.tui.timers.start(&harness.tui.loop.queue);

    var widget: RearmingWidget = .{};
    try testing.expect(try harness.tui.handle(.{ .tick = widget.widget() }));
    try testing.expectEqual(@as(usize, 1), widget.calls);
    try harness.applyUntilTick();
    try testing.expectEqual(@as(usize, 2), widget.calls);
}

test "a core send that waits for room fails once the queue closes, and deinit frees every event" {
    var harness: Harness = undefined;
    try harness.init();
    defer harness.deinit();
    const queue = &harness.tui.loop.queue;
    var flood = try testing.io.concurrent(sendUntilRefused, .{harness.tui.sink()});
    defer flood.await(testing.io);
    // What `run` does when it returns.
    defer queue.close(error.Closed);
    const deadline = std.Io.Timestamp.now(testing.io, .awake).addDuration(.fromSeconds(10));
    while (!try queue.isFull()) {
        try testing.expect(deadline.untilNow(testing.io, .awake).nanoseconds < 0);
        try testing.io.sleep(.fromMilliseconds(1), .awake);
    }
}

fn sendUntilRefused(sink: protocol.Sink(protocol.core.Event)) void {
    while (true) {
        const text = dupe("x") catch return;
        if (!sink.send(.{ .text_delta = text })) {
            return testing.allocator.free(text);
        }
    }
}

test "agent_start arms the spinner timer" {
    var harness: Harness = undefined;
    try harness.init();
    defer harness.deinit();
    try harness.tui.timers.start(&harness.tui.loop.queue);

    try harness.apply(.agent_start);
    try harness.applyUntilTick();
    try testing.expect(harness.tui.view.working);
}

test "a prompt submitted during a run waits dim below the transcript and then runs" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    var harness: Harness = undefined;
    try harness.init();
    defer harness.deinit();
    const tui = harness.tui;

    try tui.editor.insert("first");
    try harness.key(vaxis.Key.enter);
    try harness.apply(.{ .prompt_queued = try dupe("first") });
    try harness.apply(.agent_start);
    try harness.apply(.prompt_start);
    try harness.apply(.{ .text_delta = try dupe("one") });
    try tui.editor.insert("second");
    try harness.key(vaxis.Key.enter);
    try harness.apply(.{ .prompt_queued = try dupe("second") });

    try harness.expectSubmitted(&.{ "first", "second" });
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

    try harness.apply(.prompt_start);
    try harness.apply(.{ .text_delta = try dupe("two") });
    try harness.apply(.agent_end);
    try testing.expectEqual(@as(usize, 0), tui.queued.items.len);
    try testing.expectEqualStrings("second", tui.transcript.items.items[2].user);
}

test "a prompt that the core has no room for goes back to the editor with a notice" {
    var harness: Harness = undefined;
    try harness.init();
    defer harness.deinit();
    const tui = harness.tui;

    tui.core = refusing;
    try tui.editor.insert("go");
    try harness.key(vaxis.Key.enter);
    try testing.expectEqualStrings("go", tui.editor.slice());
    try testing.expectEqualStrings("the agent is busy; try again", tui.transcript.items.items[0].notice.text);

    tui.editor.clear();
    try tui.editor.insert("draft");
    try harness.apply(.{ .prompt_refused = try dupe("go") });
    try testing.expectEqualStrings("go\n\ndraft", tui.editor.slice());
    try testing.expectEqualStrings("too many queued prompts; try again later", tui.transcript.items.items[1].notice.text);
    try testing.expectEqual(@as(usize, 0), tui.queued.items.len);
}

test "an interrupt puts the returned prompts before the draft in the editor" {
    var harness: Harness = undefined;
    try harness.init();
    defer harness.deinit();
    const tui = harness.tui;

    try harness.apply(.agent_start);
    for ([_][]const u8{ "second", "  ", "third" }) |prompt| try harness.apply(.{ .prompt_queued = try dupe(prompt) });
    try tui.editor.insert("draft");
    try harness.key(vaxis.Key.escape);
    harness.sent.collect();
    try testing.expectEqual(@as(usize, 1), harness.sent.count(.interrupt));
    try harness.apply(.{ .prompts_returned = .{ .count = 3, .text = try dupe("second\n\nthird") } });

    try testing.expectEqualStrings("second\n\nthird\n\ndraft", tui.editor.slice());
    try testing.expectEqual(@as(usize, 0), tui.queued.items.len);

    tui.core = refusing;
    try harness.key(vaxis.Key.escape);
    try testing.expectEqualStrings("the agent is busy; try again", tui.transcript.items.items[0].notice.text);
}

test "the footer shows the model and the working directory of the session" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    var harness: Harness = undefined;
    try harness.init();
    defer harness.deinit();

    try harness.apply(.{ .session = .{ .model = try dupe("old"), .cwd = try dupe("/old") } });
    try harness.apply(.{ .session = .{ .model = try dupe("fake"), .cwd = try dupe("/tmp") } });

    var screen: Fixture = undefined;
    try screen.init(6, 40);
    defer screen.deinit();
    try harness.tui.draw(screen.win);
    try testing.expectEqualStrings("fake · /tmp", std.mem.trimEnd(u8, try screen.row(5, arena_state.allocator()), " "));
}

test "returned prompts replace a draft that is only whitespace" {
    var harness: Harness = undefined;
    try harness.init();
    defer harness.deinit();
    const tui = harness.tui;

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
    const tui = try Tui.init(testing.allocator, testing.io);
    defer tui.deinit();
    try appendTool(tui);
    var screen: Fixture = undefined;
    try screen.init(12, 40);
    defer screen.deinit();
    try tui.draw(screen.win);

    try testing.expect(try tui.handle(.{ .mouse = .{ .col = 2, .row = 1, .button = .none, .mods = .{}, .type = .motion } }));
    try testing.expect(!tui.dirty);
    try testing.expect(!tui.transcript.items.items[0].tool.open);

    try testing.expect(try tui.handle(.{ .mouse = .{ .col = 2, .row = 1, .button = .left, .mods = .{}, .type = .press } }));
    try testing.expect(tui.dirty);
    try testing.expect(tui.transcript.items.items[0].tool.open);
}

test "the wheel scrolls the transcript" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const tui = try Tui.init(testing.allocator, testing.io);
    defer tui.deinit();
    const lines = "0\n1\n2\n3\n4\n5\n6\n7\n8\n9\n10\n11\n12\n13\n14\n15";
    try tui.transcript.items.append(testing.allocator, .{ .assistant = .fromOwnedSlice(try testing.allocator.dupe(u8, lines)) });
    var screen: Fixture = undefined;
    try screen.init(12, 40);
    defer screen.deinit();
    // The transcript shows eight rows above the prompt.
    try tui.draw(screen.win);
    try testing.expect(std.mem.startsWith(u8, try screen.row(0, arena), "8 "));

    try testing.expect(try tui.handle(.{ .mouse = .{ .col = 2, .row = 1, .button = .wheel_up, .mods = .{}, .type = .press } }));
    try testing.expect(tui.dirty);
    try tui.draw(screen.win);
    try testing.expect(std.mem.startsWith(u8, try screen.row(0, arena), "5 "));

    try testing.expect(try tui.handle(.{ .mouse = .{ .col = 2, .row = 1, .button = .wheel_down, .mods = .{}, .type = .press } }));
    try tui.draw(screen.win);
    try testing.expect(std.mem.startsWith(u8, try screen.row(0, arena), "8 "));
}
