const std = @import("std");
const testing = std.testing;

const vaxis = @import("vaxis");
const vxfw = vaxis.vxfw;

const protocol = @import("../protocol.zig");
const trace = @import("../trace.zig");
const actions = @import("../ui/actions.zig");
const keys = @import("../ui/keys.zig");
const widgets = @import("../ui/widgets.zig");
const content = @import("../ui/content.zig");
const editors = @import("editor.zig");
const transcripts = @import("transcript.zig");
const View = @import("view/root.zig").View;
const transcript_view = @import("view/transcript.zig");
const view_tool = @import("view/tool.zig");
const tui_options = @import("options.zig");
const ProgramStatus = vaxis.Vaxis.ProgramStatus;
const Overlays = @import("view/overlay.zig").Overlays;

pub const Event = union(enum) {
    key_press: vaxis.Key,
    mouse: vaxis.Mouse,
    winsize: vaxis.Winsize,
    paste_start,
    paste_end,
    /// A message from the core. The TUI frees it.
    core: protocol.core.Message,
    /// The core is gone. The text is the last that it wrote about its
    /// problems. The TUI frees it.
    core_ended: []const u8,
    /// The timer of this widget expired.
    tick: vxfw.Widget,
    focus_in,
    focus_out,
};

/// The one queue the TUI reads: input, core messages and timers all arrive here.
pub const Queue = vaxis.Queue(Event, 512);

/// A key binding as the TUI matches it.
const Bound = struct {
    id: u32,
    codepoint: u21,
    mods: vaxis.Key.Modifiers,
    /// Empty for a function of an extension.
    action: []const u8,

    fn of(binding: protocol.core.Binding) ?Bound {
        const key = keys.parse(binding.key) catch return null;
        return .{
            .id = binding.id,
            .codepoint = switch (key.base) {
                .char => |char| char,
                .named => |named| codepointOf(named),
            },
            .mods = .{ .ctrl = key.mods.ctrl, .alt = key.mods.alt, .shift = key.mods.shift, .super = key.mods.super },
            .action = binding.action,
        };
    }

    fn codepointOf(named: keys.Named) u21 {
        const Key = vaxis.Key;
        return switch (named) {
            .esc => Key.escape,
            .enter => Key.enter,
            .tab => Key.tab,
            .space => Key.space,
            .backspace => Key.backspace,
            .delete => Key.delete,
            .insert => Key.insert,
            .left => Key.left,
            .right => Key.right,
            .up => Key.up,
            .down => Key.down,
            .home => Key.home,
            .end => Key.end,
            .pageup => Key.page_up,
            .pagedown => Key.page_down,
            inline .f1, .f2, .f3, .f4, .f5, .f6, .f7, .f8, .f9, .f10, .f11, .f12 => |f| @field(Key, @tagName(f)),
        };
    }
};

/// The actions that the TUI runs itself, with their default keys, oldest
/// first so that a newer one is tried first.
const own_actions = [_]actions.UiAction{
    .{ .name = "quit", .keys = &.{"ctrl+c"} },
    .{ .name = "clear_prompt", .keys = &.{"ctrl+c"} },
    .{ .name = "submit", .keys = &.{"enter"} },
    .{ .name = "newline", .keys = &.{ "shift+enter", "alt+enter" } },
    .{ .name = "page_up", .keys = &.{"pageup"} },
    .{ .name = "page_down", .keys = &.{"pagedown"} },
    .{ .name = "toggle_expanded", .keys = &.{"ctrl+o"} },
    .{ .name = "toggle_thinking", .keys = &.{"shift+tab"} },
    .{ .name = "cycle_level", .keys = &.{"ctrl+t"} },
    .{ .name = "cycle_model", .keys = &.{"ctrl+p"} },
    .{ .name = "pick_model", .keys = &.{"ctrl+l"} },
    .{ .name = "restart", .keys = &.{"ctrl+shift+r"} },
    .{ .name = "suspend", .keys = &.{"ctrl+z"} },
};

/// The name of an action of the TUI that `action` names, as `tui:name`.
fn ownAction(action: []const u8) ?[]const u8 {
    const prefix = tui_options.name ++ ":";
    return if (std.mem.startsWith(u8, action, prefix)) action[prefix.len..] else null;
}

/// What an action of the UI did with its key.
const KeyResult = enum {
    /// The action cannot run now, so an older binding of the key gets it.
    passed,
    handled,
    quit,
    @"suspend",
};

/// Collects the per-character key events that vaxis delivers between paste_start
/// and paste_end, so that a bracketed paste becomes one insert.
const PasteBuffer = struct {
    gpa: std.mem.Allocator,
    text: std.ArrayList(u8) = .empty,
    active: bool = false,
    newlines: usize = 0,
    tabs: usize = 0,
    /// How much of `end_marker` arrived as keys. vaxis reads an ESC at the end
    /// of a read as the escape key, and the rest of the marker as text.
    end: usize = 0,
    /// The overlay widget that had the focus when the paste started, or null
    /// for the prompt. A paste whose target lost the focus is dropped.
    target: ?Overlays.Focus = null,
    /// Text after the end marker in the same key, which is input again.
    rest: ?[]const u8 = null,

    const end_marker = "\x1b[201~";

    fn init(gpa: std.mem.Allocator) PasteBuffer {
        return .{ .gpa = gpa };
    }

    fn deinit(self: *PasteBuffer) void {
        self.text.deinit(self.gpa);
    }

    /// Handles paste events. Returns true when the event belongs to a paste and
    /// the caller must not run the key action table. A finished paste goes to
    /// the overlay on top, or to `editor` when no overlay is open.
    fn handle(self: *PasteBuffer, event: Event, editor: *editors.Editor, overlays: *Overlays) !bool {
        switch (event) {
            .paste_start => {
                self.reset();
                self.active = true;
                self.target = overlays.focused();
                return true;
            },
            .paste_end => {
                if (!self.active) {
                    return false;
                }
                try self.finish(editor, overlays);
                return true;
            },
            .key_press => |key| {
                if (!self.active) {
                    return false;
                }
                if (key.matches(vaxis.Key.escape, .{})) {
                    self.end = 1;
                    return true;
                }
                const next = self.end;
                self.end = 0;
                if (key.text) |text| {
                    if (next > 0 and text.len > 0 and text[0] == end_marker[next]) {
                        if (next + 1 == end_marker.len) {
                            self.text.shrinkRetainingCapacity(self.text.items.len - (next - 1));
                            try self.finish(editor, overlays);
                            if (text.len > 1) self.rest = text[1..];
                            return true;
                        }
                        if (text.len == 1) self.end = next + 1;
                    }
                    try self.text.appendSlice(self.gpa, text);
                } else if (key.matches(vaxis.Key.enter, .{}) or key.matches('j', .{ .ctrl = true })) {
                    try self.text.append(self.gpa, '\n');
                    self.newlines += 1;
                } else if (key.matches(vaxis.Key.tab, .{})) {
                    try self.text.append(self.gpa, '\t');
                    self.tabs += 1;
                }
                return true;
            },
            else => return false,
        }
    }

    fn finish(self: *PasteBuffer, editor: *editors.Editor, overlays: *Overlays) !void {
        defer self.reset();
        if (self.target) |to| return overlays.paste(to, self.text.items);
        if (overlays.isEmpty()) try editor.insertPaste(self.text.items);
    }

    fn reset(self: *PasteBuffer) void {
        var text = self.text;
        text.clearRetainingCapacity();
        self.* = .{ .gpa = self.gpa, .text = text };
    }

    /// Shows `editor` in `preview` with the open paste inserted as it would
    /// be when the paste ends.
    fn show(self: *const PasteBuffer, editor: *const editors.Editor, preview: *editors.Editor) !void {
        preview.text.clearRetainingCapacity();
        try preview.text.appendSlice(preview.gpa, editor.text.items);
        preview.cursor = editor.cursor;
        preview.scroll = editor.scroll;
        const text = self.text.items[0 .. self.text.items.len - (self.end -| 1)];
        const lines = self.newlines + @intFromBool(!std.mem.endsWith(u8, text, "\n"));
        const label = try editor.pasteLabel(preview.gpa, text.len + 3 * self.tabs, lines) orelse return preview.insertPaste(text);
        defer preview.gpa.free(label);
        try preview.insert(label);
    }
};

