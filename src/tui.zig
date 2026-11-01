const std = @import("std");
const vaxis = @import("vaxis");

const agent = @import("agent.zig");
const editors = @import("editor.zig");
const render = @import("render.zig");
const transcripts = @import("transcript.zig");
const tools = @import("tools.zig");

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
    try vx.queryTerminal(tty.writer(), .fromMilliseconds(200));

    var abort: tools.Abort = .{};
    var transcript = transcripts.Transcript.init(gpa);
    defer transcript.deinit();

    var editor = editors.Editor.init(gpa);
    defer editor.deinit();

    var frame = render.Frame.init(gpa);
    defer frame.deinit();

    var agent_state = agent.Agent.init(gpa, io, provider, &abort, system_prompt);
    defer agent_state.deinit();

    var key_arena_state = std.heap.ArenaAllocator.init(gpa);
    defer key_arena_state.deinit();

    var scroll: render.Scroll = .{};
    var paste = PasteBuffer.init(gpa);
    defer paste.deinit();
    var spinner: usize = 0;
    var working = false;
    var worker: ?std.Thread = null;
    var sink: Sink = .{ .loop = &loop, .gpa = gpa };

    // Every exit path, including an error, stops the worker before the terminal closes.
    defer {
        abort.set(io);
        if (worker) |thread| {
            thread.join();
            worker = null;
        }
    }

    var ticking = std.atomic.Value(bool).init(true);
    var ticker: Ticker = .{ .loop = &loop, .io = io, .running = &ticking };
    const ticker_thread = try std.Thread.spawn(.{}, tickLoop, .{&ticker});
    defer {
        ticking.store(false, .release);
        ticker_thread.join();
    }

    while (true) {
        const event = try loop.nextEvent();
        // vaxis sends a bracketed paste as paste_start, one key per character and
        // paste_end. Collect it so the paste is one insert and never reaches the
        // key action table, where an Enter inside it would submit the prompt.
        if (!try paste.handle(event, &editor)) {
            switch (event) {
                .key_press => |key| {
                    const action = Action.forKey(key, .{
                        .working = working,
                        .has_text = !editor.isEmpty(),
                    });

                    switch (action) {
                        .quit => return,
                        .interrupt => abort.set(io),
                        .clear_prompt => editor.clear(),
                        .submit => {
                            if (!editor.isEmpty()) {
                                const prompt = try editor.expanded(gpa);
                                const display = try editor.take();
                                try transcript.items.append(gpa, .{ .user = display });
                                working = true;
                                spinner = 0;
                                scroll = .{};
                                abort.reset();
                                worker = std.Thread.spawn(.{}, workerRun, .{ &agent_state, &sink, prompt }) catch |err| blk: {
                                    gpa.free(prompt);
                                    working = false;
                                    try transcript.items.append(gpa, .{ .notice = .{ .level = .err, .text = try gpa.dupe(u8, @errorName(err)) } });
                                    break :blk null;
                                };
                            }
                        },
                        .insert_newline => try editor.newline(),
                        .page_up => scroll.up(scroll.viewport),
                        .page_down => scroll.down(scroll.viewport),
                        .none => {
                            _ = key_arena_state.reset(.retain_capacity);
                            try editKey(&editor, key, key_arena_state.allocator(), vx.window().width);
                        },
                    }
                },
                .mouse => |mouse| switch (mouse.button) {
                    .wheel_up => scroll.up(3),
                    .wheel_down => scroll.down(3),
                    else => {},
                },
                .winsize => |size| try vx.resize(gpa, tty.writer(), size),
                .paste => |text| try editor.insertPaste(text),
                .paste_start, .paste_end => {},
                .agent => |agent_event| {
                    if (agent_event == .run_end) {
                        working = false;
                        if (worker) |thread| {
                            thread.join();
                            worker = null;
                        }
                    } else {
                        transcript.apply(agent_event);
                    }
                },
                .tick => {
                    if (working) spinner +%= 1;
                },
            }
        }

        // One redraw when the paste ends instead of one per pasted character.
        if (paste.active) continue;

        const status: render.Status = .{
            .working = working,
            .spinner_frame = spinner,
            .model = model,
            .cwd = cwd,
        };
        try render.draw(&frame, vx.window(), &transcript, &editor, status, &scroll);
        try vx.render(tty.writer());
    }
}

fn workerRun(agent_state: *agent.Agent, sink: *Sink, prompt: []const u8) void {
    defer agent_state.gpa.free(prompt);
    agent_state.run(prompt, .{ .ctx = sink, .send = Sink.send });
}

fn editKey(editor: *editors.Editor, key: vaxis.Key, arena: std.mem.Allocator, width: u16) !void {
    if (key.matches(vaxis.Key.backspace, .{})) return editor.backspace();
    if (key.matches(vaxis.Key.delete, .{})) return editor.delete();
    if (key.matches(vaxis.Key.left, .{})) return editor.left();
    if (key.matches(vaxis.Key.right, .{})) return editor.right();
    if (key.matches(vaxis.Key.home, .{})) return editor.home(arena, width);
    if (key.matches(vaxis.Key.end, .{})) return editor.endOfLine(arena, width);
    if (key.matches(vaxis.Key.up, .{})) return editor.up(arena, width);
    if (key.matches(vaxis.Key.down, .{})) return editor.down(arena, width);
    if (key.text) |text| try editor.insert(text);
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

    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    try testing.expectEqualStrings("a\nb\nc\nd\ne\nf\ng\nh\ni\nj\nk\nl", try editor.expanded(arena_state.allocator()));
}

const Ticker = struct {
    loop: *vaxis.Loop(Event),
    io: std.Io,
    running: *std.atomic.Value(bool),
};

/// Posts a tick every 80 ms so the spinner advances while the agent works.
fn tickLoop(ticker: *Ticker) void {
    while (ticker.running.load(.acquire)) {
        ticker.loop.postEvent(.tick) catch return;
        ticker.io.sleep(.fromMilliseconds(80), .awake) catch {};
    }
}
