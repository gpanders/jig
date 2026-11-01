//! The terminal UI: vaxis event loop, key handling and the worker that runs the agent.

const std = @import("std");
const vaxis = @import("vaxis");

const agent = @import("agent.zig");
const editors = @import("editor.zig");
const render = @import("render.zig");
const transcripts = @import("transcript.zig");

pub const Event = union(enum) {
    key_press: vaxis.Key,
    mouse: vaxis.Mouse,
    winsize: vaxis.Winsize,
    paste: []const u8,
    agent: agent.Event,
    tick,
};

pub const Action = enum { none, submit, interrupt, quit, scroll_up, scroll_down, page_up, page_down, insert_newline };

/// Key handling for the parts that do not depend on the terminal.
pub fn actionFor(key: vaxis.Key, working: bool) Action {
    if (key.matches('c', .{ .ctrl = true })) return if (working) .interrupt else .quit;
    if (key.matches(vaxis.Key.escape, .{})) return if (working) .interrupt else .none;
    if (key.matches(vaxis.Key.enter, .{ .shift = true }) or key.matches(vaxis.Key.enter, .{ .alt = true })) return .insert_newline;
    if (key.matches(vaxis.Key.enter, .{})) return if (working) .none else .submit;
    if (key.matches(vaxis.Key.page_up, .{})) return .page_up;
    if (key.matches(vaxis.Key.page_down, .{})) return .page_down;
    return .none;
}

pub const Runner = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    model: []const u8,
    streamer: @import("provider.zig").Provider,
    agent: agent.Agent,
    transcript: transcripts.Transcript,
    editor: editors.Editor,
    frame: render.Frame,
    scroll: render.Scroll = .{},
    abort: std.atomic.Value(bool) = .init(false),
    working: bool = false,
    spinner: usize = 0,
    worker: ?std.Thread = null,

    pub fn init(gpa: std.mem.Allocator, io: std.Io, model: []const u8, streamer: @import("provider.zig").Provider, system_prompt: []const u8) Runner {
        return .{
            .gpa = gpa,
            .io = io,
            .model = model,
            .streamer = streamer,
            .agent = agent.Agent.init(gpa, io, streamer, undefined, system_prompt),
            .transcript = transcripts.Transcript.init(gpa),
            .editor = editors.Editor.init(gpa),
            .frame = render.Frame.init(gpa),
        };
    }

    pub fn deinit(self: *Runner) void {
        self.transcript.deinit();
        self.editor.deinit();
        self.frame.deinit();
        self.agent.deinit();
    }
};

const Sink = struct {
    loop: *vaxis.Loop(Event),
    gpa: std.mem.Allocator,

    fn send(ctx: *anyopaque, event: agent.Event) void {
        const self: *Sink = @ptrCast(@alignCast(ctx));
        self.loop.postEvent(.{ .agent = event }) catch self.gpa.free(event);
    }
};