/// The key that types `text`, a grapheme.
fn keyOf(text: []const u8) vaxis.Key {
    const len = std.unicode.utf8ByteSequenceLength(text[0]) catch 1;
    const codepoint = if (len == text.len) std.unicode.utf8Decode(text) catch std.unicode.replacement_character else vaxis.Key.multicodepoint;
    return .{ .codepoint = codepoint, .text = text };
}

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
    /// The editor with the open paste in it, for the frames until it ends.
    preview: editors.Editor,
    timers: Timers,
    ctx: vxfw.EventContext,
    /// Whether `open` took over the terminal.
    opened: bool = false,
    /// Whether the terminal has the focus. One that does not report focus
    /// counts as having it.
    focused: bool = true,
    /// A run ended while the terminal did not have the focus, and the user
    /// did not look since.
    unseen: bool = false,
    /// The first line of the error that ended the last run.
    failure: ?[]u8 = null,
    /// What the core does now.
    activity: ?protocol.core.Activity = null,
    /// The last report to the terminal, and the buffer of its message.
    reported: ?ProgramStatus = null,
    reported_msg: [256]u8 = undefined,
    /// The shape of the mouse pointer, which the next frame sends.
    mouse_shape: vaxis.Mouse.Shape = .default,
    /// The shape that the widgets under the pointer ask for while an event routes.
    next_shape: vaxis.Mouse.Shape = .default,
    /// What a turn of the wheel scrolls, until its events stop for a moment.
    wheel: ?Wheel = null,
    /// True when an event changed what the next frame shows.
    dirty: bool = true,
    /// True between the start and the end of a replay, which draws no frames.
    replaying: bool = false,
    /// Terminal columns, from the last resize.
    width: u16 = 0,
    session: ?protocol.core.Session = null,
    /// Holds the look that the options of the session give.
    look_arena: std.heap.ArenaAllocator,
    /// The footer as the core set it last. The view draws its rows.
    footer: ?protocol.core.Widget = null,
    /// The borders of the editor as the core set them last.
    editor_borders: ?protocol.core.Widget = null,
    /// The overlays that the core opened.
    overlays: Overlays,
    /// Where the TUI sends its requests. `attach` sets it.
    core: protocol.Sink(protocol.ui.Request) = undefined,
    attached: bool = false,
    /// Whether the core of the last `attach` answered it.
    core_answered: bool = false,
    /// The id of the `restart` that the core did not answer yet.
    restart_id: ?protocol.RequestId = null,
    /// The next attach asks for a replay, because the core ended.
    rebuild: bool = false,
    /// Why the last core ended, shown again after the replay of the next core.
    ended_notice: ?[]const u8 = null,
    /// What the owner of the core reported when the last core ended.
    end_reason: ?[]const u8 = null,
    /// The key bindings that the core sent last, oldest first.
    bindings: std.ArrayList(Bound) = .empty,
    /// Owns the strings of `bindings`.
    bindings_message: ?protocol.core.Message = null,
    /// The actions of the core that can run now, as the core sent them last.
    available: ?protocol.core.Message = null,
    /// Why `handle` last returned false.
    outcome: Outcome = .quit,
    next_id: protocol.RequestId = 0,
    /// Requests without a response, in the order the core answers them.
    pending: std.ArrayList(Pending),
    pending_buffer: [protocol.inbox_capacity]Pending = undefined,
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
            .look_arena = .init(gpa),
            .overlays = .init(gpa),
            .paste = .init(gpa),
            .preview = .init(gpa),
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
            .pending = .initBuffer(&self.pending_buffer),
        };
        return self;
    }

    pub const Outcome = enum {
        /// The user quit.
        quit,
        /// The core restarts on the same connection, so the TUI starts again
        /// too and attaches to it.
        restart,
        /// The core ended after it attached. A new core can take its place.
        core_ended,
        /// The core ended before it answered the attach.
        core_failed,
    };

    const Pending = struct {
        id: protocol.RequestId,
        /// The text of a submit, kept until the core answers.
        prompt: ?[]const u8 = null,
    };

    /// Frees the TUI, its state and the events nobody read.
    pub fn deinit(self: *Tui) void {
        self.timers.deinit();
        while (self.loop.queue.tryPop() catch null) |event| switch (event) {
            .core => |unread| unread.deinit(self.gpa),
            .core_ended => |output| self.gpa.free(output),
            else => {},
        };
        self.ctx.cmds.deinit(self.gpa);
        if (self.failure) |text| self.gpa.free(text);
        if (self.activity) |activity| self.gpa.free(activity.text);
        self.paste.deinit();
        self.preview.deinit();
        self.view.deinit();
        self.look_arena.deinit();
        self.editor.deinit();
        for (self.queued.items) |prompt| self.gpa.free(prompt);
        self.queued.deinit(self.gpa);
        self.clearPending();
        if (self.ended_notice) |text| self.gpa.free(text);
        if (self.end_reason) |text| self.gpa.free(text);
        self.transcript.deinit();
        if (self.session) |session| {
            session.deinit(self.gpa);
        }
        if (self.footer) |footer| footer.deinit(self.gpa);
        if (self.editor_borders) |borders| borders.deinit(self.gpa);
        self.overlays.deinit();
        if (self.bindings_message) |message| message.deinit(self.gpa);
        if (self.available) |message| message.deinit(self.gpa);
        self.bindings.deinit(self.gpa);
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
        self.opened = true;
        errdefer self.opened = false;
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

    /// Gives the terminal back and stops jig until the shell continues it,
    /// then takes the terminal again and draws all of it.
    fn suspendProcess(self: *Tui) !void {
        if (vaxis.Tty != vaxis.tty.PosixTty or !self.opened) {
            return;
        }
        const writer = self.tty.writer();
        self.vx.clearProgramStatus(writer, null) catch {};
        self.reported = null;
        try self.vx.resetState(writer);
        try std.posix.tcsetattr(self.tty.fd.handle, .FLUSH, self.tty.termios);
        std.posix.raise(.TSTP) catch {};

        self.tty.termios = try vaxis.Tty.makeRaw(self.tty.fd.handle);
        try self.vx.enterAltScreen(writer);
        try self.vx.setMouseMode(writer, true);
        try self.vx.setBracketedPaste(writer, true);
        try self.vx.queryTerminal(writer, .fromSeconds(1));
        // The shell, not jig, got the signals of a resize while jig was stopped.
        try self.resize(try self.tty.getWinsize());
        self.vx.queueRefresh();
        self.dirty = true;
    }

    fn resize(self: *Tui, size: vaxis.Winsize) !void {
        try self.vx.resize(self.gpa, self.tty.writer(), size);
        self.width = size.cols;
    }

    /// Stops the timers and the input and gives the terminal back.
    pub fn close(self: *Tui) void {
        if (!self.opened) return;
        self.opened = false;
        self.vx.clearProgramStatus(self.tty.writer(), null) catch {};
        self.timers.stop();
        if (self.signal_resize) {
            self.loop.uninstallResizeHandler();
        }
        self.loop.stop();
        self.vx.deinit(self.gpa, self.tty.writer());
        self.tty.deinit();
    }

    /// Where the core sends its messages. Blocks while the queue of unread
    /// events is full. Refuses messages after `run` returns.
    pub fn sink(self: *Tui) protocol.Sink(protocol.core.Message) {
        return .{ .ctx = &self.loop.queue, .sendFn = sendCoreMessage };
    }

    fn sendCoreMessage(ctx: *anyopaque, message: protocol.core.Message) bool {
        const queue: *Queue = @ptrCast(@alignCast(ctx));
        queue.push(.{ .core = message }) catch |err| {
            // A provider task that is canceled during the push must still stop.
            if (err == error.Canceled) {
                queue.io.recancel();
            }
            return false;
        };
        return true;
    }

    /// Where the owner of the core's process reports that the core is gone,
    /// with the last text that the core wrote about its problems. It must be
    /// the last that arrives from that core.
    pub fn endSink(self: *Tui) protocol.Sink([]const u8) {
        return .{ .ctx = &self.loop.queue, .sendFn = sendCoreEnded };
    }

    fn sendCoreEnded(ctx: *anyopaque, output: []const u8) bool {
        const queue: *Queue = @ptrCast(@alignCast(ctx));
        queue.push(.{ .core_ended = output }) catch |err| {
            if (err == error.Canceled) {
                queue.io.recancel();
            }
            return false;
        };
        return true;
    }

    /// Attaches to `core`, then reads input and core messages and draws until
    /// the user quits or the core ends. Call it after `open`. After `quit` it
    /// has stopped the session and `sink` takes no more messages. After `core_ended`,
    /// call it again with a new core. After `restart`, close the TUI and re-exec
    /// to attach to the restarting core on the same connection.
    pub fn run(self: *Tui, core: protocol.Sink(protocol.ui.Request)) !Outcome {
        // A core that waits for room in the queue could not stop otherwise.
        errdefer self.loop.queue.close(error.Closed);
        try self.attach(core);
        errdefer self.detach();
        while (true) {
            // Apply the queued events, then draw once. The limit keeps a flood of
            // events from delaying the frame forever.
            var next: ?Event = try self.loop.nextEvent();
            {
                const events = trace.begin("tui.events");
                defer events.end();
                var budget: usize = 512;
                while (next) |event| : (next = if (budget == 0) null else try self.loop.tryEvent()) {
                    budget -= 1;
                    const span = trace.begin("tui.event");
                    defer span.end();
                    if (!try self.handle(event)) {
                        if (self.outcome == .quit) {
                            self.leave(.stop);
                            self.loop.queue.close(error.Closed);
                        }
                        return self.outcome;
                    }
                }
            }

            if (!self.replaying) try self.reportStatus();
            if (!self.wantsFrame()) {
                continue;
            }

            const frame = trace.begin("tui.frame");
            defer frame.end();
            {
                const span = trace.begin("tui.draw");
                defer span.end();
                try self.draw(self.vx.window());
            }
            self.vx.setMouseShape(self.mouse_shape);
            const span = trace.begin("tui.render");
            defer span.end();
            try self.vx.render(self.tty.writer());
        }
    }

    /// What jig does now, for the terminal.
    pub fn programStatus(self: *const Tui) ProgramStatus {
        if (self.view.working) {
            // A dialog during a run is a question from the agent or a hook.
            if (!self.overlays.isEmpty()) return .{ .state = .blocked, .kind = .question, .app = app_name };
            return self.working();
        }
        if (self.failure) |text| return .{ .state = .@"error", .msg = text, .app = app_name };
        if (self.unseen) return .{ .state = .done, .app = app_name };
        if (self.activity != null) return self.working();
        return .{ .state = .idle, .app = app_name };
    }

    fn working(self: *const Tui) ProgramStatus {
        const activity = self.activity orelse return .{ .state = .working, .app = app_name };
        return .{ .state = .working, .msg = activity.text, .progress = activity.progress, .app = app_name };
    }

    /// Takes ownership of `activity`.
    fn setActivity(self: *Tui, activity: ?protocol.core.Activity) void {
        if (self.activity) |old| self.gpa.free(old.text);
        self.activity = activity;
    }

    const app_name = "jig";

    /// Tells the terminal what jig does, when that changed.
    fn reportStatus(self: *Tui) !void {
        const report = self.nextStatus() orelse return;
        try self.vx.reportProgramStatus(self.tty.writer(), report);
    }

    /// The status to tell the terminal, or null when it has not changed.
    fn nextStatus(self: *Tui) ?ProgramStatus {
        var report = self.programStatus();
        if (report.msg) |msg| if (msg.len > self.reported_msg.len) {
            var cut = self.reported_msg.len;
            while (cut > 0 and msg[cut] & 0xc0 == 0x80) cut -= 1;
            report.msg = msg[0..cut];
        };
        if (self.reported) |last| if (sameStatus(last, report)) return null;
        if (report.msg) |msg| {
            @memcpy(self.reported_msg[0..msg.len], msg);
            report.msg = self.reported_msg[0..msg.len];
        }
        self.reported = report;
        return report;
    }

    fn sameStatus(a: ProgramStatus, b: ProgramStatus) bool {
        return a.state == b.state and a.kind == b.kind and a.progress == b.progress and
            std.mem.eql(u8, a.msg orelse "", b.msg orelse "");
    }

    /// Whether the next frame shows something new. A replay shows only its end.
    pub fn wantsFrame(self: *const Tui) bool {
        return self.dirty and !self.replaying;
    }

    /// Applies one event. Returns false when the user quits or the core ended;
    /// `outcome` tells which. A resize needs the terminal from `open`.
    pub fn handle(self: *Tui, incoming: Event) !bool {
        var event = incoming;
        // vaxis sends a bracketed paste as paste_start, one key per character and
        // paste_end. Collect it so the paste is one insert and never reaches the
        // key action table, where an Enter inside it would submit the prompt.
        if (try self.paste.handle(event, &self.editor, &self.overlays)) {
            if (!self.paste.active or self.showsPaste()) self.dirty = true;
            const rest = self.paste.rest orelse return true;
            self.paste.rest = null;
            event = .{ .key_press = keyOf(rest) };
        }
        if (event != .mouse and event != .focus_in and event != .focus_out) {
            self.dirty = true;
        }
        switch (event) {
            .focus_in => {
                self.focused = true;
                self.unseen = false;
            },
            .focus_out => self.focused = false,
            .key_press => |key| {
                self.unseen = false;
                self.view.unselect();
                switch (try self.pressKey(key)) {
                    .quit => {
                        self.outcome = .quit;
                        return false;
                    },
                    .@"suspend" => try self.suspendProcess(),
                    .passed, .handled => {},
                }
            },
            .mouse => |mouse| switch (mouse.button) {
                // TODO: make scroll size/rate configurable
                // An overlay has no use for the wheel, and the transcript is hidden under it.
                .wheel_up, .wheel_down => |button| if (self.overlays.isEmpty()) {
                    const now = std.Io.Clock.awake.now(self.io).toMilliseconds();
                    const going = if (self.wheel) |wheel| now - wheel.at_ms <= Wheel.gap_ms else false;
                    const call = if (going) self.wheel.?.call else try self.wheelCall(mouse, null);
                    if (call) |index| {
                        if (going) _ = try self.wheelCall(mouse, index);
                    } else if (button == .wheel_up) {
                        self.view.scrollUp(3);
                    } else {
                        self.view.scrollDown(3);
                    }
                    self.wheel = .{ .call = call, .at_ms = now };
                    self.dirty = true;
                },
                else => try self.route(mouse),
            },
            .winsize => |size| try self.resize(size),
            .paste_start, .paste_end => {},
            .core => |update| {
                const tag = std.meta.activeTag(update);
                switch (update) {
                    .response => |response| if (try self.receive(response)) {
                        // The core that restarts detached this TUI.
                        self.attached = false;
                        self.outcome = .restart;
                        return false;
                    },
                    // The core reports when it picks work up and when it runs out, so
                    // the spinner follows the run and not the submit.
                    .agent_start => {
                        self.transcript.apply(update);
                        self.view.working = true;
                        self.unseen = false;
                        if (self.failure) |text| self.gpa.free(text);
                        self.failure = null;
                    },
                    .agent_end => {
                        self.transcript.apply(update);
                        self.view.working = false;
                        self.unseen = !self.focused and self.failure == null;
                    },
                    .prompt_start => {
                        const prompt = self.queued.orderedRemove(0);
                        self.transcript.release();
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
                    .replay_start => {
                        self.replaying = true;
                        // The memo and the last frame point into the items.
                        self.view.last = null;
                        self.view.memo.deinit();
                        self.view.memo = .init(self.view.memo.gpa);
                        self.transcript.clear();
                        for (self.queued.items) |prompt| self.gpa.free(prompt);
                        self.queued.clearRetainingCapacity();
                        self.view.working = false;
                    },
                    .replay_end => {
                        self.replaying = false;
                        if (self.ended_notice) |text| {
                            self.ended_notice = null;
                            self.transcript.items.append(self.gpa, .{ .notice = .{ .kind = .err, .text = text } }) catch |err| {
                                self.gpa.free(text);
                                return err;
                            };
                            try self.note(.info, "the conversation above is what the session file recorded");
                        }
                        self.view.toBottom();
                    },
                    .queued_prompt => |prompt| self.queued.append(self.gpa, prompt) catch |err| {
                        self.gpa.free(prompt);
                        return err;
                    },
                    .user_message => |prompt| {
                        self.transcript.release();
                        self.transcript.items.append(self.gpa, .{ .user = prompt }) catch |err| {
                            self.gpa.free(prompt);
                            return err;
                        };
                    },
                    // The footer tells what the session used.
                    .usage => update.deinit(self.gpa),
                    .widget => |widget| try self.setWidget(widget),
                    .activity => |activity| self.setActivity(activity),
                    .overlay_open => try self.overlays.show(update),
                    .overlay_update => try self.overlays.update(update),
                    .overlay_close => |id| self.overlays.close(id),
                    .bindings => |list| try self.setBindings(update, list),
                    .actions => {
                        if (self.available) |old| old.deinit(self.gpa);
                        self.available = update;
                    },
                    .selection => |selection| try self.select(selection),
                    .models => |list| if (self.session) |*session| {
                        (protocol.core.Message{ .models = session.models }).deinit(self.gpa);
                        session.models = list;
                    } else update.deinit(self.gpa),
                    .notice => |notice| {
                        if (notice.kind == .err and self.view.working and self.failure == null) {
                            self.failure = try self.gpa.dupe(u8, notice.text[0 .. std.mem.indexOfScalar(u8, notice.text, '\n') orelse notice.text.len]);
                        }
                        self.transcript.apply(update);
                    },
                    .text_delta,
                    .thinking_delta,
                    .tool_call,
                    .tool_start,
                    .tool_output,
                    .tool_result,
                    .event,
                    => self.transcript.apply(update),
                }
                switch (tag) {
                    .tool_call, .tool_result, .agent_start, .agent_end, .replay_end, .widget => try self.animate(),
                    else => {},
                }
            },
            .core_ended => |output| {
                self.replaying = false;
                if (self.end_reason) |old| self.gpa.free(old);
                self.end_reason = output;
                self.outcome = if (self.core_answered) .core_ended else .core_failed;
                try self.coreEnded(output);
                return false;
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

    /// Whether the core restarts.
    fn receive(self: *Tui, response: protocol.core.Response) !bool {
        const index = for (self.pending.items, 0..) |sent, at| {
            if (sent.id == response.id) break at;
        } else {
            response.deinit(self.gpa);
            return false;
        };
        const sent = self.pending.orderedRemove(index);
        if (self.restart_id == sent.id) self.restart_id = null;
        switch (response.outcome) {
            .err => |err| {
                defer self.gpa.free(err.message);
                // A prompt that the core did not take goes back to the editor.
                if (sent.prompt) |prompt| {
                    defer self.gpa.free(prompt);
                    try self.restore(prompt);
                }
                switch (err.code) {
                    .already_attached => return error.AlreadyAttached,
                    .incompatible => return error.IncompatibleCore,
                    .refused => try self.notify("too many queued prompts; try again later"),
                    .no_model => try self.notify("no model can be used yet"),
                    .busy => try self.notify(busy),
                    // The core sent a notice with the reason.
                    .restart_failed => {},
                    .unreadable => try self.notify("the core sent an answer that this UI cannot read"),
                    .not_primary => try self.notify("only the primary UI of the session can do that"),
                    // The action or the overlay ended before the key reached the core.
                    .unknown_action, .unknown_model, .unsupported, .detached, .not_attached => {},
                }
            },
            .result => |result| switch (result) {
                .attach => |session| {
                    self.core_answered = true;
                    if (self.session) |old| {
                        old.deinit(self.gpa);
                    }
                    self.session = session;
                    try self.useOptions(session.options);
                },
                .submit => self.queued.append(self.gpa, sent.prompt.?) catch |err| {
                    self.gpa.free(sent.prompt.?);
                    return err;
                },
                .sandbox_run => |checked| checked.deinit(self.gpa),
                .restart => return true,
                .detach, .interrupt, .set_model, .set_thinking, .press, .overlay_event, .pick_model, .stop => {},
            },
        }
        return false;
    }

    /// Asks `core` to send its messages to `sink()`.
    pub fn attach(self: *Tui, core: protocol.Sink(protocol.ui.Request)) !void {
        self.core = core;
        self.core_answered = false;
        // A TUI that shows nothing yet, or what the core that ended showed,
        // asks for the conversation of the session.
        const name = try self.gpa.dupe(u8, tui_options.name);
        const options = std.json.Stringify.valueAlloc(self.gpa, tui_options.Options{}, .{}) catch |err| {
            self.gpa.free(name);
            return err;
        };
        const own = actions.dupeUiActions(self.gpa, &own_actions) catch |err| {
            self.gpa.free(name);
            self.gpa.free(options);
            return err;
        };
        const method: protocol.ui.Request.Method = .{ .attach = .{
            .replay = self.session == null or self.rebuild,
            .name = name,
            .options = options,
            .actions = own,
        } };
        if (!self.request(method, null)) {
            (protocol.ui.Request{ .id = 0, .from = self.sink(), .method = method }).deinit(self.gpa);
            return error.CoreStopped;
        }
        self.rebuild = false;
        self.attached = true;
    }

    /// Forgets the core. Puts the prompts that did not run back in the
    /// editor, oldest first, and tells the user what the core last wrote.
    fn coreEnded(self: *Tui, output: []const u8) !void {
        self.attached = false;
        self.overlays.clear();
        self.view.working = false;
        self.setActivity(null);
        _ = self.view.animate(null);

        var waiting: std.ArrayList(u8) = .empty;
        defer waiting.deinit(self.gpa);
        for (self.queued.items) |prompt| {
            try waiting.print(self.gpa, "{s}{s}", .{ if (waiting.items.len == 0) "" else "\n\n", prompt });
        }
        for (self.queued.items) |prompt| self.gpa.free(prompt);
        self.queued.clearRetainingCapacity();
        try self.takePending(&waiting);
        try self.restore(waiting.items);

        const shown = std.mem.trim(u8, output, &std.ascii.whitespace);
        const text = if (shown.len == 0)
            try self.gpa.dupe(u8, "the core stopped")
        else
            try std.fmt.allocPrint(self.gpa, "the core stopped: {s}", .{shown});
        errdefer self.gpa.free(text);
        const copy = try self.gpa.dupe(u8, text);
        errdefer self.gpa.free(copy);
        try self.transcript.items.append(self.gpa, .{ .notice = .{ .kind = .err, .text = text } });
        if (self.ended_notice) |old| self.gpa.free(old);
        self.ended_notice = copy;
        self.rebuild = true;
    }

    /// Adds the prompts of the requests without a response to `waiting`,
    /// oldest first, and forgets the requests.
    fn takePending(self: *Tui, waiting: *std.ArrayList(u8)) !void {
        for (self.pending.items) |sent| if (sent.prompt) |prompt| {
            try waiting.print(self.gpa, "{s}{s}", .{ if (waiting.items.len == 0) "" else "\n\n", prompt });
        };
        self.clearPending();
    }

    /// Detaches from the core and frees the core messages that arrive until
    /// the core answers. Other events in the queue are dropped too.
    pub fn detach(self: *Tui) void {
        self.leave(.detach);
    }

    fn leave(self: *Tui, method: protocol.ui.Request.Method) void {
        if (!self.attached) {
            return;
        }
        self.attached = false;
        // What the core shows may change before the next attach.
        self.rebuild = true;
        self.overlays.clear();
        defer self.clearPending();
        const id = self.next_id;
        if (!self.request(method, null)) {
            return;
        }
        while (self.loop.queue.pop()) |event| switch (event) {
            .core => |message| {
                defer message.deinit(self.gpa);
                switch (message) {
                    .response => |response| if (response.id == id) return,
                    // An interrupt just before the detach returned these, and the core forgot them.
                    .prompts_returned => |returned| self.restore(returned.text) catch {},
                    else => {},
                }
            },
            .core_ended => |output| {
                self.gpa.free(output);
                return;
            },
            else => {},
        } else |_| {}
    }

    /// Forgets the requests without a response. A detached core does not answer them.
    fn clearPending(self: *Tui) void {
        self.restart_id = null;
        for (self.pending.items) |sent| {
            if (sent.prompt) |prompt| {
                self.gpa.free(prompt);
            }
        }
        self.pending.clearRetainingCapacity();
    }

    /// Whether a request can go to the core now. It keeps a slot free for
    /// `detach`. A core that restarts reads nothing until it answers, so a
    /// later request could reach the next core.
    fn canRequest(self: *const Tui) bool {
        return self.restart_id == null and self.pending.items.len < protocol.inbox_capacity - 1;
    }

    /// Sends a request and keeps it, with the text of a submit, until the
    /// response. Returns false when the core refused it.
    fn request(self: *Tui, method: protocol.ui.Request.Method, prompt: ?[]const u8) bool {
        if (!self.core.send(.{ .id = self.next_id, .from = self.sink(), .method = method })) {
            return false;
        }
        self.pending.appendAssumeCapacity(.{ .id = self.next_id, .prompt = prompt });
        self.next_id +%= 1;
        return true;
    }

    fn runCommands(self: *Tui) !void {
        defer self.ctx.cmds.clearRetainingCapacity();
        for (self.ctx.cmds.items) |command| switch (command) {
            .tick => |next| try self.timers.arm(next),
            .set_mouse_shape => |shape| self.next_shape = shape,
            .copy_to_clipboard => |text| if (self.opened) try self.vx.copyToSystemClipboard(self.tty.writer(), text, self.gpa),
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
        if (!self.canRequest()) {
            return self.notify(busy);
        }
        const prompt = try self.editor.expand();
        const copy = self.gpa.dupe(u8, prompt) catch |err| {
            self.gpa.free(prompt);
            return err;
        };
        if (self.request(.{ .submit = copy }, prompt)) {
            self.editor.clear();
            return;
        }
        self.gpa.free(copy);
        self.gpa.free(prompt);
        try self.notify(busy);
    }

    /// Shows the new content of a widget, and takes ownership of it.
    fn setWidget(self: *Tui, widget: protocol.core.Widget) !void {
        const kept = if (std.mem.eql(u8, widget.name, widgets.footer))
            &self.footer
        else if (std.mem.eql(u8, widget.name, widgets.editor))
            &self.editor_borders
        else
            return widget.deinit(self.gpa);
        if (kept.*) |old| old.deinit(self.gpa);
        kept.* = widget;
        self.view.footer_rows = if (self.footer) |footer| footer.rows else &.{};
        self.view.borders = .{ &.{}, &.{} };
        if (self.editor_borders) |borders| for (borders.rows[0..@min(2, borders.rows.len)], 0..) |row, index| {
            self.view.borders[index] = row;
        };
    }

    /// Redraws as often as the fastest spinner that shows needs, or stops.
    fn animate(self: *Tui) !void {
        if (self.view.animate(self.spinInterval())) |tick| try self.timers.arm(tick);
    }

    /// How often the fastest spinner turns: one in a widget, or the mark of a
    /// call that runs. Null when none shows.
    fn spinInterval(self: *const Tui) ?u16 {
        var fastest: ?u16 = null;
        for ([_]?protocol.core.Widget{ self.footer, self.editor_borders }) |kept| {
            const widget = kept orelse continue;
            for (widget.rows) |row| for (row) |segment| for (segment.runs) |piece| {
                const spin = piece.style.spinner orelse continue;
                fastest = @min(spin.interval_ms, fastest orelse spin.interval_ms);
            };
        }
        // Outside a run, a call that still shows as running is stale.
        if (!self.view.working) return fastest;
        for (self.transcript.items.items) |item| switch (item) {
            .tool => |tool| if (tool.state == .running) {
                const ms = self.view.look.running.interval_ms;
                return @min(ms, fastest orelse ms);
            },
            else => {},
        };
        return fastest;
    }

    /// Shows a new selection in the transcript. Takes ownership of the
    /// model name.
    fn select(self: *Tui, selection: protocol.core.Selection) !void {
        const session = if (self.session) |*session| session else {
            self.gpa.free(selection.model);
            return;
        };
        self.gpa.free(session.model);
        session.model = selection.model;
        session.level = selection.level;

        const text = if (selection.level) |level|
            try std.fmt.allocPrint(self.gpa, "{s} • {t}", .{ selection.model, level })
        else
            try self.gpa.dupe(u8, selection.model);
        errdefer self.gpa.free(text);
        try self.transcript.items.append(self.gpa, .{ .notice = .{ .kind = .info, .text = text } });
    }

    /// Draws with the options that the core answered, or with the defaults
    /// when they cannot be read.
    fn useOptions(self: *Tui, json: []const u8) !void {
        _ = self.look_arena.reset(.retain_capacity);
        var problem: []const u8 = "";
        const options = if (json.len == 0) tui_options.Options{} else tui_options.read(self.look_arena.allocator(), json, &problem) catch |err| switch (err) {
            error.OutOfMemory => return err,
            error.Invalid => blk: {
                try self.notify(try std.fmt.allocPrint(self.look_arena.allocator(), "the options of the TUI: {s}", .{problem}));
                break :blk tui_options.Options{};
            },
        };
        self.view.setLook(.of(options, &@import("view/theme.zig").default));
    }

    fn notify(self: *Tui, text: []const u8) !void {
        return self.note(.err, text);
    }

    fn note(self: *Tui, kind: protocol.core.Notice.Kind, text: []const u8) !void {
        const notice = try self.gpa.dupe(u8, text);
        errdefer self.gpa.free(notice);
        try self.transcript.items.append(self.gpa, .{ .notice = .{ .kind = kind, .text = notice } });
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

    /// Hands a mouse event to the widgets under the pointer as vxfw does:
    /// each one from the outside in may capture it, then the innermost gets it,
    /// then it bubbles back out until one consumes it. An open overlay takes
    /// every mouse event.
    fn route(self: *Tui, mouse: vaxis.Mouse) !void {
        if (!self.overlays.isEmpty() or mouse.row < 0 or mouse.col < 0) {
            return;
        }
        var hits: std.ArrayList(vxfw.HitResult) = .empty;
        defer hits.deinit(self.gpa);
        try self.view.hitTest(self.gpa, .{ .row = @intCast(mouse.row), .col = @intCast(mouse.col) }, &hits);
        self.ctx.consume_event = false;
        self.ctx.redraw = false;
        self.next_shape = .default;
        defer {
            if (self.ctx.redraw) self.dirty = true;
            self.view.afterMouse();
            if (self.next_shape != self.mouse_shape) {
                self.mouse_shape = self.next_shape;
                self.dirty = true;
            }
        }
        const target = hits.pop() orelse return;
        self.ctx.phase = .capturing;
        for (hits.items) |hit| {
            try hit.widget.captureEvent(&self.ctx, .{ .mouse = localTo(mouse, hit) });
            if (self.ctx.consume_event) return self.runCommands();
        }
        self.ctx.phase = .at_target;
        try target.widget.handleEvent(&self.ctx, .{ .mouse = localTo(mouse, target) });
        if (self.ctx.consume_event) return self.runCommands();
        self.ctx.phase = .bubbling;
        while (hits.pop()) |hit| {
            try hit.widget.handleEvent(&self.ctx, .{ .mouse = localTo(mouse, hit) });
            if (self.ctx.consume_event) break;
        }
        try self.runCommands();
    }

    /// Gives the wheel to the open call under the pointer, when it is the
    /// call at `only` or `only` is null. Returns the index of the call
    /// when it scrolled.
    fn wheelCall(self: *Tui, mouse: vaxis.Mouse, only: ?usize) !?usize {
        if (mouse.row < 0 or mouse.col < 0) return null;
        var hits: std.ArrayList(vxfw.HitResult) = .empty;
        defer hits.deinit(self.gpa);
        try self.view.hitTest(self.gpa, .{ .row = @intCast(mouse.row), .col = @intCast(mouse.col) }, &hits);
        for (hits.items) |hit| {
            const index = view_tool.callOf(hit.widget) orelse continue;
            if (only != null and only != index) return null;
            self.ctx.consume_event = false;
            try hit.widget.handleEvent(&self.ctx, .{ .mouse = localTo(mouse, hit) });
            return if (self.ctx.consume_event) index else null;
        }
        return null;
    }

    /// What a turn of the wheel scrolls: an open call, or the transcript
    /// when `call` is null.
    const Wheel = struct {
        call: ?usize,
        /// When the last event of the turn came.
        at_ms: i64,

        /// The pause that ends a turn.
        const gap_ms = 200;
    };

    fn localTo(mouse: vaxis.Mouse, hit: vxfw.HitResult) vaxis.Mouse {
        var local = mouse;
        local.col = @intCast(hit.local.col);
        local.row = @intCast(hit.local.row);
        return local;
    }

    /// The call that runs now, once it started.
    fn runningCall(self: *Tui) ?*const transcripts.ToolResult {
        var index = self.transcript.items.items.len;
        while (index > 0) {
            index -= 1;
            switch (self.transcript.items.items[index]) {
                .tool => |*tool| if (tool.state == .running and tool.started_ms != null) return tool,
                else => {},
            }
        }
        return null;
    }

    /// Handles the events that come until the core sent its bindings, so
    /// that keys do what they do. For a test that drives the TUI.
    pub fn awaitBindings(self: *Tui) !void {
        while (self.bindings_message == null) {
            if (!try self.handle(try self.loop.queue.pop())) return error.Ended;
        }
    }

    /// Takes the bindings that the core sent, and the message that owns them.
    fn setBindings(self: *Tui, message: protocol.core.Message, list: []const protocol.core.Binding) !void {
        self.bindings.clearRetainingCapacity();
        try self.bindings.ensureTotalCapacity(self.gpa, list.len);
        for (list) |binding| if (Bound.of(binding)) |bound| self.bindings.appendAssumeCapacity(bound);
        if (self.bindings_message) |old| old.deinit(self.gpa);
        self.bindings_message = message;
    }

    /// Whether the core said that the action `name` can run now.
    fn canRun(self: *const Tui, name: []const u8) bool {
        const message = self.available orelse return false;
        for (message.actions) |action| {
            if (std.mem.eql(u8, action.name, name)) return true;
        }
        return false;
    }

    /// Gives `key` to the newest binding of it whose action can run now, and
    /// to the editor when there is none.
    fn pressKey(self: *Tui, key: vaxis.Key) !KeyResult {
        // Before the core sent its bindings, a way out.
        if (self.bindings_message == null and key.matches('c', .{ .ctrl = true })) return .quit;
        // An overlay gets the key first, and a key it has no use for never reaches the editor.
        const overlay = try self.overlays.handleKey(key, self.width);
        switch (overlay) {
            .none => {},
            .handled => return .handled,
            .ignored => {},
            .event => |event| {
                const copy = try event.dupe(self.gpa);
                if (!self.canRequest() or !self.request(.{ .overlay_event = copy }, null)) {
                    copy.deinit(self.gpa);
                    try self.notify(busy);
                    return .handled;
                }
                if (event.kind == .cancel) self.overlays.close(event.id);
                return .handled;
            },
        }
        var index = self.bindings.items.len;
        while (index > 0) {
            index -= 1;
            const bound = self.bindings.items[index];
            if (!key.matches(bound.codepoint, bound.mods)) continue;
            if (ownAction(bound.action)) |name| {
                const result = try self.runUiAction(name);
                if (result == .passed) continue;
                return result;
            }
            if (bound.action.len > 0 and !self.canRun(bound.action)) continue;
            try self.ask(.{ .press = bound.id });
            return .handled;
        }
        if (overlay == .none) try self.editor.handleKey(key, self.width);
        return .handled;
    }

    /// Sends a request that needs no more than its response, or tells the
    /// user that the core is busy.
    fn ask(self: *Tui, method: protocol.ui.Request.Method) !void {
        if (!self.canRequest() or !self.request(method, null)) {
            try self.notify(busy);
        }
    }

    /// Selects the model after the current one, and the first after the last.
    fn cycleModel(self: *Tui) !void {
        const session = self.session orelse return;
        const choices = session.models;
        if (choices.len < 2) return;
        const at = for (choices, 0..) |choice, index| {
            if (std.mem.eql(u8, choice.name, session.model)) break index;
        } else choices.len - 1;
        const name = try self.gpa.dupe(u8, choices[(at + 1) % choices.len].name);
        if (!self.canRequest() or !self.request(.{ .set_model = name }, null)) {
            self.gpa.free(name);
            try self.notify(busy);
        }
    }

    /// Selects the level after the current one that the model supports, and
    /// the first after the last.
    fn cycleLevel(self: *Tui) !void {
        const session = self.session orelse return;
        const current = session.level orelse return;
        const levels = for (session.models) |choice| {
            if (std.mem.eql(u8, choice.name, session.model)) break choice.levels;
        } else return;
        if (levels.len < 2) return;
        const at = std.mem.indexOfScalar(protocol.core.Level, levels, current) orelse levels.len - 1;
        try self.ask(.{ .set_thinking = levels[(at + 1) % levels.len] });
    }

    fn runUiAction(self: *Tui, name: []const u8) !KeyResult {
        const Name = enum { submit, newline, clear_prompt, quit, page_up, page_down, toggle_expanded, toggle_thinking, cycle_model, cycle_level, pick_model, restart, @"suspend" };
        const action = std.meta.stringToEnum(Name, name) orelse return .passed;
        // The prompt is hidden under an open overlay.
        switch (action) {
            .submit, .newline, .clear_prompt => if (!self.overlays.isEmpty()) return .passed,
            else => {},
        }
        switch (action) {
            .quit => return .quit,
            .clear_prompt => {
                if (self.editor.isEmpty()) return .passed;
                self.editor.clear();
            },
            .submit => try self.submit(),
            .newline => try self.editor.newline(),
            .toggle_expanded => self.transcript.toggleExpanded(),
            .toggle_thinking => self.transcript.toggleThinking(),
            .cycle_level => try self.cycleLevel(),
            .cycle_model => try self.cycleModel(),
            .pick_model => try self.ask(.pick_model),
            .restart => {
                const id = self.next_id;
                try self.ask(.restart);
                if (self.next_id != id) self.restart_id = id;
            },
            .@"suspend" => return .@"suspend",
            .page_up => self.view.pageUp(),
            .page_down => self.view.pageDown(),
        }
        return .handled;
    }

    /// Whether the prompt shows the open paste. An overlay shows none.
    fn showsPaste(self: *const Tui) bool {
        return self.paste.active and self.paste.target == null and self.overlays.isEmpty();
    }

    pub fn draw(self: *Tui, win: vaxis.Window) !void {
        self.dirty = false;
        self.view.queued = self.queued.items;
        self.view.overlays = &self.overlays;
        const editor = if (self.showsPaste()) preview: {
            try self.paste.show(&self.editor, &self.preview);
            break :preview &self.preview;
        } else &self.editor;
        try self.view.render(win, &self.transcript, editor);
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

test "a bracketed paste inserts once and never submits" {
    var paste = PasteBuffer.init(testing.allocator);
    defer paste.deinit();
    var overlays: Overlays = .init(testing.allocator);
    defer overlays.deinit();

    var editor = editors.Editor.init(testing.allocator);
    defer editor.deinit();

    // Keys outside a paste belong to the key action table.
    try testing.expect(!try paste.handle(.{ .key_press = .{ .codepoint = 'x', .text = "x" } }, &editor, &overlays));
    try testing.expectEqualStrings("", editor.slice());

    // vaxis sends paste_start, one key per character (a newline is Enter) and paste_end.
    const events = [_]Event{
        .paste_start,
        .{ .key_press = .{ .codepoint = 'a', .text = "a" } },
        .{ .key_press = .{ .codepoint = vaxis.Key.enter } },
        .{ .key_press = .{ .codepoint = 'b', .text = "b" } },
        .paste_end,
    };
    for (events) |event| try testing.expect(try paste.handle(event, &editor, &overlays));

    try testing.expect(!paste.active);
    try testing.expectEqualStrings("a\nb", editor.slice());
}

test "a paste maps control keys to text and ignores the rest" {
    var paste = PasteBuffer.init(testing.allocator);
    defer paste.deinit();
    var overlays: Overlays = .init(testing.allocator);
    defer overlays.deinit();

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
    for (events) |event| try testing.expect(try paste.handle(event, &editor, &overlays));

    // insertPaste expands tabs, so the tab arrives as four spaces.
    try testing.expectEqualStrings("a\n    b", editor.slice());
}

test "a paste of more than ten lines becomes one marker that expands for the agent" {
    var paste = PasteBuffer.init(testing.allocator);
    defer paste.deinit();
    var overlays: Overlays = .init(testing.allocator);
    defer overlays.deinit();

    var editor = editors.Editor.init(testing.allocator);
    defer editor.deinit();

    try testing.expect(try paste.handle(.paste_start, &editor, &overlays));
    var buf: [1]u8 = undefined;
    for ("abcdefghijkl", 0..) |char, index| {
        if (index > 0) {
            try testing.expect(try paste.handle(.{ .key_press = .{ .codepoint = vaxis.Key.enter } }, &editor, &overlays));
        }
        buf[0] = char;
        try testing.expect(try paste.handle(.{ .key_press = .{ .codepoint = char, .text = &buf } }, &editor, &overlays));
    }
    try testing.expect(try paste.handle(.paste_end, &editor, &overlays));

    try testing.expectEqualStrings("[paste #1 +12 lines]", editor.slice());
}

/// Hands terminal reads to the TUI as the vaxis input loop parses them: a lone
/// ESC at the end of a read is the escape key, and an incomplete sequence
/// waits for the next read.
fn feed(tui: *Tui, reads: []const []const u8) !void {
    var parser: vaxis.Parser = .{};
    var pending: std.ArrayList(u8) = .empty;
    defer pending.deinit(testing.allocator);
    for (reads) |read| {
        try pending.appendSlice(testing.allocator, read);
        var start: usize = 0;
        while (start < pending.items.len) {
            const result = try parser.parse(pending.items[start..], null);
            if (result.n == 0) break;
            start += result.n;
            const event: Event = switch (result.event orelse continue) {
                .key_press => |key| .{ .key_press = key },
                .paste_start => .paste_start,
                .paste_end => .paste_end,
                else => continue,
            };
            try testing.expect(try tui.handle(event));
        }
        pending.replaceRangeAssumeCapacity(0, start, &.{});
    }
}

test "a paste ends when a read splits its end marker" {
    var harness: Harness = undefined;
    try harness.init();
    defer harness.deinit();
    const tui = harness.tui;

    try feed(tui, &.{ "\x1b[200~one\rtwo", "\x1b", "[201~", "!" });
    try testing.expect(!tui.paste.active);
    try testing.expectEqualStrings("one\ntwo!", tui.editor.slice());

    try feed(tui, &.{ "\x1b[200~ three\x1b[20", "1~", "?" });
    try testing.expect(!tui.paste.active);
    try testing.expectEqualStrings("one\ntwo! three?", tui.editor.slice());

    // vaxis can join the last byte of the marker with the input after it.
    try feed(tui, &.{ "\x1b[200~ four", "\x1b", "[201~\u{301}" });
    try testing.expect(!tui.paste.active);
    try testing.expectEqualStrings("one\ntwo! three? four\u{301}", tui.editor.slice());
    try harness.expectSubmitted(&.{});
}

test "a lone ESC inside a paste is not text and does not end it" {
    var harness: Harness = undefined;
    try harness.init();
    defer harness.deinit();
    const tui = harness.tui;

    try feed(tui, &.{ "\x1b[200~a", "\x1b", "[20b", "\x1b", "c" });
    try testing.expect(tui.paste.active);
    try testing.expect(tui.editor.isEmpty());
    try feed(tui, &.{"\x1b[201~"});
    try testing.expectEqualStrings("a[20bc", tui.editor.slice());
}

test "an open paste shows in the prompt before it ends" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var harness: Harness = undefined;
    try harness.init();
    defer harness.deinit();
    const tui = harness.tui;
    var screen: Fixture = undefined;
    try screen.init(10, 40);
    defer screen.deinit();

    try tui.editor.insert("say ");
    try feed(tui, &.{ "\x1b[200~hello\tthere", "\x1b", "[201" });
    try testing.expect(tui.dirty);
    try tui.draw(screen.win);
    var found = false;
    for (0..10) |row| found = found or std.mem.startsWith(u8, try screen.row(@intCast(row), arena), "say hello    there ");
    try testing.expect(found);
    try testing.expectEqualStrings("say ", tui.editor.slice());

    try feed(tui, &.{"\r\r\r\r\r\r\r\r\r\r\r"});
    try tui.draw(screen.win);
    found = false;
    for (0..10) |row| found = found or std.mem.startsWith(u8, try screen.row(@intCast(row), arena), "say [paste #1 +11 lines] ");
    try testing.expect(found);

    try feed(tui, &.{"\x1b[201~"});
    try testing.expectEqualStrings("say [paste #1 +11 lines]", tui.editor.slice());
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

const helpers = @import("../testing.zig");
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

    try timers.timers.arm(tickIn(80, moved.widget()));
    try timers.timers.arm(tickIn(60_000, moved.widget()));
    try timers.timers.arm(tickIn(160, other.widget()));
    try timers.expectTick(other.widget());
}

const Fixture = @import("view/testing.zig").Fixture;
/// Keeps the requests that a TUI sends.
const Sent = struct {
    requests: std.ArrayList(protocol.ui.Request) = .empty,

    fn deinit(self: *Sent) void {
        for (self.requests.items) |request| request.deinit(testing.allocator);
        self.requests.deinit(testing.allocator);
    }

    fn sink(self: *Sent) protocol.Sink(protocol.ui.Request) {
        return .{ .ctx = self, .sendFn = send };
    }

    fn send(ctx: *anyopaque, request: protocol.ui.Request) bool {
        const self: *Sent = @ptrCast(@alignCast(ctx));
        self.requests.append(testing.allocator, request) catch return false;
        return true;
    }

    fn count(self: *const Sent, tag: std.meta.Tag(protocol.ui.Request.Method)) usize {
        var total: usize = 0;
        for (self.requests.items) |request| total += @intFromBool(request.method == tag);
        return total;
    }
};

/// A TUI without a terminal, attached to a core that it records the requests
/// to. Do not move it after `init`.
const Harness = struct {
    sent: Sent,
    tui: *Tui,
    /// How many of the sent requests have a response.
    answered: usize,

    fn init(self: *Harness) !void {
        self.sent = .{};
        self.answered = 0;
        self.tui = try Tui.init(testing.allocator, testing.io);
        self.tui.width = 80;
        try self.tui.attach(self.sent.sink());
        try self.respond(.{ .attach = .{ .model = try dupe("fake"), .cwd = try dupe("/tmp") } });
        try self.apply(try defaultBindings());
    }

    /// Tells the TUI that the actions `names` of the core can run now.
    fn allow(self: *Harness, names: []const []const u8) !void {
        const list = try testing.allocator.alloc(protocol.core.Available, names.len);
        for (names, list) |name, *action| action.* = .{ .name = try dupe(name), .label = try dupe(name) };
        try self.apply(.{ .actions = list });
    }

    /// The actions of the bindings that the TUI pressed, in order.
    fn pressed(self: *Harness, arena: std.mem.Allocator) ![]const []const u8 {
        var names: std.ArrayList([]const u8) = .empty;
        for (self.sent.requests.items) |request| switch (request.method) {
            .press => |id| try names.append(arena, for (self.tui.bindings.items) |bound| {
                if (bound.id == id) break bound.action;
            } else "gone"),
            else => {},
        };
        return names.items;
    }

    fn deinit(self: *Harness) void {
        self.tui.deinit();
        self.sent.deinit();
    }

    fn apply(self: *Harness, message: protocol.core.Message) !void {
        try testing.expect(try self.tui.handle(.{ .core = message }));
    }

    /// Answers the oldest request without a response.
    const Reply = union(enum) {
        /// The method of the request was done.
        ok,
        attach: protocol.core.Session,
        err: protocol.core.Response.Error.Code,
    };

    /// Answers the oldest request without a response.
    fn respond(self: *Harness, reply: Reply) !void {
        const sent = self.sent.requests.items[self.answered];
        self.answered += 1;
        const outcome: protocol.core.Response.Outcome = switch (reply) {
            .ok => .{ .result = .done(sent.method) },
            .attach => |session| .{ .result = .{ .attach = session } },
            .err => |code| .{ .err = .{ .code = code } },
        };
        try self.apply(.{ .response = .{ .id = sent.id, .outcome = outcome } });
    }

    fn key(self: *Harness, codepoint: u21) !void {
        try testing.expect(try self.tui.handle(.{ .key_press = .{ .codepoint = codepoint } }));
    }

    /// Checks the prompts submitted so far.
    fn expectSubmitted(self: *Harness, prompts: []const []const u8) !void {
        try testing.expectEqual(prompts.len, self.sent.count(.submit));
        var index: usize = 0;
        for (self.sent.requests.items) |request| switch (request.method) {
            .submit => |text| {
                try testing.expectEqualStrings(prompts[index], text);
                index += 1;
            },
            else => {},
        };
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

/// The bindings of jig as the core sends them, with ids from 1.
/// The bindings that the core sends after the TUI attaches: the default
/// keys of the TUI, then the defaults of the core.
fn defaultBindings() !protocol.core.Message {
    var list: std.ArrayList(protocol.core.Binding) = .empty;
    for (own_actions) |action| {
        for (action.keys) |key| {
            const name = try std.fmt.allocPrint(testing.allocator, "tui:{s}", .{action.name});
            try list.append(testing.allocator, .{ .id = @intCast(list.items.len + 1), .key = try dupe(key), .action = name });
        }
    }
    for (actions.defaults) |entry| {
        try list.append(testing.allocator, .{ .id = @intCast(list.items.len + 1), .key = try dupe(entry[0]), .action = try dupe(entry[1]) });
    }
    return .{ .bindings = try list.toOwnedSlice(testing.allocator) };
}

fn ctrl(codepoint: u21) Event {
    return .{ .key_press = .{ .codepoint = codepoint, .mods = .{ .ctrl = true } } };
}

test "ctrl c interrupts a run, else clears the prompt, else quits" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    var harness: Harness = undefined;
    try harness.init();
    defer harness.deinit();
    const tui = harness.tui;

    try harness.apply(.agent_start);
    try harness.allow(&.{"interrupt"});
    try tui.editor.insert("draft");
    try testing.expect(try tui.handle(ctrl('c')));
    try testing.expectEqualDeep(@as([]const []const u8, &.{"interrupt"}), try harness.pressed(arena_state.allocator()));
    try harness.respond(.ok);
    try testing.expectEqualStrings("draft", tui.editor.slice());

    try harness.allow(&.{});
    try testing.expect(try tui.handle(ctrl('c')));
    try testing.expect(tui.editor.isEmpty());
    try testing.expect(!try tui.handle(ctrl('c')));
    try testing.expectEqual(Tui.Outcome.quit, tui.outcome);
}

test "esc interrupts while the core can interrupt, and goes to the editor otherwise" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    var harness: Harness = undefined;
    try harness.init();
    defer harness.deinit();

    try harness.key(vaxis.Key.escape);
    try testing.expectEqual(@as(usize, 0), harness.sent.count(.press));
    try harness.allow(&.{"interrupt"});
    try harness.key(vaxis.Key.escape);
    try testing.expectEqualDeep(@as([]const []const u8, &.{"interrupt"}), try harness.pressed(arena_state.allocator()));
}

test "enter submits, shift enter and alt enter start a new line, and page keys and ctrl o reach the view" {
    var harness: Harness = undefined;
    try harness.init();
    defer harness.deinit();
    const tui = harness.tui;

    try tui.editor.insert("a");
    try testing.expect(try tui.handle(.{ .key_press = .{ .codepoint = vaxis.Key.enter, .mods = .{ .shift = true } } }));
    try testing.expect(try tui.handle(.{ .key_press = .{ .codepoint = vaxis.Key.enter, .mods = .{ .alt = true } } }));
    try tui.editor.insert("b");
    try testing.expectEqualStrings("a\n\nb", tui.editor.slice());
    try harness.key(vaxis.Key.enter);
    try harness.expectSubmitted(&.{"a\n\nb"});

    const expanded = tui.transcript.expanded_all;
    try testing.expect(try tui.handle(ctrl('o')));
    try testing.expectEqual(!expanded, tui.transcript.expanded_all);
}

test "bindings from the core take the place of the ones before, a newer binding of a key comes first, and a function binding is always pressed" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var harness: Harness = undefined;
    try harness.init();
    defer harness.deinit();
    const tui = harness.tui;

    const list = try testing.allocator.alloc(protocol.core.Binding, 4);
    list[0] = .{ .id = 50, .key = try dupe("ctrl+g"), .action = try dupe("tui:pick_model") };
    list[1] = .{ .id = 51, .key = try dupe("ctrl+g"), .action = try dupe("mine.go") };
    list[2] = .{ .id = 52, .key = try dupe("f5"), .action = try dupe("") };
    list[3] = .{ .id = 53, .key = try dupe("ctrl+k"), .action = try dupe("mine.go") };
    try harness.apply(.{ .bindings = list });

    // ctrl+c is bound no more, so it goes to the editor.
    try tui.editor.insert("x");
    try testing.expect(try tui.handle(ctrl('c')));
    try testing.expectEqualStrings("x", tui.editor.slice());

    try testing.expect(try tui.handle(ctrl('g')));
    try testing.expectEqual(@as(usize, 1), harness.sent.count(.pick_model));
    try harness.respond(.ok);
    try harness.allow(&.{"mine.go"});
    try testing.expect(try tui.handle(ctrl('g')));
    try testing.expect(try tui.handle(.{ .key_press = .{ .codepoint = vaxis.Key.f5 } }));
    try testing.expectEqualDeep(@as([]const []const u8, &.{ "mine.go", "" }), try harness.pressed(arena));
    try testing.expectEqual(@as(u32, 52), harness.sent.requests.items[harness.sent.requests.items.len - 1].method.press);
}

fn overlayOpen(id: u32, nodes: []const @import("../ui/overlay.zig").Node) !protocol.core.Message {
    return .{ .overlay_open = try (protocol.core.Overlay{ .id = id, .nodes = nodes }).dupe(testing.allocator) };
}

test "an open overlay gets the keys first: what it submits goes to the core, esc closes it, and typing never reaches the prompt" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    var harness: Harness = undefined;
    try harness.init();
    defer harness.deinit();
    const tui = harness.tui;
    try tui.editor.insert("draft");

    try harness.apply(try overlayOpen(5, &.{
        .{ .kind = .box, .children = 1, .title = "Model" },
        .{ .kind = .list, .items = &.{ .{ .label = "one" }, .{ .label = "two" } }, .filter = true },
    }));
    try testing.expect(try tui.handle(.{ .key_press = .{ .codepoint = 't', .text = "t" } }));
    try harness.key(vaxis.Key.enter);
    const submitted = harness.sent.requests.items[harness.sent.requests.items.len - 1].method.overlay_event;
    try testing.expectEqual(@as(u32, 5), submitted.id);
    try testing.expectEqual(@as(?u32, 1), submitted.index);
    try harness.respond(.ok);
    try testing.expectEqualStrings("draft", tui.editor.slice());

    // A key that the overlay has no use for still reaches the bindings.
    const expanded = tui.transcript.expanded_all;
    try testing.expect(try tui.handle(ctrl('o')));
    try testing.expectEqual(!expanded, tui.transcript.expanded_all);

    var screen: Fixture = undefined;
    try screen.init(16, 40);
    defer screen.deinit();
    try tui.draw(screen.win);
    var found = false;
    for (0..16) |row| {
        const text = try screen.row(@intCast(row), arena_state.allocator());
        found = found or std.mem.indexOf(u8, text, "╭─ Model ") != null;
    }
    try testing.expect(found);

    try harness.key(vaxis.Key.escape);
    try testing.expectEqual(.cancel, harness.sent.requests.items[harness.sent.requests.items.len - 1].method.overlay_event.kind);
    try harness.respond(.ok);
    try testing.expect(tui.overlays.isEmpty());
    try testing.expect(try tui.handle(.{ .key_press = .{ .codepoint = '!', .text = "!" } }));
    try testing.expectEqualStrings("draft!", tui.editor.slice());
}

test "an open overlay takes a paste, clicks and prompt keys without changing the hidden prompt" {
    var harness: Harness = undefined;
    try harness.init();
    defer harness.deinit();
    const tui = harness.tui;
    try tui.editor.insert("draft");
    try appendTool(tui);

    try harness.apply(try overlayOpen(5, &.{
        .{ .kind = .box, .children = 1 },
        .{ .kind = .field, .value = "x" },
    }));
    try feed(tui, &.{"\x1b[200~one\rtwo\x1b[201~"});
    try testing.expectEqualStrings("xone", tui.overlays.open.items[0].states[1].field.slice());
    try testing.expectEqualStrings("draft", tui.editor.slice());

    try harness.apply(try overlayOpen(6, &.{ .{ .kind = .box, .children = 1 }, .{ .kind = .text } }));
    try feed(tui, &.{"\x1b[200~more\x1b[201~"});
    try harness.key(vaxis.Key.enter);
    try testing.expect(try tui.handle(.{ .key_press = .{ .codepoint = vaxis.Key.enter, .mods = .{ .shift = true } } }));
    try testing.expectEqualStrings("draft", tui.editor.slice());
    try harness.expectSubmitted(&.{});

    var screen: Fixture = undefined;
    try screen.init(12, 40);
    defer screen.deinit();
    try tui.draw(screen.win);
    try testing.expect(try tui.handle(.{ .mouse = .{ .col = 2, .row = 0, .button = .left, .mods = .{}, .type = .press } }));
    try testing.expect(!tui.transcript.items.items[0].tool.open);
    const scroll = tui.view.bars.scroll_view.scroll;
    for ([_]vaxis.Mouse.Button{ .wheel_up, .wheel_down }) |button| {
        try testing.expect(try tui.handle(.{ .mouse = .{ .col = 2, .row = 0, .button = button, .mods = .{}, .type = .press } }));
    }
    try testing.expectEqualDeep(scroll, tui.view.bars.scroll_view.scroll);
    try testing.expect(tui.view.follow);
}

test "a paste goes only to the widget that had the focus when it started" {
    var harness: Harness = undefined;
    try harness.init();
    defer harness.deinit();
    const tui = harness.tui;
    try tui.editor.insert("draft");

    try feed(tui, &.{"\x1b[200~one"});
    try harness.apply(try overlayOpen(5, &.{.{ .kind = .field }}));
    try feed(tui, &.{"\x1b[201~"});
    try testing.expectEqualStrings("", tui.overlays.open.items[0].states[0].field.slice());
    try testing.expectEqualStrings("draft", tui.editor.slice());

    tui.dirty = false;
    try feed(tui, &.{"\x1b[200~two"});
    try testing.expect(!tui.dirty);
    try harness.apply(.{ .overlay_close = 5 });
    try feed(tui, &.{"\x1b[201~"});
    try testing.expect(tui.dirty);
    try testing.expectEqualStrings("draft", tui.editor.slice());

    try harness.apply(try overlayOpen(6, &.{.{ .kind = .list, .items = &.{ .{ .label = "a" }, .{ .label = "b" } }, .filter = true, .selected = 1 }}));
    try feed(tui, &.{"\x1b[200~\rb\x1b[201~"});
    const list = tui.overlays.open.items[0].states[0].list;
    try testing.expectEqual(@as(u32, 1), list.selected);
    try testing.expectEqualStrings("", list.filter.items);
    try harness.apply(.{ .overlay_close = 6 });

    // An update that keeps the field keeps the paste; one that puts a list in its place drops it.
    try harness.apply(try overlayOpen(7, &.{.{ .kind = .field }}));
    try feed(tui, &.{"\x1b[200~kept"});
    try harness.apply(.{ .overlay_update = try (protocol.core.Overlay{ .id = 7, .nodes = &.{.{ .kind = .field }} }).dupe(testing.allocator) });
    try feed(tui, &.{"\x1b[201~"});
    try testing.expectEqualStrings("kept", tui.overlays.open.items[0].states[0].field.slice());
    try feed(tui, &.{"\x1b[200~lost"});
    try harness.apply(.{ .overlay_update = try (protocol.core.Overlay{ .id = 7, .nodes = &.{.{ .kind = .list, .items = &.{.{ .label = "lost" }}, .filter = true }} }).dupe(testing.allocator) });
    try feed(tui, &.{"\x1b[201~"});
    try testing.expectEqualStrings("", tui.overlays.open.items[0].states[0].list.filter.items);
}

test "ctrl l asks the core for the model picker, and the core closes an overlay by its id" {
    var harness: Harness = undefined;
    try harness.init();
    defer harness.deinit();
    try testing.expect(try harness.tui.handle(ctrl('l')));
    try testing.expectEqual(@as(usize, 1), harness.sent.count(.pick_model));
    try harness.respond(.ok);
    try harness.apply(try overlayOpen(9, &.{.{ .kind = .list }}));
    try harness.apply(.{ .overlay_close = 9 });
    try testing.expect(harness.tui.overlays.isEmpty());
}

test "before the core sent its bindings, ctrl c quits" {
    const tui = try Tui.init(testing.allocator, testing.io);
    defer tui.deinit();
    try testing.expect(!try tui.handle(ctrl('c')));
    try testing.expectEqual(Tui.Outcome.quit, tui.outcome);
}

fn refuse(_: *anyopaque, _: protocol.ui.Request) bool {
    return false;
}

const refusing: protocol.Sink(protocol.ui.Request) = .{ .ctx = undefined, .sendFn = refuse };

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

fn sendUntilRefused(sink: protocol.Sink(protocol.core.Message)) void {
    while (true) {
        const text = dupe("x") catch return;
        if (!sink.send(.{ .text_delta = text })) {
            return testing.allocator.free(text);
        }
    }
}

test "spinners in widgets and running calls redraw at the interval of the fastest, and stop when none shows" {
    var harness: Harness = undefined;
    try harness.init();
    defer harness.deinit();
    try harness.tui.timers.start(&harness.tui.loop.queue);
    const gpa = testing.allocator;
    const animation = &harness.tui.view.animation;
    const running_ms = harness.tui.view.look.running.interval_ms;

    try harness.apply(.agent_start);
    try testing.expectEqual(@as(?u16, null), animation.interval_ms);
    try harness.apply(.{ .widget = try .init(gpa, "editor", &.{ &.{&.{ .{ .text = " " }, content.spinner("a\nb", 50) }}, &.{} }) });
    try testing.expectEqual(@as(?u16, 50), animation.interval_ms);
    try harness.applyUntilTick();
    try harness.apply(.{ .widget = try .init(gpa, "editor", &.{ &.{}, &.{} }) });
    try testing.expectEqual(@as(?u16, null), animation.interval_ms);

    try harness.apply(.{ .tool_call = .{ .id = try dupe("call"), .name = try dupe("bash"), .summary = try .init(gpa, &.{.{ .text = "ls" }}) } });
    try testing.expectEqual(@as(?u16, running_ms), animation.interval_ms);
    try harness.apply(.{ .tool_result = .{ .call_id = try dupe("call"), .is_error = false, .summary = try .init(gpa, &.{}), .expanded = try .init(gpa, &.{}) } });
    try testing.expectEqual(@as(?u16, null), animation.interval_ms);
}

test "ctrl t and ctrl p set the next level and the next model of the session, and wrap around" {
    var harness: Harness = undefined;
    try harness.init();
    defer harness.deinit();
    const tui = harness.tui;
    const gpa = testing.allocator;
    const choices = try gpa.alloc(protocol.core.Session.Choice, 2);
    choices[0] = .{ .name = try dupe("fake/a"), .levels = try gpa.dupe(protocol.core.Level, &.{ .low, .high }) };
    choices[1] = .{ .name = try dupe("fake/b") };
    tui.session.?.models = choices;
    try harness.apply(.{ .selection = .{ .model = try dupe("fake/a"), .level = .low } });
    const last = struct {
        fn of(h: *Harness) protocol.ui.Request.Method {
            return h.sent.requests.items[h.sent.requests.items.len - 1].method;
        }
    };

    try testing.expect(try tui.handle(ctrl('t')));
    try testing.expectEqual(protocol.core.Level.high, last.of(&harness).set_thinking);
    try harness.respond(.ok);
    try harness.apply(.{ .selection = .{ .model = try dupe("fake/a"), .level = .high } });
    try testing.expect(try tui.handle(ctrl('t')));
    try testing.expectEqual(protocol.core.Level.low, last.of(&harness).set_thinking);
    try harness.respond(.ok);

    try testing.expect(try tui.handle(ctrl('p')));
    try testing.expectEqualStrings("fake/b", last.of(&harness).set_model);
    try harness.respond(.ok);
    try harness.apply(.{ .selection = .{ .model = try dupe("fake/b"), .level = null } });
    // A model without reasoning has no level to step to.
    const sent = harness.sent.requests.items.len;
    try testing.expect(try tui.handle(ctrl('t')));
    try testing.expectEqual(sent, harness.sent.requests.items.len);
    try testing.expect(try tui.handle(ctrl('p')));
    try testing.expectEqualStrings("fake/a", last.of(&harness).set_model);
    try harness.respond(.ok);

    // A new list of models takes the place of the one of the session.
    const next = try gpa.alloc(protocol.core.Session.Choice, 2);
    next[0] = .{ .name = try dupe("fake/b") };
    next[1] = .{ .name = try dupe("fake/c") };
    try harness.apply(.{ .models = next });
    try testing.expect(try tui.handle(ctrl('p')));
    try testing.expectEqualStrings("fake/c", last.of(&harness).set_model);
    try harness.respond(.ok);
}

test "a new selection shows as a notice" {
    var harness: Harness = undefined;
    try harness.init();
    defer harness.deinit();
    const tui = harness.tui;
    try testing.expectEqualStrings("fake", tui.session.?.model);
    try testing.expectEqual(null, tui.session.?.level);

    try harness.apply(.{ .selection = .{ .model = try dupe("kimi"), .level = .high } });
    try testing.expectEqualStrings("kimi", tui.session.?.model);
    try testing.expectEqual(protocol.core.Level.high, tui.session.?.level.?);
    const first = tui.transcript.items.items[0].notice;
    try testing.expectEqual(protocol.core.Notice.Kind.info, first.kind);
    try testing.expectEqualStrings("kimi • high", first.text);

    try harness.apply(.{ .selection = .{ .model = try dupe("plain"), .level = null } });
    try testing.expectEqualStrings("plain", tui.session.?.model);
    try testing.expectEqual(null, tui.session.?.level);
    try testing.expectEqualStrings("plain", tui.transcript.items.items[1].notice.text);
}

test "a usage report is freed, since the footer shows the usage" {
    var harness: Harness = undefined;
    try harness.init();
    defer harness.deinit();
    var session: protocol.core.Used = .{};
    try session.map.put(testing.allocator, try dupe("fake/model"), .{ .input = 3 });
    try harness.apply(.{ .usage = .{ .model = try dupe("fake/model"), .request = .{ .input = 3 }, .session = session, .context_tokens = 3, .context_window = 0 } });
}

test "shift tab shows and hides thinking" {
    var harness: Harness = undefined;
    try harness.init();
    defer harness.deinit();
    const tui = harness.tui;
    const shift_tab: Event = .{ .key_press = .{ .codepoint = vaxis.Key.tab, .mods = .{ .shift = true } } };

    try testing.expect(!tui.transcript.show_thinking);
    try testing.expect(try tui.handle(shift_tab));
    try testing.expect(tui.transcript.show_thinking);
    try testing.expect(try tui.handle(shift_tab));
    try testing.expect(!tui.transcript.show_thinking);
    try testing.expect(tui.editor.isEmpty());
}

test "a prompt submitted during a run waits below the transcript and then runs" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    var harness: Harness = undefined;
    try harness.init();
    defer harness.deinit();
    const tui = harness.tui;

    try tui.editor.insert("first");
    try harness.key(vaxis.Key.enter);
    try harness.respond(.ok);
    try harness.apply(.agent_start);
    try harness.apply(.prompt_start);
    try harness.apply(.{ .text_delta = try dupe("one") });
    try tui.editor.insert("second");
    try harness.key(vaxis.Key.enter);
    try testing.expectEqual(@as(usize, 0), tui.queued.items.len);
    try harness.respond(.ok);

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
    while (!std.mem.startsWith(u8, try screen.row(line, arena_state.allocator()), "\u{21b3} second")) line += 1;
    try testing.expectEqual(@import("view/theme.zig").default.queued.fg, screen.style(2, line).fg);
    var reply: u16 = 0;
    while (!std.mem.startsWith(u8, try screen.row(reply, arena_state.allocator()), "\u{25b6} one")) reply += 1;
    try testing.expect(reply < line);

    try harness.apply(.prompt_start);
    try harness.apply(.{ .text_delta = try dupe("two") });
    try harness.apply(.agent_end);
    try testing.expectEqual(@as(usize, 0), tui.queued.items.len);
    try testing.expectEqualStrings("second", tui.transcript.items.items[2].user);
}

test "a prompt that the core has no room or no model for goes back to the editor with a notice" {
    var harness: Harness = undefined;
    try harness.init();
    defer harness.deinit();
    const tui = harness.tui;

    tui.core = refusing;
    try tui.editor.insert("go");
    try harness.key(vaxis.Key.enter);
    try testing.expectEqualStrings("go", tui.editor.slice());
    try testing.expectEqualStrings("the agent is busy; try again", tui.transcript.items.items[0].notice.text);

    tui.core = harness.sent.sink();
    try harness.key(vaxis.Key.enter);
    try testing.expect(tui.editor.isEmpty());
    try tui.editor.insert("draft");
    try harness.respond(.{ .err = .refused });
    try testing.expectEqualStrings("go\n\ndraft", tui.editor.slice());
    try testing.expectEqualStrings("too many queued prompts; try again later", tui.transcript.items.items[1].notice.text);
    try testing.expectEqual(@as(usize, 0), tui.queued.items.len);

    tui.editor.clear();
    try tui.editor.insert("again");
    try harness.key(vaxis.Key.enter);
    try harness.respond(.{ .err = .no_model });
    try testing.expectEqualStrings("again", tui.editor.slice());
    try testing.expectEqualStrings("no model can be used yet", tui.transcript.items.items[2].notice.text);
}

test "an interrupt puts the returned prompts before the draft in the editor" {
    var harness: Harness = undefined;
    try harness.init();
    defer harness.deinit();
    const tui = harness.tui;

    try harness.apply(.agent_start);
    try harness.allow(&.{"interrupt"});
    for ([_][]const u8{ "second", "  ", "third" }) |prompt| {
        try tui.editor.insert(prompt);
        try harness.key(vaxis.Key.enter);
        try harness.respond(.ok);
    }
    try tui.editor.insert("draft");
    try harness.key(vaxis.Key.escape);
    try testing.expectEqual(@as(usize, 1), harness.sent.count(.press));
    try harness.respond(.ok);
    try harness.apply(.{ .prompts_returned = .{ .count = 3, .text = try dupe("second\n\nthird") } });

    try testing.expectEqualStrings("second\n\nthird\n\ndraft", tui.editor.slice());
    try testing.expectEqual(@as(usize, 0), tui.queued.items.len);

    tui.core = refusing;
    try harness.key(vaxis.Key.escape);
    try testing.expectEqualStrings("the agent is busy; try again", tui.transcript.items.items[0].notice.text);
}

test "the footer shows the rows that the core set last, and a widget with another name changes nothing" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var harness: Harness = undefined;
    try harness.init();
    defer harness.deinit();

    var screen: Fixture = undefined;
    try screen.init(6, 20);
    defer screen.deinit();
    try harness.tui.draw(screen.win);
    try testing.expectEqualStrings("", std.mem.trimEnd(u8, try screen.row(5, arena), " "));

    const gpa = testing.allocator;
    try harness.apply(.{ .widget = try .init(gpa, "footer", &.{&.{ &.{.{ .text = "fake · /tmp" }}, &.{.{ .text = "1%" }} }}) });
    try harness.tui.draw(screen.win);
    try testing.expectEqualStrings("fake · /tmp       1%", try screen.row(5, arena));

    try harness.apply(.{ .widget = try .init(gpa, "sidebar", &.{&.{&.{.{ .text = "other" }}}}) });
    try harness.apply(.{ .widget = try .init(gpa, "footer", &.{ &.{&.{.{ .text = "one" }}}, &.{&.{.{ .text = "two" }}} }) });
    try harness.tui.draw(screen.win);
    try testing.expectEqualStrings("one", std.mem.trimEnd(u8, try screen.row(4, arena), " "));
    try testing.expectEqualStrings("two", std.mem.trimEnd(u8, try screen.row(5, arena), " "));
}

test "an attach that finds another UI attached ends the TUI" {
    var sent: Sent = .{};
    defer sent.deinit();
    const tui = try Tui.init(testing.allocator, testing.io);
    defer tui.deinit();

    try tui.attach(sent.sink());

    const id = sent.requests.items[0].id;
    try testing.expectError(error.AlreadyAttached, tui.handle(.{ .core = .{ .response = .{ .id = id, .outcome = .{ .err = .{ .code = .already_attached } } } } }));
}

test "a TUI with inbox_capacity - 1 unanswered requests keeps the prompt and refuses an interrupt, and detach still fits" {
    var harness: Harness = undefined;
    try harness.init();
    defer harness.deinit();
    const tui = harness.tui;
    try harness.apply(.agent_start);
    try harness.allow(&.{"interrupt"});

    for (0..protocol.inbox_capacity - 1) |_| {
        try tui.editor.insert("p");
        try harness.key(vaxis.Key.enter);
    }
    try tui.editor.insert("last");
    try harness.key(vaxis.Key.enter);
    try harness.key(vaxis.Key.escape);

    try testing.expectEqualStrings("last", tui.editor.slice());
    try testing.expectEqual(protocol.inbox_capacity - 1, harness.sent.count(.submit));
    try testing.expectEqual(0, harness.sent.count(.press));
    try testing.expectEqualStrings("the agent is busy; try again", tui.transcript.items.items[0].notice.text);
    try testing.expectEqualStrings("the agent is busy; try again", tui.transcript.items.items[1].notice.text);

    try tui.loop.queue.push(.{ .core = .{ .response = .{ .id = tui.next_id, .outcome = .{ .result = .detach } } } });
    tui.detach();
    try testing.expectEqual(1, harness.sent.count(.detach));
}

test "when the core ends, a notice shows its last output, the waiting prompts go back to the editor and the spinner stops" {
    var harness: Harness = undefined;
    try harness.init();
    defer harness.deinit();
    const tui = harness.tui;
    try harness.apply(.agent_start);
    try tui.editor.insert("one");
    try harness.key(vaxis.Key.enter);
    try harness.respond(.ok);
    try tui.editor.insert("two");
    try harness.key(vaxis.Key.enter);
    try tui.editor.insert("draft");

    try testing.expect(!try tui.handle(.{ .core_ended = try dupe("warning: low\nerror: boom\n") }));

    try testing.expectEqual(Tui.Outcome.core_ended, tui.outcome);
    try testing.expectEqualStrings("one\n\ntwo\n\ndraft", tui.editor.slice());
    try testing.expect(!tui.view.working);
    const notice = tui.transcript.items.items[tui.transcript.items.items.len - 1].notice;
    try testing.expectEqual(.err, notice.kind);
    try testing.expectEqualStrings("the core stopped: warning: low\nerror: boom", notice.text);

    // The next core shows what its session recorded, and the notice stays below it.
    var next: Sent = .{};
    defer next.deinit();
    try tui.attach(next.sink());
    try testing.expectEqual(1, next.count(.attach));
    try testing.expect(next.requests.items[0].method.attach.replay);
    const session: protocol.core.Session = .{ .model = try dupe("next"), .cwd = try dupe("/tmp") };
    try testing.expect(try tui.handle(.{ .core = .{ .response = .{ .id = next.requests.items[0].id, .outcome = .{ .result = .{ .attach = session } } } } }));
    try testing.expectEqualStrings("next", tui.session.?.model);
    try harness.apply(.replay_start);
    try harness.apply(.{ .user_message = try dupe("earlier") });
    try harness.apply(.replay_end);
    const items = tui.transcript.items.items;
    try testing.expectEqual(3, items.len);
    try testing.expectEqualStrings("earlier", items[0].user);
    try testing.expectEqualStrings("the core stopped: warning: low\nerror: boom", items[1].notice.text);
    try testing.expectEqualStrings("the conversation above is what the session file recorded", items[2].notice.text);
    try testing.expectEqualStrings("one\n\ntwo\n\ndraft", tui.editor.slice());
}

test "a core that ends during a replay draws again" {
    var harness: Harness = undefined;
    try harness.init();
    defer harness.deinit();

    try harness.apply(.replay_start);
    try testing.expect(!try harness.tui.handle(.{ .core_ended = try dupe("") }));

    try testing.expect(harness.tui.wantsFrame());
}

test "a core that ends without output is reported without a colon" {
    var harness: Harness = undefined;
    try harness.init();
    defer harness.deinit();

    try testing.expect(!try harness.tui.handle(.{ .core_ended = try dupe(" \n") }));

    try testing.expectEqualStrings("the core stopped", harness.tui.transcript.items.items[0].notice.text);
}

test "a core that ends before it answers the attach has failed" {
    var sent: Sent = .{};
    defer sent.deinit();
    const tui = try Tui.init(testing.allocator, testing.io);
    defer tui.deinit();
    try tui.attach(sent.sink());

    try testing.expect(!try tui.handle(.{ .core_ended = try dupe("") }));

    try testing.expectEqual(Tui.Outcome.core_failed, tui.outcome);
}

test "detach stops waiting when the core ends" {
    var harness: Harness = undefined;
    try harness.init();
    defer harness.deinit();

    try testing.expect(harness.tui.endSink().send(try dupe("gone")));
    harness.tui.detach();

    try testing.expectEqual(1, harness.sent.count(.detach));
}

const restart_key: Event = .{ .key_press = .{ .codepoint = 'r', .mods = .{ .ctrl = true, .shift = true } } };

test "ctrl r without shift does not restart" {
    var harness: Harness = undefined;
    try harness.init();
    defer harness.deinit();

    try testing.expect(try harness.tui.handle(.{ .key_press = .{ .codepoint = 'r', .mods = .{ .ctrl = true } } }));
    try testing.expect(harness.tui.outcome != .restart);
}

test "ctrl shift r asks the core to restart, and the TUI ends once the core answers" {
    var harness: Harness = undefined;
    try harness.init();
    defer harness.deinit();
    const tui = harness.tui;

    try testing.expect(try tui.handle(restart_key));
    try testing.expectEqual(1, harness.sent.count(.restart));
    try testing.expect(tui.outcome != .restart);
    const sent = harness.sent.requests.items[harness.sent.requests.items.len - 1];
    try testing.expect(!try tui.handle(.{ .core = .{ .response = .{ .id = sent.id, .outcome = .{ .result = .restart } } } }));
    try testing.expectEqual(.restart, tui.outcome);

    // If the core dies while a restart is in flight, restart_id clears so the next core accepts requests.
    var dead: Harness = undefined;
    try dead.init();
    defer dead.deinit();
    try testing.expect(try dead.tui.handle(restart_key));
    try testing.expect(!dead.tui.canRequest());
    try testing.expect(!try dead.tui.handle(.{ .core_ended = try testing.allocator.dupe(u8, "") }));
    try testing.expect(dead.tui.canRequest());
}

test "ctrl z suspends the TUI, which runs on after it and asks nothing of the core" {
    var harness: Harness = undefined;
    try harness.init();
    defer harness.deinit();
    const sent = harness.sent.requests.items.len;

    const ctrl_z: vaxis.Key = .{ .codepoint = 'z', .mods = .{ .ctrl = true } };
    try testing.expectEqual(.@"suspend", try harness.tui.pressKey(ctrl_z));
    try testing.expect(harness.tui.editor.isEmpty());
    try testing.expect(try harness.tui.handle(.{ .key_press = ctrl_z }));
    try testing.expectEqual(sent, harness.sent.requests.items.len);
}

test "the TUI attaches with its default options, and draws with the options that the core answers" {
    var harness: Harness = undefined;
    try harness.init();
    defer harness.deinit();
    const tui = harness.tui;
    const attach = harness.sent.requests.items[0].method.attach;
    try testing.expectEqualStrings("tui", attach.name);
    try testing.expectEqualStrings(try std.json.Stringify.valueAlloc(tui.look_arena.allocator(), tui_options.Options{}, .{}), attach.options);
    // Oldest first, so that clear_prompt on the same key comes before quit.
    try testing.expectEqualStrings("quit", attach.actions[0].name);
    try testing.expectEqualStrings("clear_prompt", attach.actions[1].name);
    try testing.expectEqualStrings("ctrl+c", attach.actions[1].keys[0]);
    const suspends = for (attach.actions) |action| {
        if (std.mem.eql(u8, action.name, "suspend")) break action;
    } else return error.TestUnexpectedResult;
    try testing.expectEqualStrings("ctrl+z", suspends.keys[0]);

    try tui.attach(harness.sent.sink());
    try harness.respond(.{ .attach = .{ .model = try dupe("fake"), .cwd = try dupe("/tmp"), .options = try dupe("{\"marks\":{\"user\":\">\"},\"cursor\":{\"style\":\"block\"}}") } });
    try testing.expectEqualStrings(">", tui.view.look.user.glyph);
    try testing.expectEqual(vaxis.Cell.CursorShape.block_blink, tui.view.look.cursor);

    try tui.attach(harness.sent.sink());
    try harness.respond(.{ .attach = .{ .model = try dupe("fake"), .cwd = try dupe("/tmp"), .options = try dupe("{\"cursor\":{\"style\":\"square\"}}") } });
    try testing.expectEqualStrings("\u{25b6}", tui.view.look.user.glyph);
    const items = tui.transcript.items.items;
    try testing.expectEqualStrings("the options of the TUI: cursor.style must be \"block\", \"beam\" or \"underline\"", items[items.len - 1].notice.text);
}

test "a restart that the core refuses says why, and jig goes on" {
    var harness: Harness = undefined;
    try harness.init();
    defer harness.deinit();
    const tui = harness.tui;
    const items = &tui.transcript.items;

    try testing.expect(try tui.handle(restart_key));
    try tui.editor.insert("later");
    try testing.expect(try tui.handle(.{ .key_press = .{ .codepoint = vaxis.Key.enter } }));
    try testing.expectEqual(0, harness.sent.count(.submit));
    try harness.respond(.{ .err = .busy });
    try testing.expectEqualStrings("the agent is busy; try again", items.items[items.items.len - 1].notice.text);
    try testing.expect(try tui.handle(.{ .key_press = .{ .codepoint = vaxis.Key.enter } }));
    try testing.expectEqual(1, harness.sent.count(.submit));
    try testing.expect(try tui.handle(restart_key));
    try harness.respond(.{ .err = .not_primary });
    try testing.expectEqualStrings("only the primary UI of the session can do that", items.items[items.items.len - 1].notice.text);
    try testing.expect(tui.outcome != .restart);
}

test "a replay takes the place of the transcript and shows each prompt" {
    var harness: Harness = undefined;
    try harness.init();
    defer harness.deinit();
    const tui = harness.tui;
    try harness.apply(.{ .text_delta = try dupe("old") });

    try harness.apply(.replay_start);
    try testing.expectEqual(0, tui.transcript.items.items.len);
    try harness.apply(.{ .user_message = try dupe("go") });
    try harness.apply(.{ .text_delta = try dupe("done") });
    try harness.apply(.{ .user_message = try dupe("more") });
    try testing.expect(!tui.wantsFrame());
    try harness.key(vaxis.Key.down);
    try testing.expect(!tui.wantsFrame());
    try harness.apply(.replay_end);
    try testing.expect(tui.wantsFrame());

    const items = tui.transcript.items.items;
    try testing.expectEqual(3, items.len);
    try testing.expectEqualStrings("go", items[0].user);
    try testing.expectEqualStrings("done", items[1].assistant.items);
    try testing.expectEqualStrings("more", items[2].user);
}

test "a replay brings back the prompts that wait and the run that goes on" {
    var harness: Harness = undefined;
    try harness.init();
    defer harness.deinit();
    const tui = harness.tui;
    try tui.editor.insert("stale");
    try harness.key(vaxis.Key.enter);
    try harness.respond(.ok);
    try tui.editor.insert("draft");

    try harness.apply(.replay_start);
    try harness.apply(.{ .user_message = try dupe("go") });
    try harness.apply(.{ .text_delta = try dupe("par") });
    try harness.apply(.{ .queued_prompt = try dupe("next") });
    try harness.apply(.agent_start);
    try harness.apply(.replay_end);

    try testing.expectEqual(1, tui.queued.items.len);
    try testing.expectEqualStrings("next", tui.queued.items[0]);
    try testing.expect(tui.view.working);
    try testing.expectEqualStrings("draft", tui.editor.slice());
    try harness.apply(.prompt_start);
    const items = tui.transcript.items.items;
    try testing.expectEqual(3, items.len);
    try testing.expectEqualStrings("next", items[2].user);
}

test "a response answers the request with its id, in any order, and an unknown id changes nothing" {
    var harness: Harness = undefined;
    try harness.init();
    defer harness.deinit();
    const tui = harness.tui;
    try harness.apply(.agent_start);
    try tui.editor.insert("a");
    try harness.key(vaxis.Key.enter);
    try tui.editor.insert("b");
    try harness.key(vaxis.Key.enter);
    const requests = harness.sent.requests.items;

    try harness.apply(.{ .response = .{ .id = requests[2].id, .outcome = .{ .err = .{ .code = .refused } } } });
    try harness.apply(.{ .response = .{ .id = 999, .outcome = .{ .result = .submit } } });
    try harness.apply(.{ .response = .{ .id = requests[1].id, .outcome = .{ .result = .submit } } });

    try testing.expectEqualStrings("b", tui.editor.slice());
    try testing.expectEqual(1, tui.queued.items.len);
    try testing.expectEqualStrings("a", tui.queued.items[0]);
    try testing.expectEqual(0, tui.pending.items.len);
}

test "a result the UI could not read fails its request" {
    var harness: Harness = undefined;
    try harness.init();
    defer harness.deinit();
    const tui = harness.tui;
    try tui.editor.insert("a");
    try harness.key(vaxis.Key.enter);

    try harness.respond(.{ .err = .unreadable });

    try testing.expectEqualStrings("a", tui.editor.slice());
    try testing.expectEqual(0, tui.pending.items.len);
}

test "an attach after a detach asks for a replay, and the detach closes the overlays" {
    var harness: Harness = undefined;
    try harness.init();
    defer harness.deinit();
    const tui = harness.tui;
    try harness.apply(try overlayOpen(5, &.{
        .{ .kind = .box, .children = 1, .title = "Model" },
        .{ .kind = .list, .items = &.{.{ .label = "one" }}, .filter = true },
    }));

    try tui.loop.queue.push(.{ .core = .{ .response = .{ .id = tui.next_id, .outcome = .{ .result = .detach } } } });
    tui.detach();
    try testing.expect(tui.overlays.isEmpty());
    try tui.attach(harness.sent.sink());

    const requests = harness.sent.requests.items;
    try testing.expect(requests[requests.len - 1].method.attach.replay);
}

test "detach frees the core messages that arrive before its response" {
    var harness: Harness = undefined;
    try harness.init();
    defer harness.deinit();
    const tui = harness.tui;

    try tui.loop.queue.push(.{ .core = .{ .text_delta = try dupe("late") } });
    try tui.loop.queue.push(.{ .core = .{ .response = .{ .id = tui.next_id, .outcome = .{ .result = .detach } } } });
    try tui.loop.queue.push(.{ .core = .{ .text_delta = try dupe("after") } });
    tui.detach();

    try testing.expectEqual(1, harness.sent.count(.detach));
    try testing.expectEqual(@as(usize, 0), tui.transcript.items.items.len);
    const left = try tui.loop.queue.pop();
    try testing.expectEqualStrings("after", left.core.text_delta);
    left.core.deinit(testing.allocator);
}

test "prompts that come back while a detach waits go to the editor" {
    var harness: Harness = undefined;
    try harness.init();
    defer harness.deinit();
    const tui = harness.tui;
    try tui.editor.insert("draft");

    try tui.loop.queue.push(.{ .core = .{ .prompts_returned = .{ .count = 1, .text = try dupe("two") } } });
    try tui.loop.queue.push(.{ .core = .{ .response = .{ .id = tui.next_id, .outcome = .{ .result = .detach } } } });
    tui.detach();

    try testing.expectEqualStrings("two\n\ndraft", tui.editor.slice());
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
        .name = try testing.allocator.dupe(u8, "bash"),
        .call = try .init(testing.allocator, &.{.{ .text = "ls" }}),
        .summary = try .init(testing.allocator, &.{.{ .text = "0.01s" }}),
        .expanded = try .init(testing.allocator, &.{.{ .text = "out" }}),
    } });
}

test "the TUI tells the terminal whether it works, waits for an answer, failed or finished unseen" {
    var harness: Harness = undefined;
    try harness.init();
    defer harness.deinit();
    const tui = harness.tui;
    try testing.expectEqual(ProgramStatus.State.idle, tui.programStatus().state);

    try harness.apply(.agent_start);
    try testing.expectEqual(ProgramStatus.State.working, tui.programStatus().state);
    try harness.apply(.{ .activity = .{ .text = try testing.allocator.dupe(u8, "Reading tests"), .progress = 40 } });
    try testing.expect(Tui.sameStatus(tui.programStatus(), .{ .state = .working, .msg = "Reading tests", .progress = 40 }));
    try harness.apply(.{ .activity = null });
    try harness.apply(try overlayOpen(5, &.{ .{ .kind = .box, .children = 1 }, .{ .kind = .text } }));
    try testing.expect(Tui.sameStatus(tui.programStatus(), .{ .state = .blocked, .kind = .question }));
    try harness.apply(.{ .overlay_close = 5 });
    try testing.expectEqual(ProgramStatus.State.working, tui.programStatus().state);

    try harness.apply(.{ .notice = .{ .kind = .err, .text = try testing.allocator.dupe(u8, "rate limited\nretry later") } });
    try harness.apply(.agent_end);
    try testing.expect(Tui.sameStatus(tui.programStatus(), .{ .state = .@"error", .msg = "rate limited" }));

    try harness.apply(.agent_start);
    try harness.apply(.{ .notice = .{ .kind = .interrupted, .text = try testing.allocator.dupe(u8, "interrupted") } });
    try harness.apply(.agent_end);
    try testing.expectEqual(ProgramStatus.State.idle, tui.programStatus().state);

    try testing.expect(try tui.handle(.focus_out));
    try harness.apply(.agent_start);
    try harness.apply(.agent_end);
    try testing.expectEqual(ProgramStatus.State.done, tui.programStatus().state);
    try testing.expect(try tui.handle(.focus_in));
    try testing.expectEqual(ProgramStatus.State.idle, tui.programStatus().state);
}