pub fn run(gpa: std.mem.Allocator, io: std.Io, model: []const u8, streamer: @import("provider.zig").Provider, system_prompt: []const u8) !void {
    var tty_buffer: [4096]u8 = undefined;
    var tty = try vaxis.Tty.init(io, &tty_buffer);
    defer tty.deinit();

    var vx = try vaxis.init(io, gpa, init: {
        const map = try gpa.create(std.process.Environ.Map);
        break :init map;
    }, .{});
    defer vx.deinit(gpa, tty.writer());

    var loop: vaxis.Loop(Event) = .init(io, &tty, &vx);
    try loop.start();
    defer loop.stop();

    try vx.enterAltScreen(tty.writer());
    try vx.setMouseMode(tty.writer(), true);
    try vx.queryTerminal(tty.writer(), .fromMilliseconds(200));

    var runner = Runner.init(gpa, io, model, streamer, system_prompt);
    defer runner.deinit();
    runner.agent.abort = &runner.abort;

    var sink: Sink = .{ .loop = &loop, .gpa = gpa };

    while (true) {
        const event = try loop.nextEvent();
        switch (event) {
            .key_press => |key| {
                const action = actionFor(key, runner.working);
                switch (action) {
                    .quit => return,
                    .interrupt => runner.abort.store(true, .release),
                    .submit => {
                        if (runner.editor.isEmpty()) continue;
                        const prompt = try runner.editor.take();
                        defer gpa.free(prompt);
                        runner.transcript.items.append(gpa, .{ .user = try gpa.dupe(u8, prompt) }) catch {};
                        runner.working = true;
                        runner.spinner = 0;
                        runner.abort.store(false, .release);
                        runner.scroll = .{};
                        runner.worker = try std.Thread.spawn(.{}, workerRun, .{ &runner, prompt, &sink });
                    },
                    .insert_newline => try runner.editor.newline(),
                    .scroll_up => runner.scroll.up(3, maxScroll(&runner, &vx)),
                    .scroll_down => runner.scroll.down(3),
                    .page_up => runner.scroll.up(@intCast(vx.window().height), maxScroll(&runner, &vx)),
                    .page_down => runner.scroll.down(@intCast(vx.window().height)),
                    .none => try editKey(&runner.editor, key, vx.window().width),
                }
            },
            .mouse => |mouse| switch (mouse.type) {
                .wheel_up => runner.scroll.up(3, maxScroll(&runner, &vx)),
                .wheel_down => runner.scroll.down(3),
                else => {},
            },
            .winsize => |size| try vx.resize(gpa, tty.writer(), size),
            .paste => |text| {
                defer gpa.free(text);
                try runner.editor.insert(text);
            },
            .agent => |agent_event| {
                const ended = agent_event == .run_end;
                runner.transcript.apply(agent_event);
                if (ended) {
                    runner.working = false;
                    if (runner.worker) |thread| {
                        thread.join();
                        runner.worker = null;
                    }
                }
            },
            .tick => {
                if (runner.working) runner.spinner +%= 1;
            },
        }

        const status: render.Status = .{
            .working = runner.working,
            .spinner_frame = runner.spinner,
            .model = runner.model,
            .cwd = cwd_buffer[0..cwd_len],
        };
        try render.draw(&runner.frame, vx.window(), &runner.transcript, &runner.editor, status, &runner.scroll);
        try vx.render(tty.writer());
    }
}

const cwd_buffer: [std.fs.max_path_bytes]u8 = undefined;
const cwd_len: usize = 0;

fn workerRun(runner: *Runner, prompt: []const u8, sink: *Sink) void {
    runner.agent.run(prompt, .{ .ctx = sink, .send = Sink.send });
}

fn maxScroll(runner: *Runner, vx: *vaxis.Vaxis) usize {
    _ = runner;
    _ = vx;
    return 1000;
}

fn editKey(editor: *editors.Editor, key: vaxis.Key, width: u16) !void {
    if (key.matches(vaxis.Key.backspace, .{})) return editor.backspace();
    if (key.matches(vaxis.Key.delete, .{})) return editor.delete();
    if (key.matches(vaxis.Key.left, .{})) return editor.left();
    if (key.matches(vaxis.Key.right, .{})) return editor.right();
    if (key.matches(vaxis.Key.home, .{})) return editor.home(std.heap.page_allocator, width);
    if (key.matches(vaxis.Key.end, .{})) return editor.endOfLine(std.heap.page_allocator, width);
    if (key.matches(vaxis.Key.up, .{})) return editor.up(std.heap.page_allocator, width);
    if (key.matches(vaxis.Key.down, .{})) return editor.down(std.heap.page_allocator, width);
    if (key.text) |text| try editor.insert(text);
}

const testing = std.testing;

test "the key table maps the interrupt and quit keys" {
    try testing.expectEqual(Action.interrupt, actionFor(.{ .codepoint = 'c', .mods = .{ .ctrl = true } }, true));
    try testing.expectEqual(Action.quit, actionFor(.{ .codepoint = 'c', .mods = .{ .ctrl = true } }, false));
    try testing.expectEqual(Action.interrupt, actionFor(.{ .codepoint = vaxis.Key.escape }, true));
    try testing.expectEqual(Action.none, actionFor(.{ .codepoint = vaxis.Key.escape }, false));
}

test "enter submits only while idle and shift enter inserts a newline" {
    try testing.expectEqual(Action.submit, actionFor(.{ .codepoint = vaxis.Key.enter }, false));
    try testing.expectEqual(Action.none, actionFor(.{ .codepoint = vaxis.Key.enter }, true));
    try testing.expectEqual(Action.insert_newline, actionFor(.{ .codepoint = vaxis.Key.enter, .mods = .{ .shift = true } }, false));
    try testing.expectEqual(Action.page_up, actionFor(.{ .codepoint = vaxis.Key.page_up }, false));
}