test "a status with a long message goes to the terminal once" {
    var harness: Harness = undefined;
    try harness.init();
    defer harness.deinit();
    const tui = harness.tui;
    try harness.apply(.agent_start);
    const long = try testing.allocator.alloc(u8, 300);
    @memset(long, 'x');
    try harness.apply(.{ .notice = .{ .kind = .err, .text = long } });
    try harness.apply(.agent_end);

    try testing.expect(tui.nextStatus() != null);
    try testing.expect(tui.nextStatus() == null);
}

fn click(tui: *Tui, row: i16, col: i16) !void {
    try testing.expect(try tui.handle(.{ .mouse = .{ .col = col, .row = row, .button = .left, .mods = .{}, .type = .press } }));
    try testing.expect(try tui.handle(.{ .mouse = .{ .col = col, .row = row, .button = .left, .mods = .{}, .type = .release } }));
}

test "a click on the first row of a tool call opens or closes it, and a click or a drag in its output does not" {
    const tui = try Tui.init(testing.allocator, testing.io);
    defer tui.deinit();
    try appendTool(tui);
    var screen: Fixture = undefined;
    try screen.init(12, 40);
    defer screen.deinit();
    try tui.draw(screen.win);

    try click(tui, 0, 2);
    try testing.expect(tui.dirty);
    try testing.expect(tui.transcript.items.items[0].tool.open);
    try tui.draw(screen.win);

    try testing.expect(try tui.handle(.{ .mouse = .{ .col = 4, .row = 1, .button = .left, .mods = .{}, .type = .press } }));
    try testing.expect(try tui.handle(.{ .mouse = .{ .col = 6, .row = 1, .button = .left, .mods = .{}, .type = .drag } }));
    try testing.expect(try tui.handle(.{ .mouse = .{ .col = 6, .row = 1, .button = .left, .mods = .{}, .type = .release } }));
    try testing.expect(tui.transcript.items.items[0].tool.open);
    try testing.expect(tui.view.selection != null);
    try tui.draw(screen.win);

    // The first click only clears the selection.
    try click(tui, 1, 4);
    try testing.expect(tui.view.selection == null);
    try tui.draw(screen.win);
    try click(tui, 1, 5);
    try testing.expect(tui.transcript.items.items[0].tool.open);
    try tui.draw(screen.win);

    try click(tui, 0, 2);
    try testing.expect(!tui.transcript.items.items[0].tool.open);
}

fn modClick(tui: *Tui, row: i16, col: i16, mods: vaxis.Mouse.Modifiers) !void {
    try testing.expect(try tui.handle(.{ .mouse = .{ .col = col, .row = row, .button = .left, .mods = mods, .type = .press } }));
    try testing.expect(try tui.handle(.{ .mouse = .{ .col = col, .row = row, .button = .left, .mods = mods, .type = .release } }));
}

test "a click with ctrl or alt held opens or closes a tool call from any of its rows" {
    const tui = try Tui.init(testing.allocator, testing.io);
    defer tui.deinit();
    try appendTool(tui);
    tui.transcript.items.items[0].tool.open = true;
    var screen: Fixture = undefined;
    try screen.init(12, 40);
    defer screen.deinit();
    try tui.draw(screen.win);

    try modClick(tui, 1, 4, .{ .ctrl = true });
    try testing.expect(!tui.transcript.items.items[0].tool.open);
    try testing.expect(tui.view.selection == null);
    try tui.draw(screen.win);

    try modClick(tui, 0, 4, .{ .alt = true });
    try testing.expect(tui.transcript.items.items[0].tool.open);
}

test "a drag with ctrl held gives each tool call it moves over the state that the first one took" {
    const tui = try Tui.init(testing.allocator, testing.io);
    defer tui.deinit();
    try appendCall(tui, "a", "read", "a.zig");
    try appendCall(tui, "b", "read", "b.zig");
    try appendCall(tui, "c", "read", "c.zig");
    const items = tui.transcript.items.items;
    items[1].tool.open = true;
    var screen: Fixture = undefined;
    try screen.init(12, 40);
    defer screen.deinit();
    try tui.draw(screen.win);

    // a; b and the box of its output; c
    const held: vaxis.Mouse.Modifiers = .{ .ctrl = true };
    try testing.expect(try tui.handle(.{ .mouse = .{ .col = 2, .row = 0, .button = .left, .mods = held, .type = .press } }));
    try testing.expect(items[0].tool.open);
    try tui.draw(screen.win);
    // a and its box; b and its box; c
    try testing.expect(try tui.handle(.{ .mouse = .{ .col = 2, .row = 4, .button = .left, .mods = held, .type = .drag } }));
    try testing.expect(items[1].tool.open);
    try tui.draw(screen.win);
    try testing.expect(try tui.handle(.{ .mouse = .{ .col = 2, .row = 8, .button = .left, .mods = held, .type = .drag } }));
    try testing.expect(items[2].tool.open);
    try tui.draw(screen.win);
    try testing.expect(try tui.handle(.{ .mouse = .{ .col = 2, .row = 8, .button = .left, .mods = held, .type = .release } }));
    for (items) |item| try testing.expect(item.tool.open);
    try testing.expect(tui.view.selection == null);
}

fn appendCall(tui: *Tui, id: []const u8, name: []const u8, call: []const u8) !void {
    try tui.transcript.items.append(testing.allocator, .{ .tool = .{
        .id = try testing.allocator.dupe(u8, id),
        .state = .ok,
        .name = try testing.allocator.dupe(u8, name),
        .call = try .init(testing.allocator, &.{.{ .text = call }}),
        .expanded = try .init(testing.allocator, &.{.{ .text = "out" }}),
    } });
}

test "the wheel keeps a selection, and a key clears it" {
    const tui = try Tui.init(testing.allocator, testing.io);
    defer tui.deinit();
    try appendTool(tui);
    tui.transcript.items.items[0].tool.open = true;
    var screen: Fixture = undefined;
    try screen.init(12, 40);
    defer screen.deinit();
    try tui.draw(screen.win);

    try testing.expect(try tui.handle(.{ .mouse = .{ .col = 4, .row = 1, .button = .left, .mods = .{}, .type = .press } }));
    try testing.expect(try tui.handle(.{ .mouse = .{ .col = 6, .row = 1, .button = .left, .mods = .{}, .type = .drag } }));
    try testing.expect(try tui.handle(.{ .mouse = .{ .col = 6, .row = 1, .button = .wheel_up, .mods = .{}, .type = .press } }));
    try testing.expect(tui.view.selection != null);

    try testing.expect(try tui.handle(.{ .key_press = .{ .codepoint = 'x' } }));
    try testing.expect(tui.view.selection == null);
}

test "the pointer is a hand over what a click opens, a text cursor over text, and the arrow elsewhere" {
    const tui = try Tui.init(testing.allocator, testing.io);
    defer tui.deinit();
    try appendTool(tui);
    tui.transcript.items.items[0].tool.open = true;
    var screen: Fixture = undefined;
    try screen.init(12, 40);
    defer screen.deinit();
    try tui.draw(screen.win);

    const cases = [_]struct { i16, i16, vaxis.Mouse.Shape }{
        .{ 0, 2, .pointer },
        .{ 1, 4, .text },
        // The footer, then the prompt.
        .{ 11, 4, .default },
        .{ 9, 4, .text },
    };
    for (cases) |case| {
        try testing.expect(try tui.handle(.{ .mouse = .{ .row = case[0], .col = case[1], .button = .none, .mods = .{}, .type = .motion } }));
        try testing.expectEqual(case[2], tui.mouse_shape);
        // A frame sends the new shape.
        try testing.expect(tui.dirty);
        try tui.draw(screen.win);
    }
    // Motion that keeps the shape needs no frame.
    try testing.expect(try tui.handle(.{ .mouse = .{ .row = 9, .col = 6, .button = .none, .mods = .{}, .type = .motion } }));
    try testing.expect(!tui.dirty);
}

test "a drag of the scrollbar's thumb scrolls the transcript and stops it following" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const tui = try Tui.init(testing.allocator, testing.io);
    defer tui.deinit();
    for (0..30) |index| {
        const text = try std.fmt.allocPrint(testing.allocator, "reply {d}", .{index});
        try tui.transcript.items.append(testing.allocator, .{ .assistant = .fromOwnedSlice(text) });
    }
    var screen: Fixture = undefined;
    try screen.init(12, 40);
    defer screen.deinit();
    try tui.draw(screen.win);
    const thumb: i16 = @intCast(tui.view.bars.vertical_thumb_top_row);
    try testing.expect(thumb > 0);

    for ([_]vaxis.Mouse{
        .{ .col = 39, .row = thumb, .button = .left, .mods = .{}, .type = .press },
        .{ .col = 39, .row = 0, .button = .left, .mods = .{}, .type = .drag },
        .{ .col = 39, .row = 0, .button = .left, .mods = .{}, .type = .release },
    }) |mouse| {
        try testing.expect(try tui.handle(.{ .mouse = mouse }));
        if (tui.dirty) try tui.draw(screen.win);
    }
    try testing.expect(!tui.view.follow);
    try testing.expect(std.mem.startsWith(u8, try screen.row(0, arena), "\u{25b6} reply 0"));
}

test "the wheel scrolls the transcript" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const tui = try Tui.init(testing.allocator, testing.io);
    defer tui.deinit();
    // Two spaces end a line in Markdown.
    const lines = "0  \n1  \n2  \n3  \n4  \n5  \n6  \n7  \n8  \n9  \n10  \n11  \n12  \n13  \n14  \n15";
    try tui.transcript.items.append(testing.allocator, .{ .assistant = .fromOwnedSlice(try testing.allocator.dupe(u8, lines)) });
    var screen: Fixture = undefined;
    try screen.init(12, 40);
    defer screen.deinit();
    // The transcript shows seven rows above the padding and the prompt.
    try tui.draw(screen.win);
    try testing.expect(std.mem.startsWith(u8, try screen.row(0, arena), "  9 "));

    try testing.expect(try tui.handle(.{ .mouse = .{ .col = 2, .row = 1, .button = .wheel_up, .mods = .{}, .type = .press } }));
    try testing.expect(tui.dirty);
    try tui.draw(screen.win);
    try testing.expect(std.mem.startsWith(u8, try screen.row(0, arena), "  6 "));

    try testing.expect(try tui.handle(.{ .mouse = .{ .col = 2, .row = 1, .button = .wheel_down, .mods = .{}, .type = .press } }));
    try tui.draw(screen.win);
    try testing.expect(std.mem.startsWith(u8, try screen.row(0, arena), "  9 "));
}

test "a turn of the wheel scrolls what it started on: an open call that can move, or else the transcript" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const tui = try Tui.init(testing.allocator, testing.io);
    defer tui.deinit();
    var look = tui.view.look;
    look.open_call_rows = 4;
    tui.view.setLook(look);
    const lines = "0  \n1  \n2  \n3  \n4  \n5  \n6  \n7  \n8  \n9  \n10  \n11  \n12  \n13  \n14  \n15";
    try tui.transcript.items.append(testing.allocator, .{ .assistant = .fromOwnedSlice(try testing.allocator.dupe(u8, lines)) });
    try tui.transcript.items.append(testing.allocator, .{ .tool = .{
        .id = try testing.allocator.dupe(u8, "call"),
        .name = try testing.allocator.dupe(u8, "bash"),
        .state = .ok,
        .call = try .init(testing.allocator, &.{.{ .text = "seq 10" }}),
        .expanded = try .init(testing.allocator, &.{.{ .text = "1\n2\n3\n4\n5\n6\n7\n8\n9\n10" }}),
        .open = true,
    } });
    var screen: Fixture = undefined;
    try screen.init(14, 40);
    defer screen.deinit();
    // The reply ends at the top, and the four rows of the call fill rows 4 to 7.
    try tui.draw(screen.win);
    try testing.expect(std.mem.startsWith(u8, try screen.row(4, arena), "  \u{2502} 1 "));

    // Each turn of the wheel is a list of steps that come close together.
    const turns = [_][]const struct { vaxis.Mouse.Button, []const u8, []const u8 }{
        &.{
            .{ .wheel_down, "  15 ", "  \u{2502} 4 " },
            .{ .wheel_down, "  15 ", "  \u{2502} 7 " },
            .{ .wheel_down, "  15 ", "  \u{2502} 7 " },
        },
        // The call reaches its top, and the transcript does not move.
        &.{
            .{ .wheel_up, "  15 ", "  \u{2502} 4 " },
            .{ .wheel_up, "  15 ", "  \u{2502} 1 " },
            .{ .wheel_up, "  15 ", "  \u{2502} 1 " },
        },
        // From its top, the transcript moves for the rest of the turn.
        &.{
            .{ .wheel_up, "  12 ", "" },
            .{ .wheel_up, "  9 ", "" },
        },
    };
    for (turns) |turn| {
        if (tui.wheel) |*wheel| wheel.at_ms -= Tui.Wheel.gap_ms + 1;
        for (turn) |step| {
            try testing.expect(try tui.handle(.{ .mouse = .{ .col = 4, .row = 4, .button = step[0], .mods = .{}, .type = .press } }));
            try tui.draw(screen.win);
            try testing.expect(std.mem.startsWith(u8, try screen.row(0, arena), step[1]));
            try testing.expect(std.mem.startsWith(u8, try screen.row(4, arena), step[2]));
        }
    }

    // Starting a wheel_down turn from the bottom of an open call scrolls the transcript, not the call.
    tui.transcript.items.items[1].tool.scroll = 6;
    try tui.draw(screen.win);
    if (tui.wheel) |*wheel| wheel.at_ms -= Tui.Wheel.gap_ms + 1;
    try testing.expect(try tui.handle(.{ .mouse = .{ .col = 4, .row = 4, .button = .wheel_down, .mods = .{}, .type = .press } }));
    try tui.draw(screen.win);
    try testing.expect(std.mem.startsWith(u8, try screen.row(0, arena), "  12 "));
    try testing.expectEqual(@as(u32, 6), tui.transcript.items.items[1].tool.scroll);

    // A running call follows the end of its output. A turn up stops that, and a
    // turn down to the end follows the end again.
    const tool = &tui.transcript.items.items[1].tool;
    tool.state = .running;
    tool.output = .fromOwnedSlice(try testing.allocator.dupe(u8, "1\n2\n3\n4\n5\n6\n7\n8\n9\n10\n"));
    tool.scroll = std.math.maxInt(u32);
    tui.view.toBottom();
    try tui.draw(screen.win);
    try testing.expect(std.mem.startsWith(u8, try screen.row(4, arena), "  \u{2502} 7 "));
    for ([_]struct { vaxis.Mouse.Button, []const u8, u32 }{
        .{ .wheel_up, "  \u{2502} 4 ", 3 },
        .{ .wheel_down, "  \u{2502} 7 ", std.math.maxInt(u32) },
    }) |step| {
        tui.wheel = null;
        try testing.expect(try tui.handle(.{ .mouse = .{ .col = 4, .row = 4, .button = step[0], .mods = .{}, .type = .press } }));
        try tui.draw(screen.win);
        try testing.expect(std.mem.startsWith(u8, try screen.row(4, arena), step[1]));
        try testing.expectEqual(step[2], tool.scroll);
    }
}

test "a click on the icon of an open call shows all its rows, and a second click shows its limit again" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const tui = try Tui.init(testing.allocator, testing.io);
    defer tui.deinit();
    var look = tui.view.look;
    look.open_call_rows = 4;
    tui.view.setLook(look);
    try tui.transcript.items.append(testing.allocator, .{ .tool = .{
        .id = try testing.allocator.dupe(u8, "call"),
        .name = try testing.allocator.dupe(u8, "bash"),
        .state = .ok,
        .call = try .init(testing.allocator, &.{.{ .text = "seq 6" }}),
        .expanded = try .init(testing.allocator, &.{.{ .text = "1\n2\n3\n4\n5\n6" }}),
        .open = true,
    } });
    var screen: Fixture = undefined;
    try screen.init(16, 40);
    defer screen.deinit();
    for ([_]bool{ true, false }) |full| {
        try tui.draw(screen.win);
        const row: i16 = for (0..16) |row| {
            if (std.mem.indexOf(u8, try screen.row(@intCast(row), arena), "seq 6") != null) break @intCast(row);
        } else return error.TestUnexpectedResult;
        for ([_]vaxis.Mouse.Type{ .press, .release }) |kind| {
            _ = try tui.handle(.{ .mouse = .{ .col = 16, .row = row, .button = .left, .mods = .{}, .type = kind } });
        }
        try testing.expect(tui.transcript.items.items[0].tool.open);
        try testing.expectEqual(full, tui.transcript.items.items[0].tool.full);
    }
}

test "while a call offers an action, its key presses it, and otherwise the key goes to the editor" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    var harness: Harness = undefined;
    try harness.init();
    defer harness.deinit();
    const stop_key: Event = .{ .key_press = .{ .codepoint = 'x', .mods = .{ .alt = true } } };
    const background_key: Event = .{ .key_press = .{ .codepoint = 'b', .mods = .{ .alt = true } } };

    // No call runs: Alt+B moves the cursor a word, and Alt+X sends nothing.
    try harness.tui.editor.insert("one two");
    try testing.expect(try harness.tui.handle(background_key));
    try harness.tui.editor.insert("X");
    try testing.expectEqualStrings("one Xtwo", harness.tui.editor.slice());
    try testing.expect(try harness.tui.handle(stop_key));
    try testing.expectEqual(@as(usize, 0), harness.sent.count(.press));

    try harness.allow(&.{ "bash.stop", "bash.background", "interrupt" });
    try testing.expect(try harness.tui.handle(background_key));
    try harness.respond(.ok);
    try testing.expect(try harness.tui.handle(stop_key));
    try harness.respond(.{ .err = .unknown_action });
    try testing.expectEqualStrings("one Xtwo", harness.tui.editor.slice());
    try testing.expectEqualDeep(@as([]const []const u8, &.{ "bash.background", "bash.stop" }), try harness.pressed(arena_state.allocator()));
    try testing.expectEqual(@as(usize, 0), harness.tui.transcript.items.items.len);
}
