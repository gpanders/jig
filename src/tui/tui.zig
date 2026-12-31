const std = @import("std");
const testing = std.testing;

const vaxis = @import("vaxis");
const ProgramStatus = vaxis.Vaxis.ProgramStatus;
const vxfw = vaxis.vxfw;

const Locked = @import("../base/locked.zig").Locked;
const owned = @import("../base/owned.zig");
const paths = @import("../base/paths.zig");
const termios = @import("../base/termios.zig");
const trace = @import("../base/trace.zig");
const tripwire = @import("../base/tripwire.zig");
const actions = @import("../protocol/actions.zig");
const attachments = @import("../protocol/attachments.zig");
const content = @import("../protocol/content.zig");
const dialogs_ui = @import("../protocol/dialog.zig");
const meter = @import("../protocol/meter.zig");
const protocol = @import("../protocol/protocol.zig");
const ui_status = @import("../protocol/status.zig");
const session_list = @import("../session/list.zig");
const helpers = @import("../testing.zig");
const chrome = @import("chrome.zig");
const clipboard = @import("clipboard.zig");
const completion = @import("completion.zig");
const Conversions = @import("Conversions.zig");
const editors = @import("editor.zig");
const Feed = @import("Feed.zig");
const folding = @import("folds.zig");
const ui_icons = @import("icons.zig");
const images = @import("images.zig");
const Keymap = @import("Keymap.zig");
const keys = @import("keys.zig");
const layout = @import("layout.zig");
const mermaid_canvas = @import("mermaid/canvas.zig");
const tui_options = @import("options.zig");
const Pane = @import("Pane.zig");
const searching = @import("search.zig");
const ui_spinner = @import("spinner.zig");
const syntax = @import("text/syntax.zig");
const transcripts = @import("transcript.zig");
const dialog_view = @import("view/dialog.zig");
const Dialogs = dialog_view.Dialogs;
const gutters = @import("view/gutter.zig");
const Info = @import("view/Info.zig");
const View = @import("view/root.zig").View;
const row_view = @import("view/row.zig");
const Screen = @import("view/Screen.zig");
const selections = @import("view/selection.zig");
const Fixture = @import("view/testing.zig").Fixture;
const view_theme = @import("view/theme.zig");
const view_tool = @import("view/tool.zig");
const transcript_view = @import("view/transcript.zig");
const Workspace = @import("Workspace.zig");

pub const Event = union(enum) {
    key_press: vaxis.Key,
    mouse: vaxis.Mouse,
    winsize: vaxis.Winsize,
    /// Bracketed paste text. The TUI frees it.
    paste: []const u8,
    /// Reply to a clipboard read. The TUI frees it.
    clipboard: vaxis.clipboard.Contents,
    /// MIME types offered on an OSC 5522 paste event. The TUI frees them.
    clipboard_types: vaxis.clipboard.Types,
    /// Failed OSC 5522 clipboard read.
    clipboard_error: vaxis.clipboard.Error,
    /// The terminal's reply to an OSC 5522 clipboard write.
    clipboard_write: vaxis.clipboard.WriteStatus,
    /// Terminal RGB color report from an OSC 4/10/11 query.
    color_report: vaxis.Color.Report,
    /// Kitty graphics features confirmed after startup queries completed.
    cap_kitty_graphics_features: vaxis.graphics.kitty.Features,
    /// The terminal's reply to a kitty graphics command.
    graphics_reply: vaxis.graphics.kitty.Status,
    /// A message from the core. The TUI frees it.
    core: protocol.Delivery,
    /// The core is gone. The text is the last that it wrote about its
    /// problems. The TUI frees it.
    core_ended: []const u8,
    /// The timer of this widget expired.
    tick: vxfw.Widget,
    /// A background tree-sitter grammar finished loading.
    syntax_ready,
    focus_in,
    focus_out,
};

/// The events that concern the whole session and not one agent's transcript.
const session_events = [_]protocol.Event{
    .surface_updated,
    .surface_removed,
    .session_updated,
    .selection,
    .models,
    .dialog_opened,
    .dialog_closed,
    .agent_started,
    .agent_updated,
    .agent_removed,
    .job_started,
    .job_ended,
    .job_removed,
    .vars,
};

/// An agent's turn state, as `running`, `idle`, `activity` and `retry`
/// report it.
const AgentTurn = struct {
    /// When its turn started, in Unix milliseconds. Null while idle.
    started_ms: ?i64 = null,
    activity: ?protocol.Activity = null,
    retry: ?protocol.Retry = null,
    /// The first line of the first error of its last turn.
    failure: ?[]const u8 = null,
    /// The number of tool calls in its current or last turn.
    calls: u32 = 0,
    /// Unix milliseconds when it was last active. 0 when unknown.
    active_ms: i64 = 0,

    fn deinit(self: AgentTurn, gpa: std.mem.Allocator) void {
        owned.deinit(gpa, self);
    }
};

fn firstLine(text: []const u8) []const u8 {
    return text[0 .. std.mem.findScalar(u8, text, '\n') orelse text.len];
}

fn offeredAction(tool: *const transcripts.ToolResult, name: []const u8) ?protocol.Action {
    if (tool.state != .running) return null;
    for (tool.actions) |action| {
        if (std.mem.eql(u8, action.name, name)) return action;
    }
    return null;
}

fn offers(tool: *const transcripts.ToolResult, name: []const u8) bool {
    return offeredAction(tool, name) != null;
}

/// The one queue the TUI reads: input, core messages and timers all arrive here.
pub const Queue = @FieldType(vaxis.Loop(Event), "queue");

const UiAction = Keymap.UiAction;
const tui_actions = Keymap.tui_actions;
const own_actions = Keymap.own_actions;
const ownAction = Keymap.ownAction;

const PaletteEntry = union(enum) {
    tui: []const u8,
    core: []const u8,
    surface: []const u8,
    /// The action `name` of the running call `call_id`.
    call: struct { name: []const u8, call_id: []const u8 },
    /// The action with this name on each running call that offers it.
    all_calls: []const u8,

    fn deinit(self: PaletteEntry, gpa: std.mem.Allocator) void {
        switch (self) {
            .core, .surface, .all_calls => |name| gpa.free(name),
            .call => |call| {
                gpa.free(call.name);
                gpa.free(call.call_id);
            },
            .tui => {},
        }
    }
};

const ActionFlow = struct {
    const Target = union(enum) {
        core: []u8,
        tui: struct {
            action: UiAction,
            split: ?Tui.Split = null,
        },
    };

    target: Target,
    params: []const actions.Param,
    index: usize = 0,
    interactive: bool = true,
    collected: std.array_hash_map.String([]u8) = .empty,
    current_options: []const actions.ParamOption = &.{},
    custom_index: ?u32 = null,
    pending_options_id: ?protocol.RequestId = null,

    fn deinit(self: *ActionFlow, gpa: std.mem.Allocator) void {
        switch (self.target) {
            .core => |name| gpa.free(name),
            .tui => {},
        }
        owned.deinit(gpa, self.params);
        for (self.collected.keys(), self.collected.values()) |k, v| {
            gpa.free(k);
            gpa.free(v);
        }
        self.collected.deinit(gpa);
        owned.deinit(gpa, self.current_options);
        self.* = undefined;
    }

    fn setCurrentOptions(
        self: *ActionFlow,
        gpa: std.mem.Allocator,
        options: []const actions.ParamOption,
    ) !void {
        const copy = try owned.dupe(gpa, options);
        owned.deinit(gpa, self.current_options);
        self.current_options = copy;
    }

    fn putArg(self: *ActionFlow, gpa: std.mem.Allocator, name: []const u8, json_val: []const u8) !void {
        const owned_val = try gpa.dupe(u8, json_val);
        errdefer gpa.free(owned_val);
        if (self.collected.getPtr(name)) |slot| {
            gpa.free(slot.*);
            slot.* = owned_val;
            return;
        }
        const owned_key = try gpa.dupe(u8, name);
        errdefer gpa.free(owned_key);
        try self.collected.put(gpa, owned_key, owned_val);
    }

    fn serializeArgs(self: *const ActionFlow, arena: std.mem.Allocator) ![]const u8 {
        if (self.collected.count() == 0) return "";
        var out: std.Io.Writer.Allocating = .init(arena);
        try out.writer.writeByte('{');
        for (self.collected.keys(), self.collected.values(), 0..) |k, v, i| {
            if (i > 0) try out.writer.writeByte(',');
            try std.json.Stringify.value(k, .{}, &out.writer);
            try out.writer.writeByte(':');
            try out.writer.writeAll(v);
        }
        try out.writer.writeByte('}');
        return out.written();
    }
};

/// Outcome of handling a key in a UI action.
const KeyResult = enum {
    /// The action cannot run now, so an older binding of the key gets it.
    passed,
    handled,
    quit,
    new_session,
    switch_session,
    @"suspend",
};

/// The most requests that wait for a response at the same time.
const pending_max = 16;

/// Owns TUI state: transcript, editor, widgets, timers and terminal. Tests
/// can exercise it without calling `open` to avoid touching the terminal.
pub const Tui = struct {
    io: std.Io,
    gpa: std.mem.Allocator,
    languages: syntax.Languages,
    /// Tabs, panes, feeds, saved session layouts, and image id slots.
    workspace: Workspace = .{},
    /// The pane with the focus, kept in sync with `workspace.pane`.
    pane: *Pane,
    screen: Screen,
    timers: Timers,
    ctx: vxfw.EventContext,
    /// Whether `open` took over the terminal.
    opened: bool = false,
    /// Whether the terminal has the focus. One that does not report focus
    /// counts as having it.
    focused: bool = true,
    /// True after a turn finishes cleanly until user input or the next turn.
    done: bool = false,
    /// Last reported terminal status and its message buffer.
    reported: ?ProgramStatus = null,
    reported_msg: [256]u8 = undefined,
    /// Queued desktop/terminal notifications to flush on the main loop.
    pending_alerts: std.ArrayList(protocol.Notice.Alert) = .empty,
    /// Persistent surfaces in the current session, in creation order.
    surfaces: std.ArrayList(protocol.Surface) = .empty,
    /// Surface views last sent to the core, keyed by surface id.
    reported_surface_views: std.ArrayList(ReportedSurfaceViews) = .empty,
    /// The shape of the mouse pointer, which the next frame sends.
    mouse_shape: vaxis.Mouse.Shape = .default,
    /// Active wheel scroll target, held until wheel events pause.
    wheel: ?Wheel = null,
    /// Active mouse drag on a tab in the tab bar.
    tab_drag: ?TabDrag = null,
    /// Target split when the agent picker opens a new tab instead of replacing the current pane.
    agent_picker_split: ?Split = null,
    search: searching.State,
    /// The last pressed split separator, for double-click equalize.
    split_press: ?SplitPress = null,
    /// The most bytes of history that each transcript keeps loaded.
    max_loaded_bytes: usize = 16 * 1024 * 1024,
    /// True when state changed since the last rendered frame.
    dirty: bool = true,
    /// True when an interactive or non-streaming event should render without waiting for the 60fps window.
    urgent_frame: bool = true,
    /// Awake clock timestamp in nanoseconds when the last frame was rendered, or 0 before the first frame.
    last_frame_ns: i96 = 0,
    /// Awake clock deadline until which uncached large PNG uploads are deferred while scrolling.
    image_settle_until_ns: i96 = 0,
    /// Terminal columns, from the last resize.
    width: u16 = 0,
    /// Terminal rows, from the last resize.
    height: u16 = 0,
    session: ?protocol.Session = null,
    /// The user's home directory, which shortens the paths that the TUI shows.
    home: ?[]const u8 = null,
    /// Optional XDG_DATA_HOME directory used for default grammar lookup.
    /// Arena owning `view.look` strings.
    look_arena: std.heap.ArenaAllocator,
    /// Arena owning `options` strings and slices.
    options_arena: std.heap.ArenaAllocator,
    /// Most recent options received from the core.
    options: tui_options.Options = .{},
    /// The JSON text of each value that the core published, by name.
    vars: Feed.Vars = .empty,
    /// Attachment provider metadata advertised by the core.
    attachment_providers: []const attachments.AttachmentProvider = &.{},
    /// Arena owning TUI-generated footer and editor borders.
    chrome_arena: std.heap.ArenaAllocator,
    /// The dialogs that the core and the TUI opened.
    dialogs: Dialogs,
    info: Info,
    /// The toast that shows over the focused transcript.
    toast: ?View.Toast = null,
    toast_buffer: [toast_buffer_len]u8 = undefined,
    toast_fade: vxfw.Fade = .{
        .child = undefined,
        .onHidden = onToastHidden,
    },
    toast_due: std.Io.Timestamp = .{ .nanoseconds = 0 },
    icons: ui_icons.Icons,
    diagrams: mermaid_canvas.Cache,
    /// The converted forms of code blocks.
    conversions: Conversions,
    retired_images: std.ArrayList(u32) = .empty,
    /// Where the TUI sends its requests. `attach` sets it.
    core: protocol.Sink(protocol.Request, .blocking) = undefined,
    attached: bool = false,
    /// Whether the core of the last `attach` answered it.
    core_answered: bool = false,
    /// The id of the `restart` that the core did not answer yet.
    restart_id: ?protocol.RequestId = null,
    /// Non-null while the core latched a restart for its next safe point.
    restart_state: std.meta.Tag(protocol.RestartPending) = .none,
    restart_reason: ?[]u8 = null,
    /// Why the last core ended, shown again after the replay of the next core.
    ended_notice: ?[]const u8 = null,
    /// Exit detail reported when the last core terminated.
    end_reason: ?[]const u8 = null,
    /// Key bindings, mode stack, pending sequences, and hint state.
    keymap: Keymap = .{},
    /// Action targets matching each open command palette item.
    palette_entries: std.ArrayList(PaletteEntry) = .empty,
    /// Sessions shown by the open session picker.
    session_choices: []const session_list.Entry = &.{},
    /// Provider that lists saved and live sessions for the picker.
    sessions: ?SessionProvider = null,
    /// Target chosen from the session picker when `outcome == .switch_session`.
    switch_target: ?SwitchTarget = null,
    /// The child agents that run, each after the agent that started it.
    agents: std.ArrayList(protocol.Agent) = .empty,
    /// The turn state of each agent that reported one, by agent id. Owned.
    turns: std.array_hash_map.String(AgentTurn) = .empty,
    /// Background jobs in the session (running and ended), oldest first.
    jobs: std.ArrayList(protocol.Job) = .empty,
    /// Selected index in the ordered jobs list while `jobs` mode is active.
    jobs_selected: usize = 0,
    /// Milliseconds a running job must last before appearing in the automatic strip.
    jobs_delay_ms: i64 = 200,
    /// The choices that the open agent picker shows. Owned.
    agent_choices: []const AgentChoice = &.{},
    /// Active multi-step parameter collection flow for a core, extension, or UI action.
    action_flow: ?ActionFlow = null,
    sessions_all: bool = false,
    /// Why `handle` last returned false.
    outcome: Outcome = .quit,
    next_id: protocol.RequestId = 0,
    /// Requests without a response, in the order the core answers them.
    pending: std.ArrayList(Pending),
    pending_buffer: [pending_max]Pending = undefined,
    /// Requests that wait for a free slot in `pending`, oldest first. Owned.
    backlog: std.ArrayList(protocol.Request.Method) = .empty,
    tty_buffer: [65536]u8 = undefined,
    tty: vaxis.Tty = undefined,
    vx: vaxis.Vaxis = undefined,
    /// Event loop and queue for terminal input, core messages, and timers.
    loop: vaxis.Loop(Event),
    env_map: ?*const std.process.Environ.Map = null,
    signal_resize: bool = false,
    /// Last OSC 2 title written to the terminal. Owned.
    window_title: ?[]u8 = null,
    /// Terminal RGB palette discovered via OSC 4/10/11 color reports.
    palette: vaxis.Palette = .{},
    /// Whether the terminal can still report colors that the TUI requested.
    colors_pending: bool = false,

    const max_editor_bytes: usize = 16 * 1024 * 1024;
    const palette_kinds: [18]vaxis.Color.Kind = blk: {
        var kinds: [18]vaxis.Color.Kind = undefined;
        kinds[0] = .bg;
        kinds[1] = .fg;
        for (0..16) |idx| kinds[idx + 2] = .{ .index = @intCast(idx) };
        break :blk kinds;
    };

    const init_tw = tripwire.Module(enum {
        apply_bindings,
    }, error{OutOfMemory});

    const submit_tw = tripwire.Module(enum {
        notify_busy,
    }, error{OutOfMemory});

    const run_action_tw = tripwire.Module(enum {
        notify_busy,
    }, error{OutOfMemory});

    const open_pane_tw = tripwire.Module(enum {
        focus,
        notify_refused,
    }, error{OutOfMemory});

    /// Allocates the TUI with `gpa`. `deinit` frees it.
    pub fn init(gpa: std.mem.Allocator, io: std.Io) !*Tui {
        const self = initSelf: {
            var languages = try initLanguages(gpa, io);
            errdefer languages.deinit();
            const tui = try gpa.create(Tui);
            tui.* = .{
                .io = io,
                .gpa = gpa,
                .languages = languages,
                .pane = undefined,
                .screen = .init(gpa, io),
                .look_arena = .init(gpa),
                .options_arena = .init(gpa),
                .chrome_arena = .init(gpa),
                .search = .init(gpa),
                .dialogs = .init(gpa),
                .info = .init(gpa),
                .icons = .init(gpa),
                .diagrams = .init(gpa),
                .conversions = .init(gpa),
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
                .pending = .initBuffer(&tui.pending_buffer),
            };
            break :initSelf tui;
        };
        errdefer self.deinit();
        try self.openRootPane();
        try init_tw.check(.apply_bindings);
        try self.applyBindings(&tui_options.default_keys, false);
        return self;
    }

    fn openRootPane(self: *Tui) !void {
        try self.workspace.initRoot(self.gpa, self.io, &self.languages);
        self.pane = self.workspace.pane;
    }

    fn initLanguages(gpa: std.mem.Allocator, io: std.Io) std.mem.Allocator.Error!syntax.Languages {
        var arena_state: std.heap.ArenaAllocator = .init(gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        var exe_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
        if (std.process.executablePath(io, &exe_buf)) |len| {
            if (try syntax.Languages.defaultDir(arena, io, exe_buf[0..len])) |dir| {
                return syntax.Languages.init(gpa, io, &.{dir});
            }
        } else |_| {}
        return syntax.Languages.init(gpa, io, &.{});
    }

    fn reloadLanguages(self: *Tui, configured: []const []const u8) std.mem.Allocator.Error!void {
        var arena_state: std.heap.ArenaAllocator = .init(self.gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();

        var dirs: std.ArrayList([]const u8) = .empty;
        if (configured.len > 0) {
            for (configured) |raw| {
                if (std.mem.startsWith(u8, raw, "~/")) {
                    if (self.home) |home| {
                        try dirs.append(arena, try std.Io.Dir.path.join(arena, &.{ home, raw[2..] }));
                        continue;
                    }
                }
                try dirs.append(arena, raw);
            }
        } else if (self.env_map) |env_map| {
            if (paths.dataDir(arena, env_map)) |data| {
                try dirs.append(arena, try std.Io.Dir.path.join(arena, &.{ data, "grammars" }));
            } else |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.NoHome => {},
            }
        }

        var exe_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
        if (std.process.executablePath(self.io, &exe_buf)) |len| {
            if (try syntax.Languages.defaultDir(arena, self.io, exe_buf[0..len])) |dir| {
                try dirs.append(arena, dir);
            }
        } else |_| {}

        if (self.languages.sameDirs(dirs.items)) return;
        const next: syntax.Languages = try .init(self.gpa, self.io, dirs.items);
        self.languages.deinit();
        self.languages = next;
        if (self.opened) {
            self.languages.enableAsync(.{ .ctx = self, .call = postSyntaxReady });
        }
        self.workspace.setLanguages(&self.languages);
    }

    fn postSyntaxReady(ctx: *anyopaque) void {
        const self: *Tui = @ptrCast(@alignCast(ctx));
        // ziglint-ignore: Z026 -- a full queue already wakes the UI loop to drain ready grammars
        _ = self.loop.tryPostEvent(.syntax_ready) catch {};
    }

    pub const SessionProvider = struct {
        ctx: *anyopaque,
        list: *const fn (
            ctx: *anyopaque,
            gpa: std.mem.Allocator,
            all: bool,
            cwd: []const u8,
        ) anyerror![]session_list.Entry,
    };

    pub const SwitchTarget = struct {
        id: []const u8,
        cwd: []const u8,
        socket: ?[]const u8 = null,

        pub fn deinit(self: SwitchTarget, gpa: std.mem.Allocator) void {
            gpa.free(self.id);
            gpa.free(self.cwd);
            if (self.socket) |path| gpa.free(path);
        }
    };

    pub const Outcome = enum {
        /// The user quit or detached. Connections close without sending `stop`.
        quit,
        /// The core restarts on the same connection, so the TUI starts again
        /// too and attaches to it.
        restart,
        /// The user asked to start a new session in a fresh core.
        new_session,
        /// The user picked another session in the session picker (`takeSwitchTarget`).
        switch_session,
        /// The core ended after it attached. A new core can take its place.
        core_ended,
        /// The core ended before it answered the attach.
        core_failed,
    };

    /// Takes ownership of the pending switch target set when `outcome == .switch_session`.
    pub fn takeSwitchTarget(self: *Tui) ?SwitchTarget {
        const target = self.switch_target;
        self.switch_target = null;
        return target;
    }

    const Pending = struct {
        id: protocol.RequestId,
        /// The text of a submit, kept until the core answers.
        prompt: ?Prompt = null,
        /// In-flight completion request awaiting its `action_run` reply.
        complete: ?PendingComplete = null,
    };

    const PendingComplete = struct {
        pane: ?*Pane,
        request_id: u64,
        agent_id: []const u8,
        providers_epoch: u64,
        base: []const u8,

        fn deinit(self: PendingComplete, gpa: std.mem.Allocator) void {
            gpa.free(self.agent_id);
            gpa.free(self.base);
        }
    };

    const Prompt = struct {
        text: []const u8,
        items: []const attachments.PromptAttachment = &.{},
        /// The feed of the agent that the prompt went to, or null after the
        /// feed is freed.
        feed: ?*Feed,

        fn deinit(self: Prompt, gpa: std.mem.Allocator) void {
            gpa.free(self.text);
            attachments.deinitSubmitted(gpa, self.items);
        }
    };

    const replay_page_limit: u32 = 100;
    const replay_min_items: usize = 20;
    const stream_frame_ns: i96 = 16 * std.time.ns_per_ms;
    const scroll_image_settle_ns: i96 = 75 * std.time.ns_per_ms;

    /// Frees the TUI, its state, and the unread events.
    pub fn deinit(self: *Tui) void {
        self.languages.stopAsync();
        self.timers.deinit();
        {
            self.loop.queue.mutex.lockUncancelable(self.io);
            defer self.loop.queue.mutex.unlock(self.io);
            while (self.loop.queue.drain()) |event| {
                self.deinitEvent(event);
            }
        }
        self.ctx.cmds.deinit(self.gpa);
        self.clearJobs();
        self.jobs.deinit(self.gpa);
        self.workspace.deinit(self.gpa);
        self.screen.deinit();
        self.look_arena.deinit();
        self.options_arena.deinit();
        self.chrome_arena.deinit();
        self.clearPending();
        self.backlog.deinit(self.gpa);
        if (self.restart_reason) |reason| self.gpa.free(reason);
        if (self.ended_notice) |text| self.gpa.free(text);
        if (self.end_reason) |text| self.gpa.free(text);
        self.languages.deinit();
        if (self.session) |session| {
            session.deinit(self.gpa);
        }
        Feed.clearVars(self.gpa, &self.vars);
        self.vars.deinit(self.gpa);
        owned.deinit(self.gpa, self.attachment_providers);
        self.attachment_providers = &.{};
        self.dialogs.deinit();
        self.info.deinit();
        self.icons.deinit();
        self.diagrams.deinit();
        self.conversions.deinit();
        self.retired_images.deinit(self.gpa);
        self.search.deinit();
        self.clearPaletteEntries();
        self.palette_entries.deinit(self.gpa);
        self.clearSessionChoices();
        if (self.switch_target) |target| target.deinit(self.gpa);
        self.clearAgentChoices();
        self.clearActionFlow();
        self.clearPendingAlerts();
        self.pending_alerts.deinit(self.gpa);
        self.clearSurfaces();
        self.surfaces.deinit(self.gpa);
        self.clearReportedSurfaceViews();
        self.reported_surface_views.deinit(self.gpa);
        if (self.window_title) |title| self.gpa.free(title);
        self.clearAgents();
        self.agents.deinit(self.gpa);
        self.turns.deinit(self.gpa);
        self.keymap.deinit(self.gpa);
        self.gpa.destroy(self);
    }

    /// Takes over the terminal and starts reading input and the timers.
    pub fn open(self: *Tui, env_map: *std.process.Environ.Map) !void {
        self.tty = try vaxis.Tty.init(self.io, &self.tty_buffer);
        errdefer self.tty.deinit();
        self.vx = try vaxis.init(self.io, self.gpa, env_map, .{});
        errdefer self.vx.deinit(self.gpa, self.tty.writer());
        self.icons.ids.vx = &self.vx;
        self.diagrams.ids.vx = &self.vx;
        self.conversions.store.ids.vx = &self.vx;
        self.workspace.setVaxis(&self.vx);
        errdefer {
            self.icons.detach();
            self.diagrams.detach();
            self.conversions.detach();
            self.workspace.setVaxis(null);
        }
        self.vx.setPasteAllocator(self.gpa);
        self.env_map = env_map;
        self.home = env_map.get("HOME");
        try self.reloadLanguages(self.options.syntax.grammars);

        self.loop.tty = &self.tty;
        self.loop.vaxis = &self.vx;
        try self.loop.start();
        errdefer self.loop.stop();

        const writer = self.tty.writer();
        self.opened = true;
        errdefer self.opened = false;
        try self.vx.enterAltScreen(writer);
        try self.vx.pushTitle(writer);
        try self.vx.setMouseMode(writer, true);
        try self.vx.setBracketedPaste(writer, true);
        try self.vx.queryTerminal(writer, .fromSeconds(1));
        self.syncGraphicsCaps();
        if (self.vx.caps.clipboard) try self.vx.setClipboardPasteEvents(writer, true);
        self.screen.palette = &self.palette;
        try self.applyTerminalColors(writer);
        self.signal_resize = !self.vx.state.in_band_resize;
        if (self.signal_resize) {
            try self.loop.installResizeHandler();
        }
        errdefer if (self.signal_resize) {
            self.loop.uninstallResizeHandler();
        };

        try self.timers.start(&self.loop.queue);
        try self.armTimer(color_wait_ms, onColorsLate);
        self.languages.enableAsync(.{ .ctx = self, .call = postSyntaxReady });
    }

    fn queryPalette(self: *const Tui, writer: *std.Io.Writer) void {
        // ziglint-ignore: Z026 -- color queries are optional; ignore terminal write errors
        self.vx.queryColors(writer, &palette_kinds) catch {};
    }

    fn deinitEvent(self: *Tui, event: Event) void {
        switch (event) {
            .core => |unread| unread.deinit(self.gpa),
            .core_ended => |output| self.gpa.free(output),
            .paste => |text| self.gpa.free(text),
            .clipboard => |contents| contents.deinit(self.gpa),
            .clipboard_types => |types| types.deinit(self.gpa),
            else => {},
        }
    }

    /// Frees the images in the terminal and restores its modes and main screen.
    fn leaveScreen(self: *Tui, writer: *std.Io.Writer) !void {
        // ziglint-ignore: Z026 -- still restore terminal modes via resetState if image deletion fails
        if (self.vx.caps.kitty_graphics) self.freeImages(writer) catch {};
        try self.vx.resetState(writer);
    }

    fn pauseTerminal(self: *Tui) !void {
        const writer = self.tty.writer();
        // ziglint-ignore: Z026 -- best-effort terminal status cleanup before pausing
        self.vx.clearProgramStatus(writer, null) catch {};
        self.reported = null;
        self.clearWindowTitle();
        try self.leaveScreen(writer);
        if (self.signal_resize) {
            self.loop.uninstallResizeHandler();
        }
        self.loop.pause();
        try termios.set(self.tty.fd.handle, .FLUSH, self.tty.termios);
    }

    fn reenterTerminalModes(self: *Tui, writer: *std.Io.Writer) !void {
        try self.vx.enterAltScreen(writer);
        try self.vx.pushTitle(writer);
        try self.vx.setMouseMode(writer, true);
        try self.vx.setBracketedPaste(writer, true);
        try self.vx.enableDetectedFeatures(writer);
        if (!self.signal_resize) {
            self.vx.state.in_band_resize = true;
            errdefer self.vx.state.in_band_resize = false;
            try writer.writeAll(vaxis.ctlseqs.in_band_resize_set);
            try writer.flush();
        }
        if (self.vx.caps.clipboard) try self.vx.setClipboardPasteEvents(writer, true);
        try self.syncTerminalColors(writer);
    }

    fn applyTerminalColors(self: *Tui, writer: *std.Io.Writer) !void {
        try self.syncTerminalColors(writer);
        if (!self.vx.caps.rgb) return;
        self.queryPalette(writer);
        self.colors_pending = true;
        self.conversions.colors = null;
    }

    fn syncTerminalColors(self: *Tui, writer: *std.Io.Writer) !void {
        const normal = self.screen.look.theme.role(.normal);
        switch (normal.fg) {
            .rgb => |rgb| try self.vx.setTerminalForegroundColor(writer, rgb),
            else => if (self.vx.state.changed_default_fg) {
                try writer.writeAll(vaxis.ctlseqs.osc10_reset);
                try writer.flush();
                self.vx.state.changed_default_fg = false;
            },
        }
        switch (normal.bg) {
            .rgb => |rgb| try self.vx.setTerminalBackgroundColor(writer, rgb),
            else => if (self.vx.state.changed_default_bg) {
                try writer.writeAll(vaxis.ctlseqs.osc11_reset);
                try writer.flush();
                self.vx.state.changed_default_bg = false;
            },
        }
    }

    fn resumeTerminal(self: *Tui) !void {
        const writer = self.tty.writer();
        self.tty.termios = try vaxis.Tty.makeRaw(self.tty.fd.handle);
        try self.reenterTerminalModes(writer);
        try self.loop.start();
        if (self.signal_resize) {
            try self.loop.installResizeHandler();
        }
        self.vx.markImagesMissing();
        self.retired_images.clearRetainingCapacity();
        try self.resize(try self.tty.getWinsize());
        try self.showChrome();
        self.vx.queueRefresh();
        self.dirty = true;
        self.urgent_frame = true;
    }

    fn suspendProcess(self: *Tui) !void {
        if (vaxis.Tty != vaxis.tty.PosixTty or !self.opened) {
            return;
        }
        const writer = self.tty.writer();
        // ziglint-ignore: Z026 -- best-effort terminal status cleanup before suspending
        self.vx.clearProgramStatus(writer, null) catch {};
        self.reported = null;
        self.clearWindowTitle();
        self.loop.pause();
        try self.leaveScreen(writer);
        try termios.set(self.tty.fd.handle, .FLUSH, self.tty.termios);
        // ziglint-ignore: Z026 -- SIGTSTP delivery is best-effort
        std.posix.raise(.TSTP) catch {};

        self.tty.termios = try vaxis.Tty.makeRaw(self.tty.fd.handle);
        try self.reenterTerminalModes(writer);
        try self.loop.start();
        self.vx.markImagesMissing();
        self.retired_images.clearRetainingCapacity();
        try self.resize(try self.tty.getWinsize());
        try self.showChrome();
        self.vx.queueRefresh();
        self.dirty = true;
    }

    const SplitPress = struct {
        split: *vxfw.SplitView,
        ms: i64,
    };

    const split_double_click_ms: i64 = 400;
    const toast_info_ms: i64 = 1500;
    const toast_problem_ms: i64 = 4000;
    const toast_buffer_len = 128;

    /// Ends the hover, drag and double click of every split. Drops the last
    /// frame, which can hold splits that no longer show.
    fn clearSplitState(self: *Tui) void {
        self.screen.dropFrame();
        self.split_press = null;
        for (self.workspace.tabs.items) |*tab| tab.layout.clearMouse();
    }

    /// Ends the hover and drag of each split of the current tab that is not in `hits`.
    fn leaveSplits(self: *Tui, hits: []const vxfw.HitResult) !void {
        const splits = try self.currentTab().layout.splits(self.gpa);
        defer self.gpa.free(splits);
        self.ctx.redraw = false;
        for (splits) |split| {
            const split_widget = split.widget();
            for (hits) |hit| {
                if (hit.widget.eql(split_widget)) break;
            } else try split_widget.handleEvent(&self.ctx, .mouse_leave);
        }
        if (self.search.open) {
            const pane = &self.search.pane;
            for ([_]vxfw.Widget{ pane.split.widget(), pane.bars.widget() }) |left| {
                for (hits) |hit| {
                    if (hit.widget.eql(left)) break;
                } else try left.handleEvent(&self.ctx, .mouse_leave);
            }
        }
        try self.runCommands();
        if (self.ctx.redraw) {
            self.dirty = true;
            self.urgent_frame = true;
        }
    }

    /// Shares the space of a split equally on the second press of a double click.
    fn equalizeSplit(self: *Tui, mouse: vaxis.Mouse) !void {
        if (mouse.type != .press) return;
        const splits = try self.currentTab().layout.splits(self.gpa);
        defer self.gpa.free(splits);
        const split = for (splits) |split| {
            if (split.drag == .pressed) break split;
        } else {
            self.split_press = null;
            return;
        };
        const now = std.Io.Clock.awake.now(self.io).toMilliseconds();
        if (self.split_press) |last| if (last.split == split and now - last.ms <= split_double_click_ms) {
            self.split_press = null;
            split.drag = .none;
            split.size = .{ .ratio = 0.5 };
            self.dirty = true;
            return;
        };
        self.split_press = .{ .split = split, .ms = now };
    }

    fn handlePaneBarMouse(self: *Tui, mouse: vaxis.Mouse) !bool {
        const hit: ?Screen.PaneButton = if (mouse.row >= 0 and mouse.col >= 0)
            self.screen.paneButtonAt(@intCast(mouse.row), @intCast(mouse.col))
        else
            null;
        const next_hover: ?Screen.PaneButtonKey = if (hit) |b|
            .{ .pane_index = b.pane_index, .action = b.action }
        else
            null;
        const hover_changed = if (self.screen.hovered_pane_button) |prev|
            if (next_hover) |next| !prev.eql(next) else true
        else
            next_hover != null;
        if (hover_changed) {
            self.screen.hovered_pane_button = next_hover;
            self.dirty = true;
            self.urgent_frame = true;
        }
        const button = hit orelse return false;
        self.showShape(.pointer);
        if (mouse.type == .press and mouse.button == .left) {
            const placed = try self.placement(self.gpa);
            defer self.gpa.free(placed);
            if (button.pane_index >= placed.len) return true;
            const target = placed[button.pane_index].leaf;
            self.screen.hovered_pane_button = null;
            switch (button.action) {
                .split_vertical, .split_horizontal => {
                    if (target.feed.surface == null) {
                        if (target != self.pane) try self.focusPane(target);
                        try self.openPane(
                            self.agentOf(target.feed),
                            if (button.action == .split_vertical) .vertical else .horizontal,
                        );
                        self.dirty = true;
                        self.urgent_frame = true;
                    }
                },
                .info => {
                    if (self.session != null and target.feed.surface == null) {
                        if (!self.canRequest()) {
                            try self.showToast(.err, busy, .{});
                        } else {
                            const agent = try self.gpa.dupe(u8, self.agentOf(target.feed));
                            const req: protocol.Request.Method = .{
                                .status = .{ .agent = agent, .details = true, .usage = true },
                            };
                            if (!self.request(req, null)) {
                                self.gpa.free(agent);
                                try self.showToast(.err, busy, .{});
                            }
                        }
                    }
                },
                .switch_surface => if (target.feed.surface != null) {
                    if (target != self.pane) try self.focusPane(target);
                    try self.openSurfacePicker(.pick_surface, null);
                    self.dirty = true;
                    self.urgent_frame = true;
                },
                .remove_surface => if (target.feed.surface) |id| {
                    try self.confirmRemoveSurface(id);
                    self.dirty = true;
                    self.urgent_frame = true;
                },
                .zoom => {
                    const tab = self.currentTab();
                    if (tab.layout.count() > 1) {
                        if (target != self.pane) try self.focusPane(target);
                        tab.zoomed = !tab.zoomed;
                        self.clearSplitState();
                        self.dirty = true;
                        self.urgent_frame = true;
                    }
                },
                .close => {
                    if (self.workspace.panes.items.len > 1) {
                        try self.closePane(target);
                        self.dirty = true;
                        self.urgent_frame = true;
                    }
                },
            }
            return true;
        }
        return mouse.type == .motion;
    }

    fn resize(self: *Tui, size: vaxis.Winsize) !void {
        self.clearSplitState();
        try self.vx.resize(self.gpa, self.tty.writer(), size);
        // Selection rows wrap at the old width.
        if (size.cols != self.width) {
            for (self.workspace.panes.items) |pane| pane.view.unselect();
        }
        self.width = size.cols;
        self.height = size.rows;
    }

    /// Stops the timers and the input and restores the terminal.
    pub fn close(self: *Tui) void {
        if (!self.opened) return;
        self.opened = false;
        const writer = self.tty.writer();
        // ziglint-ignore: Z026 -- best-effort terminal status cleanup on close
        self.vx.clearProgramStatus(writer, null) catch {};
        self.clearWindowTitle();
        if (self.vx.caps.kitty_graphics) {
            // ziglint-ignore: Z026 -- best-effort kitty graphics cleanup on close
            self.freeImages(writer) catch {};
        }
        self.icons.detach();
        self.diagrams.detach();
        self.conversions.detach();
        self.workspace.setVaxis(null);
        self.languages.stopAsync();
        self.timers.stop();
        if (self.signal_resize) {
            self.loop.uninstallResizeHandler();
        }
        self.loop.stop();
        self.loop.queue.close(error.Closed);
        self.vx.deinit(self.gpa, writer);
        self.tty.deinit();
    }

    fn clearWindowTitle(self: *Tui) void {
        if (self.window_title) |old| {
            self.gpa.free(old);
            self.window_title = null;
        }
    }

    fn writeWindowTitle(self: *Tui, arena: std.mem.Allocator, writer: *std.Io.Writer, status: ui_status.Status) !void {
        const next = try chrome.expandTitle(arena, self.options.window_title, status) orelse return;
        if (self.window_title) |prev| if (std.mem.eql(u8, prev, next)) return;
        const copy = try self.gpa.dupe(u8, next);
        if (self.window_title) |old| self.gpa.free(old);
        self.window_title = copy;
        try self.vx.setTitle(writer, copy);
    }

    /// Where the core sends its messages, each with the agent it is for.
    /// Blocks while the queue of unread events is full. Refuses messages
    /// after `run` returns.
    pub fn deliveries(self: *Tui) protocol.Sink(protocol.Delivery, .blocking) {
        return .{ .ctx = self, .sendFn = sendCoreDelivery };
    }

    fn sendCoreDelivery(ctx: *anyopaque, delivery: protocol.Delivery) bool {
        const self: *Tui = @ptrCast(@alignCast(ctx));
        const agent = if (delivery.agent) |name| self.gpa.dupe(u8, name) catch return false else null;
        self.loop.postEvent(.{ .core = .{ .agent = agent, .message = delivery.message } }) catch |err| {
            if (agent) |name| self.gpa.free(name);
            if (err == error.Canceled) {
                self.io.recancel();
            }
            return false;
        };
        return true;
    }

    /// Where the owner of the core's process reports that the core is gone,
    /// with the last text that the core wrote about its problems. It must be
    /// the last that arrives from that core.
    pub fn endSink(self: *Tui) protocol.Sink([]const u8, .blocking) {
        return .{ .ctx = self, .sendFn = sendCoreEnded };
    }

    fn sendCoreEnded(ctx: *anyopaque, output: []const u8) bool {
        const self: *Tui = @ptrCast(@alignCast(ctx));
        self.loop.postEvent(.{ .core_ended = output }) catch |err| {
            if (err == error.Canceled) {
                self.io.recancel();
            }
            return false;
        };
        return true;
    }

    /// Attaches to `core`, then reads input and core messages and draws until
    /// the user quits, switches sessions, or the core ends. Call it after `open`.
    /// After `quit`, `sink` takes no more messages and no `stop` is sent.
    /// After `new_session` or `switch_session`, the previous core is detached
    /// with its connection kept open. After `core_ended`, call it again with a
    /// new core. After `restart`, close the TUI and re-exec to attach to the
    /// restarting core on the same connection.
    pub fn run(self: *Tui, core: protocol.Sink(protocol.Request, .blocking)) !Outcome {
        return self.runLoop(core) catch |err| {
            if (err != error.IncompatibleCore) self.loop.queue.close(error.Closed);
            return err;
        };
    }

    fn runLoop(self: *Tui, core: protocol.Sink(protocol.Request, .blocking)) !Outcome {
        try self.attach(core);
        errdefer self.detach();
        while (true) {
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
                        switch (self.outcome) {
                            .quit => {
                                self.attached = false;
                                self.loop.queue.close(error.Closed);
                            },
                            .new_session, .switch_session => self.leave(.detach),
                            else => {},
                        }
                        return self.outcome;
                    }
                }
            }

            if (self.languages.drainReady()) {
                self.onSyntaxReady();
                self.dirty = true;
                self.urgent_frame = true;
            }
            _ = self.drainSyntaxNotices();
            if (!self.pane.feed.replaying) try self.reportStatus();
            try self.flushAlerts(self.tty.writer());
            if (!self.needsFrame()) {
                continue;
            }
            const now_ns = std.Io.Clock.awake.now(self.io).nanoseconds;
            if (self.frameDeferMs(now_ns)) |delay_ms| {
                try self.timers.arm(vxfw.Tick.in(self.io, delay_ms, self.framePacerWidget()).tick);
                continue;
            }
            self.last_frame_ns = now_ns;
            self.urgent_frame = false;

            const frame = trace.begin("tui.frame");
            defer frame.end();
            {
                const span = trace.begin("tui.draw");
                defer span.end();
                try self.draw(self.vx.window());
            }
            self.vx.setMouseShape(self.mouse_shape);
            try self.renderFrame(self.tty.writer(), now_ns);
            try self.unloadHistory();
        }
    }

    /// Sends the images that the drawn frame shows and the terminal lacks,
    /// then renders the frame.
    fn renderFrame(self: *Tui, writer: *std.Io.Writer, now_ns: i96) !void {
        if (self.vx.caps.kitty_graphics) {
            try self.freeRetiredImages(writer, .next_render);
            const missing = self.vx.missingImages();
            const defer_ms = self.imageSettleDelayMs(now_ns);
            var deferred = try self.syncFeedUploads(writer, missing, defer_ms != null);
            if (try self.conversions.send(&self.vx, writer, missing, .{
                .defer_above_bytes = if (defer_ms != null) images.default_defer_bytes else null,
            })) deferred = true;
            if (deferred) if (defer_ms) |delay_ms| {
                try self.timers.arm(vxfw.Tick.in(self.io, delay_ms, self.imageSettleWidget()).tick);
            };
            try self.icons.send(&self.vx, writer, missing);
            try self.diagrams.send(&self.vx, writer, missing);
        }

        const span = trace.begin("tui.render");
        defer span.end();
        try self.vx.render(writer);
    }

    /// What jig does now, for the terminal.
    pub fn programStatus(self: *const Tui) ProgramStatus {
        const agent = self.agentOf(self.pane.feed);
        if (self.waitingOn(agent)) |text| return .{ .state = .blocked, .msg = text, .app = app_name };
        if (self.turnOf(agent).started_ms != null) return self.working();
        if (self.pane.feed.failure) |text| return .{ .state = .@"error", .msg = text, .app = app_name };
        if (self.done) return .{ .state = .done, .app = app_name };
        if (self.pane.feed.activity.current() != null) return self.working();
        return .{ .state = .idle, .app = app_name };
    }

    fn working(self: *const Tui) ProgramStatus {
        const activity = self.pane.feed.activity.current() orelse return .{ .state = .working, .app = app_name };
        return .{ .state = .working, .msg = activity.text, .progress = activity.progress, .app = app_name };
    }

    /// Shows the core's activity when its timing allows. Returns whether the
    /// activity that shows changed.
    fn showActivity(self: *Tui, feed: *Feed) !bool {
        const now = std.Io.Clock.awake.now(self.io).toMilliseconds();
        const wanted: ?ui_status.Activity = if (self.feedTurn(feed).activity) |activity|
            .{ .text = activity.text, .progress = activity.progress }
        else
            null;
        const outcome = feed.activity.update(now, wanted);
        if (outcome.next_ms) |at| {
            try self.armTimer(at - now, onActivityTick);
        }
        return outcome.changed;
    }

    fn showHints(self: *Tui, feed: *Feed, arrival: enum { fresh, waited }) !bool {
        const latest: []const protocol.Available = if (feed.available) |message| message.actions else &.{};
        const wanted: ui_status.Debounce.Wanted = if (!self.hasHints(latest))
            .none
        else if (self.sameHints(latest, feed.hints))
            .shown
        else if (arrival == .fresh) .new else .pending;
        const now = std.Io.Clock.awake.now(self.io).toMilliseconds();
        const shown: []const protocol.Available = switch (feed.hints_timing.step(now, wanted)) {
            .keep => return false,
            .wait => |at| {
                const wait: u32 = @intCast(@max(at - now, 0));
                try self.armTimer(wait, onHintsTick);
                return false;
            },
            .show => try owned.dupe(self.gpa, latest),
            .hide => &.{},
        };
        owned.deinit(self.gpa, feed.hints);
        feed.hints = shown;
        return true;
    }

    fn isActionHint(self: *const Tui, action: protocol.Available) bool {
        if (action.source != .core or action.hidden) return false;
        if (std.mem.eql(u8, action.name, actions.interrupt.name)) return false;
        return self.keyForAction(action.name) != null;
    }

    fn hasHints(self: *const Tui, list: []const protocol.Available) bool {
        for (list) |action| if (self.isActionHint(action)) return true;
        return false;
    }

    fn sameHints(self: *const Tui, a: []const protocol.Available, b: []const protocol.Available) bool {
        var left: usize = 0;
        var right: usize = 0;
        while (true) {
            while (left < a.len and !self.isActionHint(a[left])) left += 1;
            while (right < b.len and !self.isActionHint(b[right])) right += 1;
            if (left == a.len or right == b.len) return left == a.len and right == b.len;
            if (!std.mem.eql(u8, a[left].name, b[right].name)) return false;
            if (!std.mem.eql(u8, a[left].label, b[right].label)) return false;
            left += 1;
            right += 1;
        }
    }

    fn queuedHints(
        self: *const Tui,
        arena: std.mem.Allocator,
        feed: *const Feed,
    ) std.mem.Allocator.Error![]const View.QueuedHint {
        if (feed.queued.items.len == 0) return &.{};
        var out: std.ArrayList(View.QueuedHint) = .empty;
        for (feed.hints) |action| {
            if (action.source != .core) continue;
            const is_queued = std.mem.eql(u8, action.name, actions.recall.name) or
                std.mem.eql(u8, action.name, actions.send_now.name);
            if (!is_queued) continue;
            try out.append(arena, .{
                .name = action.name,
                .label = action.label,
                .key = self.keyForAction(action.name) orelse "",
            });
        }
        return out.items;
    }

    fn syncToolActionHints(self: *Tui, feed: *Feed) !void {
        var arena_state: std.heap.ArenaAllocator = .init(self.gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const generation = feed.transcript.generation;
        const running = feed.transcript.runningTools();
        for (running) |tool| {
            var built: std.ArrayList(transcripts.ToolResult.ActionHint) = .empty;
            if (tool.state == .running) for (tool.actions) |action| {
                const generic = std.mem.eql(u8, action.name, actions.tool_stop.name) or
                    std.mem.eql(u8, action.name, actions.tool_background.name);
                const bound = self.keyForAction(action.name);
                if (!generic and bound == null) continue;
                var offering: usize = 0;
                for (running) |other| offering += @intFromBool(offers(other, action.name));
                const key = if (offering == 1) bound orelse "" else "";
                try built.append(arena, .{ .name = action.name, .label = action.label, .key = key });
            };
            try feed.transcript.setActionHints(tool, built.items);
        }
        if (feed.transcript.generation == generation) return;
        self.screen.dropFrame();
        self.dropFrames(feed);
    }

    fn armTimer(self: *Tui, wait_ms: i64, comptime on_tick: fn (*Tui, *vxfw.EventContext) anyerror!void) !void {
        const wait: u32 = @intCast(std.math.clamp(wait_ms, 0, std.math.maxInt(u32)));
        try self.timers.arm(vxfw.Tick.in(self.io, wait, self.timerWidget(on_tick)).tick);
    }

    fn timerWidget(self: *Tui, comptime on_tick: fn (*Tui, *vxfw.EventContext) anyerror!void) vxfw.Widget {
        return .{
            .userdata = self,
            .eventHandler = struct {
                fn handle(ptr: *anyopaque, ctx: *vxfw.EventContext, event: vxfw.Event) anyerror!void {
                    if (event == .tick) try on_tick(@ptrCast(@alignCast(ptr)), ctx);
                }
            }.handle,
            .drawFn = drawNothing,
        };
    }

    fn onHintsTick(self: *Tui, _: *vxfw.EventContext) anyerror!void {
        var changed = false;
        for (self.workspace.feeds.items) |feed| changed = try self.showHints(feed, .waited) or changed;
        if (changed) try self.showChrome();
    }

    fn onActivityTick(self: *Tui, _: *vxfw.EventContext) anyerror!void {
        var changed = false;
        for (self.workspace.feeds.items) |feed| changed = try self.showActivity(feed) or changed;
        if (changed) try self.showChrome();
    }

    fn onClockTick(self: *Tui, _: *vxfw.EventContext) anyerror!void {
        try self.showChrome();
    }

    fn onToolsTick(self: *Tui, ctx: *vxfw.EventContext) anyerror!void {
        try self.armReveals();
        ctx.redraw = true;
    }

    fn onJobsTick(self: *Tui, ctx: *vxfw.EventContext) anyerror!void {
        try self.showChrome();
        ctx.redraw = true;
    }

    fn onKeyHintsTick(self: *Tui, _: *vxfw.EventContext) anyerror!void {
        const now_ms = std.Io.Clock.awake.now(self.io).toMilliseconds();
        if (self.search.open and self.search.editor.isEmpty() and self.keymap.pending_keys_len == 0) {
            const due = self.keymap.hints_due_ms orelse return;
            if (now_ms < due or !self.dialogs.isEmpty()) return;
            self.keymap.hints_due_ms = null;
            self.keymap.hints_visible = true;
            return self.showChrome();
        }
        if (self.keymap.onHintsTick(now_ms, !self.dialogs.isEmpty() or self.info.isOpen())) try self.showChrome();
    }

    fn onToastTick(self: *Tui, ctx: *vxfw.EventContext) anyerror!void {
        const now: std.Io.Timestamp = .now(self.io, .awake);
        if (now.nanoseconds < self.toast_due.nanoseconds) return;
        try self.toast_fade.hide(ctx);
        try self.armTicks(ctx);
    }

    fn onToastHidden(ptr: ?*anyopaque, _: *vxfw.EventContext) anyerror!void {
        const self: *Tui = @ptrCast(@alignCast(ptr));
        self.toast = null;
    }

    fn armTicks(self: *Tui, ctx: *vxfw.EventContext) !void {
        defer ctx.cmds.clearRetainingCapacity();
        for (ctx.cmds.items) |command| switch (command) {
            .tick => |tick| try self.timers.arm(tick),
            .cancel_ticks => |widget| self.timers.cancel(widget),
            else => {},
        };
    }

    fn drawNothing(ptr: *anyopaque, _: vxfw.DrawContext) std.mem.Allocator.Error!vxfw.Surface {
        const self: *Tui = @ptrCast(@alignCast(ptr));
        return vxfw.Surface.empty(self.timerWidget(onActivityTick));
    }

    const app_name = "jig";

    fn reportStatus(self: *Tui) !void {
        const report = self.nextStatus() orelse return;
        try self.vx.reportProgramStatus(self.tty.writer(), report);
    }

    /// The status to send to the terminal, or null when it has not changed.
    fn nextStatus(self: *Tui) ?ProgramStatus {
        var report = self.programStatus();
        if (report.msg) |msg| report.msg = msg[0..content.cut(msg, self.reported_msg.len)];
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
    pub fn needsFrame(self: *const Tui) bool {
        return self.dirty and !self.pane.feed.replaying;
    }

    fn frameDeferMs(self: *const Tui, now_ns: i96) ?u32 {
        if (self.urgent_frame or self.last_frame_ns == 0) return null;
        const elapsed = now_ns - self.last_frame_ns;
        if (elapsed < 0 or elapsed >= stream_frame_ns) return null;
        const remaining = stream_frame_ns - elapsed;
        return @intCast(@max(@divTrunc(remaining + std.time.ns_per_ms - 1, std.time.ns_per_ms), 1));
    }

    fn isPacedEvent(self: *const Tui, event: Event) bool {
        return switch (event) {
            .core => |delivery| switch (delivery.message) {
                .text_delta, .thinking_delta, .tool_output => true,
                .response,
                .replay_started,
                .replay_ended,
                .messages_dropped,
                .user_message,
                .reply_started,
                .stream_discarded,
                .reply,
                .reply_finished,
                .tool_call,
                .tool_started,
                .tool_progress,
                .tool_result,
                .notice,
                .compaction,
                .post,
                .display,
                .surface_updated,
                .surface_removed,
                .session_updated,
                .selection,
                .models,
                .usage,
                .actions,
                .dialog_opened,
                .dialog_closed,
                .agent_started,
                .agent_updated,
                .agent_removed,
                .job_started,
                .job_ended,
                .job_removed,
                .vars,
                .attachment_providers,
                .agent_vars,
                .prompts_returned,
                .ui_options,
                .restart_pending,
                .restarting,
                .action_run,
                .action_cancel,
                => false,
            },
            .tick => |widget| self.screen.isRedrawTimer(widget),
            else => false,
        };
    }

    fn framePacerWidget(self: *Tui) vxfw.Widget {
        return .{ .userdata = self, .eventHandler = onFramePace, .drawFn = emptyFramePacerDraw };
    }

    fn onFramePace(ptr: *anyopaque, _: *vxfw.EventContext, _: vxfw.Event) anyerror!void {
        const self: *Tui = @ptrCast(@alignCast(ptr));
        self.urgent_frame = true;
    }

    fn emptyFramePacerDraw(ptr: *anyopaque, _: vxfw.DrawContext) std.mem.Allocator.Error!vxfw.Surface {
        const self: *Tui = @ptrCast(@alignCast(ptr));
        return vxfw.Surface.empty(self.framePacerWidget());
    }

    fn noteScroll(self: *Tui) void {
        self.image_settle_until_ns = std.Io.Clock.awake.now(self.io).nanoseconds + scroll_image_settle_ns;
    }

    fn imageSettleDelayMs(self: *const Tui, now_ns: i96) ?u32 {
        if (self.image_settle_until_ns == 0 or now_ns >= self.image_settle_until_ns) return null;
        const remaining = self.image_settle_until_ns - now_ns;
        return @intCast(@max(@divTrunc(remaining + std.time.ns_per_ms - 1, std.time.ns_per_ms), 1));
    }

    fn imageSettleWidget(self: *Tui) vxfw.Widget {
        return .{ .userdata = self, .eventHandler = onImageSettle, .drawFn = emptyImageSettleDraw };
    }

    fn onImageSettle(ptr: *anyopaque, _: *vxfw.EventContext, _: vxfw.Event) anyerror!void {
        const self: *Tui = @ptrCast(@alignCast(ptr));
        self.dirty = true;
        self.urgent_frame = true;
    }

    fn emptyImageSettleDraw(ptr: *anyopaque, _: vxfw.DrawContext) std.mem.Allocator.Error!vxfw.Surface {
        const self: *Tui = @ptrCast(@alignCast(ptr));
        return vxfw.Surface.empty(self.imageSettleWidget());
    }

    pub fn handle(self: *Tui, event: Event) !bool {
        switch (event) {
            .mouse, .focus_in, .focus_out, .graphics_reply => {},
            else => {
                self.dirty = true;
                if (!self.isPacedEvent(event)) self.urgent_frame = true;
            },
        }
        switch (event) {
            .focus_in => {
                self.focused = true;
                self.done = false;
                self.clearCurrentTabUnseen();
            },
            .focus_out => {
                self.focused = false;
                self.stopTabDrag();
            },
            .key_press => |key| {
                if (isModifierOrLockKey(key)) return true;
                self.done = false;
                const prev_keymap = self.keymap.snapshot();
                const prev_jobs_selected = self.jobs_selected;
                const key_result = try self.pressKey(key);
                if (!self.keymap.snapshot().eql(prev_keymap) or self.jobs_selected != prev_jobs_selected) {
                    try self.showChrome();
                    try self.armReveals();
                }
                switch (key_result) {
                    .quit => {
                        self.outcome = .quit;
                        return false;
                    },
                    .new_session => {
                        self.outcome = .new_session;
                        return false;
                    },
                    .switch_session => {
                        self.outcome = .switch_session;
                        return false;
                    },
                    .@"suspend" => try self.suspendProcess(),
                    .passed, .handled => {},
                }
            },
            .mouse => |mouse| switch (mouse.button) {
                .wheel_up, .wheel_down => |button| if (self.dialogs.hasModal()) {
                    if (self.dialogs.handleModalWheel(button == .wheel_up)) {
                        self.dirty = true;
                        self.urgent_frame = true;
                    }
                } else if (self.info.isOpen()) {} else if (self.pane.completion.session != null and
                    !self.search.open and
                    self.pane.feed.surface == null and
                    try self.scrollCompletion(mouse))
                {
                    self.urgent_frame = true;
                } else if (self.search.open and mouse.col >= self.width) {
                    try self.route(mouse);
                    self.urgent_frame = true;
                } else {
                    const now_ts = std.Io.Clock.awake.now(self.io);
                    const now = now_ts.toMilliseconds();
                    const pane = try self.paneAt(mouse) orelse self.pane;
                    const going = if (self.wheel) |wheel|
                        wheel.pane == pane and now - wheel.at_ms <= Wheel.gap_ms
                    else
                        false;
                    const rows = pane.view.bars.scroll_view.wheel_scroll.step(button, now_ts);
                    const target = if (going) self.wheel.?.call else try self.wheelCall(mouse, null, rows);
                    if (target) |hit| {
                        if (going) _ = try self.wheelCall(mouse, hit, rows);
                    } else {
                        if (button == .wheel_up) {
                            pane.view.scrollUp(rows);
                        } else {
                            pane.view.scrollDown(rows);
                        }
                    }
                    self.wheel = .{ .pane = pane, .call = target, .at_ms = now };
                    self.dirty = true;
                    self.urgent_frame = true;
                },
                else => {
                    if (!self.dialogs.hasModal() and self.info.isOpen()) {
                        if (mouse.row < 0 or mouse.col < 0) return true;
                        for (self.workspace.panes.items) |pane| {
                            if (pane.feed.transcript.setToolActionHover(null)) self.dirty = true;
                            if (pane.feed.transcript.setPartInputHover(null)) self.dirty = true;
                        }
                        const row: u16 = @intCast(mouse.row);
                        const col: u16 = @intCast(mouse.col);
                        if (mouse.type == .press and mouse.button == .left) switch (self.info.click(row, col)) {
                            .none => {},
                            .copy => |copy| {
                                try self.copyText(copy.value, copy.name);
                                self.dirty = true;
                                self.urgent_frame = true;
                            },
                            .close => {
                                self.info.close();
                                self.dirty = true;
                                self.urgent_frame = true;
                            },
                        };
                        const hover_state = self.info.setHover(row, col);
                        if (hover_state.changed) {
                            self.dirty = true;
                            self.urgent_frame = true;
                        }
                        self.showShape(if (hover_state.hovered) .pointer else .default);
                        try self.leaveSplits(&.{});
                        return true;
                    }
                    if (self.dialogs.hasModal()) {
                        if (mouse.type == .press and mouse.button == .left and mouse.row >= 0 and mouse.col >= 0) {
                            switch (try self.dialogs.handleModalClick(@intCast(mouse.row), @intCast(mouse.col))) {
                                .none, .ignored => {},
                                .handled => {
                                    self.dirty = true;
                                    self.urgent_frame = true;
                                    return true;
                                },
                                .toggle_sessions_scope => {},
                                .answered => |answered| {
                                    const res = try self.answer(answered);
                                    self.dirty = true;
                                    self.urgent_frame = true;
                                    switch (res) {
                                        .quit => {
                                            self.outcome = .quit;
                                            return false;
                                        },
                                        .new_session => {
                                            self.outcome = .new_session;
                                            return false;
                                        },
                                        .switch_session => {
                                            self.outcome = .switch_session;
                                            return false;
                                        },
                                        .@"suspend" => try self.suspendProcess(),
                                        .passed, .handled => {},
                                    }
                                    return true;
                                },
                            }
                        }
                        try self.route(mouse);
                        return true;
                    }
                    if (try self.handleTabBarMouse(mouse)) {
                        try self.leaveSplits(&.{});
                        return true;
                    }
                    if (mouse.type == .press and mouse.button == .left and mouse.row >= 0 and mouse.col >= 0) {
                        switch (try self.dialogs.handleClick(@intCast(mouse.row), @intCast(mouse.col))) {
                            .none, .ignored => {},
                            .handled => {
                                self.dirty = true;
                                self.urgent_frame = true;
                                return true;
                            },
                            .toggle_sessions_scope => {},
                            .answered => |answered| {
                                _ = try self.answer(answered);
                                self.dirty = true;
                                self.urgent_frame = true;
                                return true;
                            },
                        }
                    }
                    if (try self.handlePaneBarMouse(mouse)) {
                        try self.leaveSplits(&.{});
                        return true;
                    }
                    if (mouse.type == .press) {
                        if (try self.paneAt(mouse)) |pane| if (pane != self.pane) try self.focusPane(pane);
                    }
                    try self.route(mouse);
                    try self.equalizeSplit(mouse);
                    try self.showSender();
                    if (self.dirty) self.urgent_frame = true;
                },
            },
            .winsize => |size| try self.resize(size),
            .paste => |text| {
                defer self.gpa.free(text);
                try self.applyPaste(text);
            },
            .clipboard => |contents| {
                defer contents.deinit(self.gpa);
                try self.applyClipboard(contents);
            },
            .clipboard_types => |types| {
                defer types.deinit(self.gpa);
                try self.handleClipboardTypes(types);
            },
            .clipboard_error => |err| try self.handleClipboardError(err),
            .clipboard_write => |status| {
                if (self.opened) try self.vx.handleClipboardWrite(self.tty.writer(), status);
                if (status == .done) try self.showToast(.info, "Copied to clipboard", .{});
            },
            .color_report => |report| {
                self.palette.record(report);
                if (std.meta.eql(report.kind, palette_kinds[palette_kinds.len - 1])) self.colors_pending = false;
                _ = self.vx.recordColor(report);
                self.screen.palette = &self.palette;
                self.dirty = true;
                try self.armReveals();
            },
            .cap_kitty_graphics_features => {
                self.syncGraphicsCaps();
                try self.armReveals();
            },
            .graphics_reply => |reply| if (self.vx.handleGraphicsReply(reply)) {
                self.dirty = true;
                self.urgent_frame = true;
            },
            .core => |delivery| {
                defer if (delivery.agent) |agent| self.gpa.free(agent);
                const update = delivery.message;
                const tag = std.meta.activeTag(update);
                const feed = if (delivery.agent) |agent| self.feedOf(agent) orelse {
                    update.deinit(self.gpa);
                    return true;
                } else self.feedOf(self.rootId()) orelse self.pane.feed;
                switch (update) {
                    .response => |response| if (try self.receive(response)) {
                        self.attached = false;
                        self.outcome = .restart;
                        return false;
                    },
                    .prompts_returned => |returned| {
                        defer owned.deinit(self.gpa, returned);
                        for (returned.queue_refs) |ref| {
                            if (feed.takeQueued(ref)) |entry| Feed.freeQueued(self.gpa, entry);
                        }
                        try self.promptPane(feed).restore(
                            returned.text,
                            returned.attachments,
                            self.attachment_providers,
                        );
                    },
                    .ui_options => |opts| {
                        defer self.gpa.free(opts.text);
                        try self.useOptions(opts.text);
                        self.dirty = true;
                    },
                    .restart_pending => |pending| {
                        defer owned.deinit(self.gpa, pending);
                        switch (pending) {
                            .none => self.clearRestartPending(),
                            .waiting => |reason| try self.setRestartPending(.waiting, reason),
                            .forcing => |reason| try self.setRestartPending(.forcing, reason),
                        }
                    },
                    .action_cancel => {},
                    .restarting => {
                        self.clearRestartPending();
                        self.attached = false;
                        self.outcome = .restart;
                        return false;
                    },
                    .action_run => |action| {
                        defer self.gpa.free(action.name);
                        defer self.gpa.free(action.args.text);
                        const known = std.meta.stringToEnum(UiAction, action.name) != null;
                        const outcome = try self.runUiAction(action.name, action.args.text);
                        if (outcome == .@"suspend") try self.suspendProcess();
                        try self.enqueue(.{ .action_reply = if (!known)
                            .{ .id = action.id, .outcome = .{
                                .@"error" = try self.gpa.dupe(u8, "unknown action"),
                            } }
                        else
                            .{ .id = action.id } });
                        switch (outcome) {
                            .quit => {
                                self.outcome = .quit;
                                return false;
                            },
                            .new_session => {
                                self.outcome = .new_session;
                                return false;
                            },
                            .switch_session => {
                                self.outcome = .switch_session;
                                return false;
                            },
                            .@"suspend", .passed, .handled => {},
                        }
                    },
                    .replay_started => |rs| {
                        const at_end = rs.to != null and rs.to == rs.last;
                        if (!at_end and (feed.loading != null or rs.to != null)) {
                            feed.transcript.beginPage();
                        } else {
                            self.resetTranscript(feed, .keep_notices);
                            feed.loading = null;
                            feed.transcript.running = self.feedTurn(feed).started_ms != null;
                            if (feed == self.pane.feed) self.cancelPendingKeys();
                        }
                        feed.replaying = true;
                    },
                    .replay_ended => |re| {
                        feed.replaying = false;
                        if (feed.transcript.staging) {
                            try self.finishPage(feed, re);
                        } else {
                            try feed.transcript.addGapsBefore(re.from orelse 0);
                            if (self.ended_notice) |text| {
                                self.ended_notice = null;
                                defer self.gpa.free(text);
                                try self.note(feed, .err, text);
                                try self.note(feed, .info, "The conversation above is what the session file recorded");
                            }
                            self.toBottom(feed);
                            if (feed.hasGaps()) try self.findCompactions(feed, null);
                        }
                        self.syncTranscriptJobs(feed);
                        feed.transcript.finishReplay(std.Io.Clock.awake.now(self.io).toMilliseconds());
                        try self.syncAgentLines(feed);
                        try self.resolvePendingOpenCall(feed);
                        if (feed.transcript.items.items.len < replay_min_items) try self.loadLastGap(feed);
                    },
                    .user_message => |prompt| try self.takeMessage(feed, .{
                        .id = prompt.id,
                        .queue_ref = prompt.queue_ref,
                        .queued = prompt.queued,
                        .time = prompt.time orelse 0,
                    }, if (prompt.text) |text| .{ .prompt = .{
                        .text = text,
                        .occurrences = prompt.occurrences,
                        .payloads = prompt.payloads,
                        .time = prompt.time orelse 0,
                    } } else null),
                    .post => |post| try self.takeMessage(feed, .{
                        .id = post.id,
                        .queue_ref = post.queue_ref,
                        .queued = post.queued,
                        .time = post.time orelse 0,
                    }, if (post.text) |text| .{ .post = .{
                        .name = post.name,
                        .text = text,
                        .origin = post.origin,
                        .from_agent = post.from_agent,
                        .time = post.time orelse 0,
                    } } else blk: {
                        self.gpa.free(post.name);
                        self.gpa.free(post.from_agent);
                        break :blk null;
                    }),
                    .usage => {
                        if (feed.usage) |old| old.deinit(self.gpa);
                        feed.usage = update;
                    },
                    .vars => |json| {
                        defer self.gpa.free(json.text);
                        try self.useVars(&self.vars, json.text);
                    },
                    .attachment_providers => |list| {
                        try self.setAttachmentProviders(list);
                    },
                    .agent_vars => |json| {
                        defer self.gpa.free(json.text);
                        try self.useVars(&feed.vars, json.text);
                    },
                    .dialog_opened => |dialog| {
                        const had_pending = self.keymap.pending_keys_len > 0;
                        self.cancelPendingKeys();
                        const id = dialog.id;
                        const label = self.askerLabel(dialog.agent);
                        try self.dialogs.show(try dialog_view.Dialog.take(self.gpa, dialog), .core);
                        try self.dialogs.setLabel(.core, id, label);
                        try self.syncAllAgentLines();
                        if (had_pending) try self.showChrome();
                    },
                    .dialog_closed => |id| {
                        self.dialogs.close(.core, id);
                        try self.syncAllAgentLines();
                    },
                    .surface_updated => |surf| try self.onSurfaceUpdate(surf),
                    .surface_removed => |rem| try self.onSurfaceRemove(rem),
                    .agent_started, .agent_updated => |snapshot| try self.useAgent(snapshot),
                    .agent_removed => |id| self.onAgentRemove(id),
                    .job_started => |job| try self.onJobStart(job),
                    .job_ended => |ended| self.onJobEnd(ended),
                    .job_removed => |id| self.onJobRemove(id),
                    .actions => {
                        if (feed.available) |old| old.deinit(self.gpa);
                        feed.available = update;
                        if (try self.conversions.useActions(update.actions)) self.relayout();
                        _ = try self.showHints(feed, .fresh);
                    },
                    .session_updated => |info| {
                        self.cancelPendingKeys();
                        if (self.session) |*session| {
                            self.gpa.free(session.cwd);
                            session.cwd = info.cwd;
                        } else update.deinit(self.gpa);
                    },
                    .selection => |selection| try self.select(selection),
                    .models => |list| if (self.session) |*session| {
                        (protocol.Message{ .models = session.models }).deinit(self.gpa);
                        session.models = list;
                        self.closeActionFlowIf(.pick_model);
                        self.closeActionFlowIf(.pick_thinking);
                    } else update.deinit(self.gpa),
                    .notice => |notice| try self.showNotice(if (delivery.agent != null) feed else null, notice),
                    .messages_dropped => {
                        self.clearTranscript();
                        for (self.workspace.feeds.items) |each| if (each.surface == null) try self.requestReplay(each);
                        self.clearJobs();
                        self.jobsChanged();
                        self.clearVars();
                        self.clearReportedSurfaceViews();
                    },
                    .tool_call => |call| {
                        self.screen.dropFrame();
                        self.dropFrames(feed);
                        const id = call.call_id.ptr;
                        const was_present = feed.transcript.hasCall(call.call_id);
                        feed.transcript.apply(update);
                        if (!was_present and !feed.transcript.staging) {
                            const items = feed.transcript.items.items;
                            var at = items.len;
                            while (at > 0) {
                                at -= 1;
                                if (items[at] == .tool and items[at].tool.id.ptr == id) {
                                    for (self.workspace.panes.items) |pane| {
                                        if (pane.feed == feed) pane.view.inserted(at);
                                    }
                                    break;
                                }
                            }
                        }
                    },
                    .tool_progress => |prog| {
                        self.screen.dropFrame();
                        self.dropFrames(feed);
                        const updated_job = self.onToolProgress(prog);
                        feed.transcript.apply(update);
                        if (updated_job and !feed.replaying) try self.showChrome();
                    },
                    .reply_started => feed.transcript.apply(update),
                    .reply_finished => {},
                    .reply,
                    .text_delta,
                    .thinking_delta,
                    .stream_discarded,
                    .tool_started,
                    .tool_output,
                    .tool_result,
                    .display,
                    .compaction,
                    => {
                        self.screen.dropFrame();
                        self.dropFrames(feed);
                        const output = !feed.replaying and feed.transcript.isOutput(update);
                        feed.transcript.apply(update);
                        if (output) self.noteOutput(feed);
                    },
                }
                switch (tag) {
                    .tool_call,
                    .tool_started,
                    .tool_result,
                    .stream_discarded,
                    .replay_ended,
                    => if (!feed.replaying) try self.armReveals(),
                    .agent_updated => try self.armReveals(),
                    .job_started,
                    .job_ended,
                    .job_removed,
                    => if (!self.pane.feed.replaying) try self.armReveals(),
                    else => {},
                }
                switch (tag) {
                    .usage,
                    .agent_vars,
                    .tool_started,
                    .tool_result,
                    .prompts_returned,
                    .actions,
                    .replay_ended,
                    => if (!feed.replaying) try self.showChrome(),
                    .response,
                    .session_updated,
                    .selection,
                    .models,
                    .vars,
                    .attachment_providers,
                    .agent_updated,
                    .agent_removed,
                    .job_started,
                    .job_ended,
                    .job_removed,
                    .messages_dropped,
                    => if (!self.pane.feed.replaying) try self.showChrome(),
                    else => {},
                }
            },
            .core_ended => |output| {
                self.cancelPendingKeys();
                for (self.workspace.feeds.items) |feed| {
                    feed.transcript.discardPage();
                    feed.replaying = false;
                    feed.loading = null;
                    feed.clearPendingOpenCall(self.gpa);
                }
                if (self.end_reason) |old| self.gpa.free(old);
                self.end_reason = output;
                self.outcome = if (self.core_answered) .core_ended else .core_failed;
                self.clearAgents();
                self.clearJobs();
                self.jobsChanged();
                try self.coreEnded(output);
                try self.showChrome();
                return false;
            },
            .tick => |widget| {
                self.ctx.consume_event = false;
                self.ctx.redraw = true;
                self.ctx.phase = .at_target;
                try widget.handleEvent(&self.ctx, .tick);
                try self.runCommands();
            },
            .syntax_ready => {
                if (self.languages.drainReady()) self.onSyntaxReady();
                _ = self.drainSyntaxNotices();
            },
        }
        return true;
    }

    /// Receive a response from the core. Returns true if the core restarted in
    /// response to a restart request.
    fn receive(self: *Tui, response: protocol.Response) !bool {
        const index = for (self.pending.items, 0..) |sent, at| {
            if (sent.id == response.id) break at;
        } else {
            response.deinit(self.gpa);
            return false;
        };
        const sent = self.pending.orderedRemove(index);
        if (self.restart_id == sent.id) self.restart_id = null;
        self.sendBacklog();
        try self.sendWaitingSearches();
        if (sent.complete) |comp| {
            defer comp.deinit(self.gpa);
            defer response.deinit(self.gpa);
            try self.handleCompleteReply(comp, response.outcome);
            return false;
        }
        const converted: Conversions.Result = switch (response.outcome) {
            .err => .failed,
            .result => |result| switch (result) {
                .action_run => |json| .{ .block = json.text },
                .content_read => |found| .{ .content = found },
                else => .failed,
            },
        };
        if (try self.conversions.settle(sent.id, converted)) |changed| {
            response.deinit(self.gpa);
            if (changed) self.relayout();
            try self.requestConversions();
            return false;
        }
        for (self.workspace.feeds.items) |feed| {
            const loading = feed.loading orelse continue;
            if (loading.id == sent.id and response.outcome == .err) {
                feed.loading = null;
                feed.transcript.failGaps(loading.range);
                feed.clearPendingOpenCall(self.gpa);
            }
        }
        switch (response.outcome) {
            .err => |err| {
                defer self.gpa.free(err.message);
                if (self.search.request == response.id) {
                    self.search.request = null;
                    self.search.failed = true;
                    if (self.search.stale) try self.runSearch(false);
                    return false;
                }
                for (self.workspace.feeds.items) |feed| if (feed.finding_compactions == response.id) {
                    feed.finding_compactions = null;
                    return false;
                };
                if (self.action_flow) |*flow| {
                    if (flow.pending_options_id == response.id) {
                        self.clearActionFlow();
                        if (err.message.len > 0) try self.notify(err.message);
                    }
                }
                if (sent.prompt) |prompt| {
                    defer prompt.deinit(self.gpa);
                    const pane = if (prompt.feed) |feed| self.promptPane(feed) else self.pane;
                    try pane.restore(prompt.text, prompt.items, self.attachment_providers);
                }
                switch (err.code) {
                    .already_attached => return error.AlreadyAttached,
                    .incompatible => {
                        self.resetConnection();
                        self.clearPending();
                        return error.IncompatibleCore;
                    },
                    .refused => try self.showToast(.err, "Too many queued prompts; try again later", .{}),
                    .no_model => try self.notify("No model can be used yet"),
                    .busy => try self.showToast(.err, busy, .{}),
                    // The core sent a notice with the reason.
                    .restart_failed,
                    .action_failed,
                    => {},
                    .unreadable => try self.notify("The core sent an answer that this UI cannot read"),
                    .invalid => try self.notify("The core cannot read a request from this UI"),
                    // The action, the dialog, the run or the agent ended before the request reached the core.
                    .unknown_action,
                    .unknown_agent,
                    .unknown_model,
                    .unknown_job,
                    .search_failed,
                    .unsupported,
                    .detached,
                    .not_attached,
                    => {},
                }
            },
            .result => |result| switch (result) {
                .attach => |attached| {
                    var rest = attached.snapshot;
                    rest.session = .{ .model = "", .cwd = "" };
                    defer rest.deinit(self.gpa);
                    defer self.gpa.free(attached.options.text);
                    self.core_answered = true;
                    const previous = self.session;
                    self.session = attached.snapshot.session;
                    defer if (previous) |old| old.deinit(self.gpa);
                    if (previous) |old| try self.showSession(old.id);
                    try self.useOptions(attached.options.text);
                    self.clearVars();
                    try self.useVars(&self.vars, attached.snapshot.session.vars.text);
                    try self.useSnapshot(&rest);
                    try self.subscribeSession();
                    for (self.workspace.feeds.items) |feed| if (feed.surface == null) try self.subscribe(feed);
                },
                .prompt_send => {
                    const prompt = sent.prompt.?;
                    defer prompt.deinit(self.gpa);
                    if (prompt.feed) |feed| {
                        if (self.feedTurn(feed).started_ms == null) self.toBottom(feed);
                    }
                },
                .sandbox_run => |checked| checked.deinit(self.gpa),
                .status => |reported| {
                    defer reported.deinit(self.gpa);
                    if (reported.details) |details| try self.openSessionInfo(details, reported.usage);
                },

                .restart => |r| {
                    defer owned.deinit(self.gpa, r);
                    switch (r) {
                        .cancelled => {
                            self.clearRestartPending();
                            return false;
                        },
                        .reloaded => {
                            self.clearRestartPending();
                            self.restart_id = null;
                            try self.showToast(.info, "Reloaded configuration and extensions", .{});
                            return false;
                        },
                        .restarting => {
                            self.clearRestartPending();
                            return true;
                        },
                        .pending => |reason| {
                            const state: std.meta.Tag(protocol.RestartPending) =
                                if (reason.len == 0) .forcing else .waiting;
                            try self.setRestartPending(state, reason);
                        },
                    }
                },
                .action_run => |json| if (json.text.len > 0) self.gpa.free(json.text),
                .content_read => |found| owned.deinit(self.gpa, found),
                .search => |page| {
                    defer owned.deinit(self.gpa, page);
                    if (self.search.request == response.id)
                        try self.takeSearch(page)
                    else
                        try self.takeCompactions(response.id, page);
                },
                .action_options => |opts| {
                    defer opts.deinit(self.gpa);
                    try self.handleActionOptions(response.id, opts);
                },
                .detach,
                .subscribe,
                .post,
                .unsubscribe,
                .replay,
                .interrupt,
                .agent_update,
                .job_stop,
                .surface_remove,
                .surface_view,
                .dialog_reply,
                .action_reply,
                .stop,
                => {},
            },
        }

        for (self.workspace.feeds.items) |feed| {
            if (feed.pending_open_call != null and
                feed.loading == null and
                !feed.replaying and
                feed.hasGaps())
            {
                try self.loadLastGap(feed);
            }
        }

        return false;
    }

    /// Asks `core` to send its messages to `sink()`. When the core is gone,
    /// `endSink()` receives the reason.
    pub fn attach(self: *Tui, core: protocol.Sink(protocol.Request, .blocking)) !void {
        self.core = core;
        self.core_answered = false;
        const tui_accept_rich = [_][]const u8{
            protocol.ui_content.mime_diff,
            protocol.ui_content.mime_segments,
            protocol.ui_content.mime_input,
            protocol.ui_content.mime_markdown,
            protocol.ui_content.mime_mermaid,
        };
        const tui_accept_fallback = [_][]const u8{
            "text/*",
            "application/json",
            "application/javascript",
            "application/x-javascript",
            "application/ecmascript",
            "application/x-sh",
            "application/x-shellscript",
            "application/x-lua",
            "application/x-python",
            "application/x-ruby",
            "application/typescript",
            "application/yaml",
            "application/x-yaml",
            "application/toml",
            "application/xml",
            "application/sql",
        };
        const options = try std.json.Stringify.valueAlloc(self.gpa, tui_options.Options{}, .{});
        defer self.gpa.free(options);
        const method = try owned.dupe(self.gpa, protocol.Request.Method{ .attach = .{
            .version = protocol.version,
            .name = tui_options.name,
            .options = .{ .text = options },
            .actions = &own_actions,
            .accept = if (self.opened and self.vx.caps.kitty_graphics)
                &(tui_accept_rich ++ [_][]const u8{images.mime_png} ++ tui_accept_fallback)
            else
                &(tui_accept_rich ++ tui_accept_fallback),
            .option_maps = &.{"modes"},
        } });
        if (!self.request(method, null)) {
            (protocol.Request{ .id = 0, .method = method }).deinit(self.gpa);
        }
        self.clearTranscript();
        self.attached = true;
    }

    /// Where a message is: in the queue, or in the transcript.
    const MessageState = struct {
        id: ?u32,
        queue_ref: ?u32,
        queued: bool,
        time: i64,
    };

    /// Shows a prompt or a post in the queue or at the end of the transcript,
    /// taking ownership of `given`. A null `given` leaves the content of the
    /// queued message unchanged.
    fn takeMessage(self: *Tui, feed: *Feed, state: MessageState, given: ?transcripts.Queued.Message) !void {
        const waiting: ?transcripts.Queued = if (state.queue_ref) |ref| feed.takeQueued(ref) else null;
        const show_images = self.opened and self.vx.caps.kitty_graphics;
        var entry: transcripts.Queued = if (given) |message| blk: {
            if (waiting) |old| Feed.freeQueued(self.gpa, old);
            errdefer owned.deinit(self.gpa, message);
            break :blk .{
                .ref = state.queue_ref orelse 0,
                .message = message,
                .pictures = if (show_images and message == .prompt)
                    try feed.transcript.decodePictures(message.prompt.payloads)
                else
                    &.{},
            };
        } else waiting orelse {
            std.log.scoped(.tui).warn("a message without content arrived: queue_ref={?d} id={?d}", .{
                state.queue_ref,
                state.id,
            });
            if (state.queued) return;
            self.screen.dropFrame();
            self.dropFrames(feed);
            feed.transcript.addMissing(state.id, state.time);
            return;
        };
        if (state.queued) {
            errdefer Feed.freeQueued(self.gpa, entry);
            return feed.queued.append(self.gpa, entry);
        }
        switch (entry.message) {
            .prompt => |*prompt| {
                prompt.time = state.time;
                prompt.id = state.id;
                feed.transcript.release();
                try feed.transcript.addUserPictures(prompt.*, entry.pictures, show_images);
                if (waiting != null) self.toBottom(feed);
            },
            .post => |*post| {
                post.time = state.time;
                post.id = state.id;
                self.screen.dropFrame();
                self.dropFrames(feed);
                feed.transcript.addPost(post.*);
                if (!feed.replaying) self.noteOutput(feed);
            },
        }
    }

    /// Clears transcript, usage, and queue state before a fresh attach or after `messages_dropped`.
    fn clearTranscript(self: *Tui) void {
        for (self.workspace.feeds.items) |feed| {
            self.resetTranscript(feed, .all);
            for (feed.queued.items) |entry| Feed.freeQueued(self.gpa, entry);
            feed.queued.clearRetainingCapacity();
            if (feed.usage) |old| old.deinit(self.gpa);
            feed.usage = null;
        }
    }

    fn resetTranscript(self: *Tui, feed: *Feed, mode: enum { all, keep_notices }) void {
        feed.transcript.discardPage();
        feed.replaying = false;
        feed.loading = null;
        feed.finding_compactions = null;
        feed.compactions_wanted = false;
        feed.clearPendingOpenCall(self.gpa);
        self.screen.dropFrame();
        for (self.workspace.panes.items) |pane| if (pane.feed == feed) {
            pane.view.dropFrame();
            pane.view.memo.reset();
            pane.view.unselect();
            pane.view.unseen_below = false;
        };
        switch (mode) {
            .all => feed.transcript.clear(),
            .keep_notices => feed.transcript.clearKeepNotices(),
        }
    }

    /// Shows the state of the session in an attach response, taking ownership
    /// of the fields it transfers from `rest`.
    fn useSnapshot(self: *Tui, rest: *protocol.Snapshot) !void {
        const gpa = self.gpa;
        for (self.workspace.feeds.items) |feed| {
            if (feed.available) |old| old.deinit(gpa);
            feed.available = null;
        }
        if (rest.usage) |usage| if (self.feedOf(self.rootId())) |feed| {
            if (feed.usage) |old| old.deinit(gpa);
            feed.usage = .{ .usage = usage };
            rest.usage = null;
        };
        self.clearAgents();
        self.done = false;
        const snapshots = rest.agents;
        rest.agents = &.{};
        defer gpa.free(snapshots);
        try self.agents.ensureUnusedCapacity(gpa, snapshots.len);
        for (snapshots) |snapshot| self.agents.appendAssumeCapacity(snapshot.agent);
        defer for (snapshots) |snapshot| snapshot.state.deinit(gpa);
        for (snapshots) |snapshot| try self.useState(snapshot.agent.id, snapshot.state);
        for (snapshots) |snapshot| try self.showAgentLine(snapshot.agent);
        self.clearJobs();
        try self.jobs.appendSlice(gpa, rest.jobs);
        gpa.free(rest.jobs);
        rest.jobs = &.{};
        self.jobsChanged();
        self.clearSurfaces();
        const incoming_surfaces = rest.surfaces;
        rest.surfaces = &.{};
        defer gpa.free(incoming_surfaces);
        try self.surfaces.appendSlice(gpa, incoming_surfaces);
        for (self.surfaces.items) |surf| {
            if (self.workspace.surfaceFeed(surf.id)) |feed| {
                const heading = if (surf.title.len > 0) surf.title else surf.id;
                self.workspace.holdPlaces(feed);
                feed.transcript.setSurface(heading, surf.parts, &self.conversions);
                self.workspace.dropFrames(feed);
            }
        }
        const incoming_providers = rest.attachment_providers;
        rest.attachment_providers = &.{};
        try self.setAttachmentProviders(incoming_providers);
        const shown = rest.dialogs;
        rest.dialogs = &.{};
        defer gpa.free(shown);
        var next_dialog: usize = 0;
        errdefer for (shown[next_dialog..]) |left| left.deinit(gpa);
        for (shown) |dialog| {
            next_dialog += 1;
            const label = self.askerLabel(dialog.agent);
            try self.dialogs.show(try dialog_view.Dialog.take(self.gpa, dialog), .core);
            try self.dialogs.setLabel(.core, dialog.id, label);
        }
        for (self.workspace.feeds.items) |feed| _ = try self.showHints(feed, .fresh);
        try self.showChrome();
    }

    fn syncFeedRun(self: *Tui, feed: *Feed) !void {
        const agent_turn = self.feedTurn(feed);
        feed.transcript.setRunning(agent_turn.started_ms != null);
        if (feed.failure) |text| self.gpa.free(text);
        feed.failure = if (agent_turn.failure) |text| try self.gpa.dupe(u8, text) else null;
        _ = try self.showActivity(feed);
    }

    /// Subscribes to the session's state, which also arrives when no pane shows
    /// an agent.
    fn subscribeSession(self: *Tui) !void {
        const events = try self.gpa.dupe(protocol.Event, &session_events);
        try self.enqueue(.{ .subscribe = .{ .events = events } });
    }

    fn subscribe(self: *Tui, feed: *Feed) !void {
        if (self.session == null) return;
        feed.loading = null;
        feed.clearPendingOpenCall(self.gpa);
        try self.enqueue(.{ .subscribe = .{ .agent = try self.gpa.dupe(u8, self.agentOf(feed)) } });
        try self.requestReplay(feed);
    }

    /// Requests the last page of the feed's transcript.
    fn requestReplay(self: *Tui, feed: *Feed) !void {
        if (self.session == null) return;
        try self.enqueue(.{ .replay = .{
            .agent = try self.gpa.dupe(u8, self.agentOf(feed)),
            .limit = replay_page_limit,
        } });
    }

    /// Sends `method` when the core has room for it, or else after the
    /// requests that wait before it. Takes ownership of `method`.
    fn enqueue(self: *Tui, method: protocol.Request.Method) !void {
        if (self.canRequest()) {
            if (!self.request(method, null)) (protocol.Request{ .id = 0, .method = method }).deinit(self.gpa);
            return;
        }
        self.backlog.append(self.gpa, method) catch |err| {
            (protocol.Request{ .id = 0, .method = method }).deinit(self.gpa);
            return err;
        };
    }

    /// Sends the requests that wait, while the core has room for them.
    fn sendBacklog(self: *Tui) void {
        var sent: usize = 0;
        defer self.backlog.replaceRangeAssumeCapacity(0, sent, &.{});
        while (sent < self.backlog.items.len and self.hasRoom()) : (sent += 1) {
            const method = self.backlog.items[sent];
            if (!self.request(method, null)) (protocol.Request{ .id = 0, .method = method }).deinit(self.gpa);
        }
    }

    /// Sends the searches that found no room for a request.
    fn sendWaitingSearches(self: *Tui) !void {
        if (self.search.stale and self.search.request == null) try self.runSearch(false);
        for (self.workspace.feeds.items) |feed| {
            if (feed.compactions_wanted) try self.findCompactions(feed, null);
        }
    }

    fn finishPage(self: *Tui, feed: *Feed, page: protocol.ReplayPage) !void {
        const settled = if (feed.loading) |loading| loading.settled(page) else page;
        feed.loading = null;
        const splice = try feed.transcript.finishPage(settled, self.feedTurn(feed).started_ms != null);
        self.applySplice(feed, splice);
    }

    /// Unloads history from each transcript that grew past `max_loaded_bytes`.
    /// Call it after the drawn frame is rendered, since the frame's cells
    /// borrow text that unloading frees.
    fn unloadHistory(self: *Tui) !void {
        for (self.workspace.feeds.items) |feed| {
            if (feed.checked_items == feed.transcript.items.items.len) continue;
            if (try self.unloadCold(feed, self.max_loaded_bytes)) self.dirty = true;
            if (feed.transcript.loadedBytes() > self.max_loaded_bytes) continue;
            feed.checked_items = feed.transcript.items.items.len;
        }
    }

    /// Unloads what showed least recently until `feed` holds at most `limit` bytes.
    /// Returns whether it unloaded anything.
    fn unloadCold(self: *Tui, feed: *Feed, limit: usize) !bool {
        if (feed.replaying or feed.transcript.document) return false;
        var unloaded = false;
        var arena_state: std.heap.ArenaAllocator = .init(self.gpa);
        defer arena_state.deinit();
        while (feed.transcript.loadedBytes() > limit) {
            _ = arena_state.reset(.retain_capacity);
            const arena = arena_state.allocator();
            var needed: std.ArrayList(transcripts.Transcript.Span) = .empty;
            var shown: ?*Pane = null;
            for (self.workspace.panes.items) |pane| if (pane.feed == feed) {
                try pane.view.neededItems(arena, &needed);
                shown = shown orelse pane;
            };
            const segment = try feed.transcript.coldest(arena, needed.items) orelse break;
            const rows = if (shown) |pane| pane.view.rowsOf(segment) else @as(u16, @intCast(segment.len));
            const splice = try feed.transcript.unload(segment, rows);
            self.applySplice(feed, splice);
            unloaded = true;
        }
        return unloaded;
    }

    fn applySplice(self: *Tui, feed: *Feed, splice: transcripts.Transcript.Splice) void {
        for (self.workspace.panes.items) |pane| {
            if (pane.feed == feed) pane.view.spliced(&feed.transcript, splice);
        }
        if (self.wheel) |*wheel| if (wheel.pane.feed == feed) if (wheel.call) |target| {
            wheel.call = switch (target) {
                .tool => |index| if (transcripts.Transcript.shifted(index, splice)) |next|
                    .{ .tool = next }
                else
                    null,
                .attachment => |place| if (transcripts.Transcript.shifted(place.index, splice)) |next|
                    .{ .attachment = .{ .index = next, .att_index = place.att_index } }
                else
                    null,
            };
        };
    }

    /// Requests the entries that `pane` shows or is about to show.
    fn loadShown(self: *Tui, pane: *Pane) !void {
        const range = pane.view.wantedEntries() orelse return;
        try self.loadEntries(pane.feed, range);
    }

    /// Requests the ids of the compactions before the cursor `before`, to mark
    /// them on the scrollbar.
    fn findCompactions(self: *Tui, feed: *Feed, before: ?[]const u8) !void {
        if (self.session == null or !self.attached) return;
        feed.compactions_wanted = !self.canRequest();
        if (feed.compactions_wanted) return;
        const id = self.next_id;
        const search = try owned.dupe(self.gpa, protocol.SearchRequest{
            .agent = self.agentOf(feed),
            .kinds = &.{.compaction},
            .limit = protocol.SearchRequest.max_limit,
            .before = before,
        });
        if (!self.request(.{ .search = search }, null)) return owned.deinit(self.gpa, search);
        feed.finding_compactions = id;
    }

    /// Splits the gaps at the compactions in `page`, and requests the next page.
    fn takeCompactions(self: *Tui, id: protocol.RequestId, page: protocol.SearchResult) !void {
        const feed = for (self.workspace.feeds.items) |feed| {
            if (feed.finding_compactions == id) break feed;
        } else return;
        feed.finding_compactions = null;
        const transcript = &feed.transcript;
        for (page.hits) |hit| try transcript.noteCompaction(hit.id);
        var index = transcript.items.items.len;
        while (index > 0) {
            index -= 1;
            if (transcript.items.items[index] != .gap) continue;
            if (try transcript.splitGap(index)) |splice| self.applySplice(feed, splice);
        }
        if (page.cursor) |cursor| if (page.hits.len > 0) try self.findCompactions(feed, cursor);
    }

    fn loadLastGap(self: *Tui, feed: *Feed) !void {
        const gap = feed.transcript.lastGap() orelse return;
        try self.loadEntries(feed, .{ .to = gap.to });
    }

    /// Requests a page of `range`, unless a page is on its way.
    fn loadEntries(self: *Tui, feed: *Feed, range: transcripts.Transcript.EntryRange) !void {
        if (feed.loading != null or feed.replaying or !self.attached) return;
        if (self.session == null or !self.canRequest()) return;
        const id = self.next_id;
        const method: protocol.Request.Method = .{ .replay = .{
            .agent = try self.gpa.dupe(u8, self.agentOf(feed)),
            .limit = replay_page_limit,
            .from = range.from,
            .to = range.to,
        } };
        if (!self.request(method, null)) {
            (protocol.Request{ .id = 0, .method = method }).deinit(self.gpa);
            return;
        }
        feed.loading = .{ .id = id, .range = range };
    }

    fn resetConnection(self: *Tui) void {
        self.attached = false;
        self.search.reset();
        self.clearSearchMarks();
        _ = self.keymap.popModeNamed("search");
        self.dialogs.clear();
        self.info.close();
        self.clearPaletteEntries();
        self.clearSessionChoices();
        for (self.workspace.panes.items) |pane| {
            pane.view.retry_text = null;
        }
        for (self.workspace.feeds.items) |feed| {
            feed.transcript.discardPage();
            feed.replaying = false;
            feed.loading = null;
            feed.clearPendingOpenCall(self.gpa);
        }
        self.clearRuns();
    }

    /// Detaches the core, restores unrun prompts to their agents' editors
    /// oldest-first and displays the core's final output as a notice.
    fn coreEnded(self: *Tui, output: []const u8) !void {
        self.resetConnection();
        for (self.workspace.feeds.items) |feed| try self.returnPrompts(feed);
        try self.returnPrompts(null);
        self.clearPending();

        const shown = std.mem.trim(u8, output, &std.ascii.whitespace);
        const text = if (shown.len == 0)
            try self.gpa.dupe(u8, "the core stopped")
        else
            try self.gpa.print("the core stopped: {s}", .{shown});
        errdefer self.gpa.free(text);
        try self.note(self.pane.feed, .err, text);
        if (self.ended_notice) |old| self.gpa.free(old);
        self.ended_notice = text;
    }

    /// Moves the prompts for `feed` that did not run to a pane on it, oldest
    /// first: the queued prompts, then the unanswered ones. A null `feed`
    /// moves the unanswered prompts whose feed was freed to the focused pane.
    fn returnPrompts(self: *Tui, feed: ?*Feed) !void {
        var waiting: std.ArrayList(u8) = .empty;
        defer waiting.deinit(self.gpa);
        var waiting_items: std.ArrayList(attachments.PromptAttachment) = .empty;
        defer {
            for (waiting_items.items) |item| item.deinit(self.gpa);
            waiting_items.deinit(self.gpa);
        }
        if (feed) |shown| {
            for (shown.queued.items) |entry| {
                const prompt = switch (entry.message) {
                    .prompt => |prompt| prompt,
                    .post => continue,
                };
                const base: u32 = @intCast(@min(waiting.items.len, std.math.maxInt(u32)));
                var placed: u32 = base;
                if (std.mem.trim(u8, prompt.text, &std.ascii.whitespace).len > 0) {
                    if (waiting.items.len > 0) {
                        try waiting.appendSlice(self.gpa, "\n\n");
                        placed = @intCast(@min(waiting.items.len, std.math.maxInt(u32)));
                    }
                    try waiting.appendSlice(self.gpa, prompt.text);
                }
                const back = try attachments.toSubmitted(self.gpa, prompt.occurrences, prompt.payloads);
                defer self.gpa.free(back);
                errdefer for (back) |item| item.deinit(self.gpa);
                for (back) |item| {
                    var rebased = item;
                    if (rebased.range) |range| rebased.range = attachments.rebaseRange(range, placed);
                    try waiting_items.append(self.gpa, rebased);
                }
            }
            for (shown.queued.items) |entry| Feed.freeQueued(self.gpa, entry);
            shown.queued.clearRetainingCapacity();
        }
        for (self.pending.items) |sent| if (sent.prompt) |prompt| {
            if (prompt.feed != feed) continue;
            const base: u32 = @intCast(@min(waiting.items.len, std.math.maxInt(u32)));
            var placed: u32 = base;
            if (std.mem.trim(u8, prompt.text, &std.ascii.whitespace).len > 0) {
                if (waiting.items.len > 0) {
                    try waiting.appendSlice(self.gpa, "\n\n");
                    placed = @intCast(@min(waiting.items.len, std.math.maxInt(u32)));
                }
                try waiting.appendSlice(self.gpa, prompt.text);
            }
            for (prompt.items) |item| {
                var copy = try item.dupe(self.gpa);
                if (copy.range) |range| copy.range = attachments.rebaseRange(range, placed);
                try waiting_items.append(self.gpa, copy);
            }
        };
        const pane = if (feed) |shown| self.promptPane(shown) else self.pane;
        try pane.restore(waiting.items, waiting_items.items, self.attachment_providers);
    }

    /// Detaches from the core and frees the core messages that arrive until
    /// the core answers. Other events in the queue are dropped too.
    pub fn detach(self: *Tui) void {
        self.leave(.detach);
    }

    fn leave(self: *Tui, method: protocol.Request.Method) void {
        if (!self.attached) {
            return;
        }
        self.resetConnection();
        defer self.clearPending();
        const id = self.next_id;
        if (!self.request(method, null)) {
            return;
        }
        while (self.loop.nextEvent()) |event| switch (event) {
            .core => |delivery| {
                defer delivery.deinit(self.gpa);
                switch (delivery.message) {
                    .response => |response| if (response.id == id) return,
                    .prompts_returned => |returned| {
                        const feed = if (delivery.agent) |agent| self.feedOf(agent) else null;
                        const pane = if (feed) |shown| self.promptPane(shown) else self.pane;
                        // ziglint-ignore: Z026 -- best-effort prompt restore while detaching
                        pane.restore(returned.text, returned.attachments, self.attachment_providers) catch {};
                    },
                    else => {},
                }
            },
            .core_ended => |output| {
                self.gpa.free(output);
                return;
            },
            else => self.deinitEvent(event),
        } else |_| {}
    }

    fn clearPending(self: *Tui) void {
        self.restart_id = null;
        self.clearRestartPending();
        for (self.pending.items) |sent| {
            if (sent.prompt) |prompt| prompt.deinit(self.gpa);
            if (sent.complete) |comp| comp.deinit(self.gpa);
        }
        self.pending.clearRetainingCapacity();
        self.conversions.disconnected();
        for (self.backlog.items) |method| (protocol.Request{ .id = 0, .method = method }).deinit(self.gpa);
        self.backlog.clearRetainingCapacity();
    }

    /// Whether a request can go to the core now, after the requests that wait.
    fn canRequest(self: *const Tui) bool {
        return self.backlog.items.len == 0 and self.hasRoom();
    }

    /// Whether another request can wait for a response. It keeps a slot free
    /// for `detach`. A core that restarts reads nothing until it answers, so
    /// a later request could reach the next core.
    fn hasRoom(self: *const Tui) bool {
        return self.restart_id == null and self.pending.items.len < pending_max - 1;
    }

    fn workspaceDefaults(self: *Tui) Workspace.Defaults {
        return .{
            .languages = &self.languages,
            .look = self.screen.look,
            .thinking = self.options.thinking,
            .tools = self.options.tools,
            .tool_group_min = self.options.tool_group_min,
            .timestamps = self.options.timestamps,
        };
    }

    /// Shows the sender of the prompt that a click in the focused pane named.
    fn showSender(self: *Tui) !void {
        const transcript = &self.pane.feed.transcript;
        const index = transcript.opened orelse return;
        transcript.opened = null;
        if (index >= transcript.items.items.len or transcript.items.items[index] != .user) return;
        const from = try self.gpa.dupe(u8, transcript.items.items[index].user.from);
        defer self.gpa.free(from);
        try self.showAgent(self.pane, from);
    }

    /// Switches `pane` to show `agent`, unsubscribing from its previous agent
    /// when no other pane displays it.
    pub fn showAgent(self: *Tui, pane: *Pane, agent: []const u8) !void {
        if (pane == self.pane) _ = pane.feed.transcript.blurPartInput();
        const result = try self.workspace.showAgent(
            self.gpa,
            pane,
            agent,
            self.rootId(),
            self.workspaceDefaults(),
        ) orelse return;
        if (self.wheel) |wheel| if (wheel.pane == pane) {
            self.wheel = null;
        };
        self.clearSplitState();
        self.screen.dropFrame();
        var drop_err: ?anyerror = null;
        if (result.orphan) |old_feed| {
            defer self.dropFeed(old_feed);
            if (old_feed.surface == null and self.session != null) {
                if (self.gpa.dupe(u8, self.agentOf(old_feed))) |id| {
                    self.enqueue(.{ .unsubscribe = id }) catch |err| {
                        drop_err = err;
                    };
                } else |err| {
                    drop_err = err;
                }
            }
        }
        if (result.subscribe) |next_feed| {
            try self.syncFeedRun(next_feed);
            try self.subscribe(next_feed);
        }
        if (pane == self.pane) try self.focusPane(pane) else {
            pane.completion.dismiss();
            pane.completion_menu.reset();
            self.dirty = true;
            try self.showChrome();
        }
        if (drop_err) |err| return err;
    }

    pub fn openPane(self: *Tui, agent: []const u8, split: Split) !void {
        const opened = try self.workspace.openPane(
            self.gpa,
            self.io,
            agent,
            self.rootId(),
            split,
            self.workspaceDefaults(),
            self.screen.area(self.width, self.height),
            self.width,
            self.height,
        ) orelse {
            try open_pane_tw.check(.notify_refused);
            return self.showToast(.err, "The screen has no room for another pane there", .{});
        };
        self.clearSplitState();
        self.screen.dropFrame();
        try open_pane_tw.check(.focus);
        if (opened.subscribe) |feed| try self.syncFeedRun(feed);
        try self.focusPane(opened.pane);
        if (opened.subscribe) |feed| try self.subscribe(feed);
    }

    fn currentTab(self: *const Tui) *Tab {
        return self.workspace.currentTab();
    }

    /// Where each pane of the current tab shows on the screen, in layout
    /// order. With a zoom, only the focused pane shows.
    pub fn placement(self: *const Tui, gpa: std.mem.Allocator) ![]layout.Tree(*Pane).Placed {
        return self.placementIn(gpa, self.width, self.height);
    }

    fn placementIn(self: *const Tui, gpa: std.mem.Allocator, width: u16, height: u16) ![]layout.Tree(*Pane).Placed {
        std.debug.assert(self.pane == self.workspace.pane);
        return self.workspace.placement(gpa, self.screen.area(width, height));
    }

    const TabDrag = struct {
        index: u16,
        start_col: u16,
        dragging: bool = false,
    };

    const tab_drag_threshold: u16 = 2;

    fn handleTabBarMouse(self: *Tui, mouse: vaxis.Mouse) !bool {
        if (self.tab_drag != null) return self.continueTabDrag(mouse);
        if (self.workspace.tabs.items.len < 2 or !self.dialogs.isEmpty()) {
            self.clearTabHover();
            return false;
        }
        if (mouse.row < 0 or mouse.row >= self.screen.tab_layout.rows or mouse.col < 0) {
            self.clearTabHover();
            return false;
        }
        const row: u16 = @intCast(mouse.row);
        const col: u16 = @intCast(mouse.col);
        const hit = self.screen.tabBarHit(row, col);
        self.setTabHover(hit);
        self.showShape(if (hit != null) .pointer else .default);
        if (mouse.type != .press) return true;
        return self.pressTabBar(mouse.button, col, hit);
    }

    fn continueTabDrag(self: *Tui, mouse: vaxis.Mouse) !bool {
        var drag = self.tab_drag orelse return false;
        const col: u16 = if (mouse.col < 0) 0 else @intCast(mouse.col);
        switch (mouse.type) {
            .drag => {
                if (!drag.dragging) {
                    const delta = if (col >= drag.start_col) col - drag.start_col else drag.start_col - col;
                    if (delta >= tab_drag_threshold) {
                        drag.dragging = true;
                        self.screen.dragging_tab = drag.index;
                        self.dirty = true;
                        self.urgent_frame = true;
                    }
                }
                if (drag.dragging) {
                    self.showShape(.grabbing);
                    const target = self.screen.tabDragTarget(col, drag.index);
                    if (target != drag.index and self.workspace.moveTab(drag.index, target)) {
                        drag.index = target;
                        self.screen.dragging_tab = target;
                        self.dirty = true;
                        self.urgent_frame = true;
                    }
                }
                self.tab_drag = drag;
            },
            .release => {
                self.tab_drag = null;
                self.screen.dragging_tab = null;
                self.dirty = true;
                self.urgent_frame = true;
                const switch_tab = !drag.dragging and
                    drag.index < self.workspace.tabs.items.len and
                    drag.index != self.workspace.tab;
                if (switch_tab) try self.showTab(drag.index);
            },
            .motion, .press => self.stopTabDrag(),
        }
        return true;
    }

    fn stopTabDrag(self: *Tui) void {
        if (self.tab_drag == null) return;
        self.tab_drag = null;
        self.screen.dragging_tab = null;
        self.dirty = true;
    }

    fn pressTabBar(self: *Tui, button: vaxis.Mouse.Button, col: u16, hit: ?Screen.TabHit) !bool {
        switch (button) {
            .left => {
                const target = hit orelse return true;
                switch (target) {
                    .tab => |idx| self.tab_drag = .{ .index = idx, .start_col = col },
                    .close => |idx| try self.closeTabAt(idx),
                    .new_tab => try self.openNewTabPicker(),
                    .scroll_left => if (self.screen.tab_scroll > 0) {
                        self.screen.tab_scroll -= 1;
                        self.dirty = true;
                        self.urgent_frame = true;
                    },
                    .scroll_right => if (self.screen.tab_layout.can_scroll_right) {
                        self.screen.tab_scroll += 1;
                        self.dirty = true;
                        self.urgent_frame = true;
                    },
                }
            },
            .middle => {
                const target = hit orelse return true;
                switch (target) {
                    .tab, .close => |idx| try self.closeTabAt(idx),
                    else => {},
                }
            },
            .wheel_up, .wheel_left => {
                if (self.screen.tab_layout.overflowing) {
                    if (self.screen.tab_scroll > 0) {
                        self.screen.tab_scroll -= 1;
                        self.dirty = true;
                        self.urgent_frame = true;
                    }
                } else {
                    const count = self.workspace.tabs.items.len;
                    const prev: u16 = if (self.workspace.tab == 0) @intCast(count - 1) else self.workspace.tab - 1;
                    try self.showTab(prev);
                }
            },
            .wheel_down, .wheel_right => {
                if (self.screen.tab_layout.overflowing) {
                    if (self.screen.tab_layout.can_scroll_right) {
                        self.screen.tab_scroll += 1;
                        self.dirty = true;
                        self.urgent_frame = true;
                    }
                } else {
                    const count = self.workspace.tabs.items.len;
                    const next: u16 = @intCast((self.workspace.tab + 1) % count);
                    try self.showTab(next);
                }
            },
            else => {},
        }
        return true;
    }

    fn clearTabHover(self: *Tui) void {
        if (self.screen.hovered_tab == null) return;
        self.screen.hovered_tab = null;
        self.dirty = true;
    }

    fn setTabHover(self: *Tui, next: ?Screen.TabHit) void {
        const changed = if (self.screen.hovered_tab) |prev|
            if (next) |n| !prev.eql(n) else true
        else
            next != null;
        if (!changed) return;
        self.screen.hovered_tab = next;
        self.dirty = true;
        self.urgent_frame = true;
    }

    /// The pane under the pointer while several panes show.
    fn paneAt(self: *const Tui, mouse: vaxis.Mouse) !?*Pane {
        return self.workspace.paneAt(self.gpa, self.screen.area(self.width, self.height), mouse.col, mouse.row);
    }

    /// Moves the focus to the pane in `direction` from the focused one, or
    /// to the next one in layout order.
    fn focusToward(self: *Tui, to: FocusTarget) !void {
        const target = try self.workspace.neighborPane(
            self.gpa,
            self.screen.area(self.width, self.height),
            to,
        ) orelse return;
        try self.focusPane(target);
    }

    const FocusTarget = Workspace.FocusTarget;
    const Tab = Workspace.Tab;
    pub const Split = Workspace.Split;

    fn syncFeedUploads(self: *Tui, writer: *std.Io.Writer, missing: []const u32, defer_large: bool) !bool {
        const opts: images.SendOptions = .{
            .defer_above_bytes = if (defer_large) images.default_defer_bytes else null,
        };
        var deferred = false;
        for (self.workspace.feeds.items) |feed| {
            const store = &feed.transcript.images;
            if (try images.send(store, self.gpa, &self.vx, writer, missing, opts)) deferred = true;
        }
        return deferred;
    }

    fn freeRetiredImages(self: *Tui, writer: *std.Io.Writer, timing: images.Timing) std.Io.Writer.Error!void {
        defer self.retired_images.clearRetainingCapacity();
        var failed: ?std.Io.Writer.Error = null;
        for (self.retired_images.items) |id| {
            images.freeImage(&self.vx, writer, id, timing) catch |err| {
                if (failed == null) failed = err;
            };
        }
        if (failed) |err| return err;
    }

    /// Frees every image and icon that the TUI sent.
    fn freeImages(self: *Tui, writer: *std.Io.Writer) !void {
        var failed: ?std.Io.Writer.Error = null;
        self.freeRetiredImages(writer, .now) catch |err| {
            failed = err;
        };
        for (self.workspace.feeds.items) |feed| {
            images.deleteAll(&feed.transcript.images, &self.vx, writer) catch |err| {
                if (failed == null) failed = err;
            };
        }
        self.icons.deleteAll(&self.vx, writer) catch |err| {
            if (failed == null) failed = err;
        };
        self.diagrams.deleteAll(&self.vx, writer) catch |err| {
            if (failed == null) failed = err;
        };
        self.conversions.deleteAll(&self.vx, writer) catch |err| {
            if (failed == null) failed = err;
        };
        if (failed) |err| return err;
    }

    /// Keeps the tabs of the session `previous` and shows the tabs that the
    /// current session had when it last showed, or one pane on its root.
    fn showSession(self: *Tui, previous: []const u8) !void {
        const tab_index = try self.workspace.showSession(
            self.gpa,
            self.io,
            previous,
            self.rootId(),
            self.workspaceDefaults(),
        ) orelse return;
        if (self.vx.caps.kitty_graphics and self.workspace.saved.items.len > 0) {
            const stashed = &self.workspace.saved.items[self.workspace.saved.items.len - 1];
            for (stashed.feeds.items) |feed| {
                images.retireAll(&feed.transcript.images, self.gpa, &self.vx, &self.retired_images);
            }
        }
        self.clearSplitState();
        try self.showTab(tab_index);
    }

    fn dropFeed(self: *Tui, feed: *Feed) void {
        self.screen.dropFrame();
        for (self.pending.items) |*sent| {
            if (sent.prompt) |*prompt| {
                if (prompt.feed == feed) prompt.feed = null;
            }
        }
        self.workspace.dropFeed(self.gpa, feed);
    }

    /// Closes `pane` of the current tab. The focus moves to the pane before
    /// it in layout order. Closing the last pane of a tab closes the tab. The
    /// last pane of the last tab stays open.
    pub fn closePane(self: *Tui, pane: *Pane) !void {
        self.clearSplitState();
        switch (try self.workspace.closePane(self.gpa, pane)) {
            .keep => return,
            .close_tab => return self.closeTab(),
            .removed => |removed| {
                if (removed.next_focus) |next| try self.focusPane(next);
                try self.releasePane(pane);
            },
        }
    }

    /// Closes the current tab and shows the tab before it, or the next one
    /// when it is first. The last tab stays open.
    fn closeTab(self: *Tui) !void {
        return self.closeTabAt(self.workspace.tab);
    }

    fn closeTabAt(self: *Tui, index: u16) !void {
        self.clearSplitState();
        self.tab_drag = null;
        self.screen.dragging_tab = null;
        self.screen.hovered_tab = null;
        const closed = try self.workspace.closeTabAt(self.gpa, index) orelse return;
        defer self.gpa.free(closed.panes);
        var first_err: ?anyerror = null;
        if (closed.next_tab) |next| {
            self.showTab(next) catch |err| {
                first_err = err;
            };
        }
        for (closed.panes) |pane| {
            self.releasePane(pane) catch |err| {
                if (first_err == null) first_err = err;
            };
        }
        self.dirty = true;
        self.urgent_frame = true;
        self.showChrome() catch |err| {
            if (first_err == null) first_err = err;
        };
        if (first_err) |err| return err;
    }

    /// Frees `pane`, which no tab holds. Freeing the last pane on an agent
    /// stops the subscription to it.
    fn releasePane(self: *Tui, pane: *Pane) !void {
        self.clearPendingCompletionForPane(pane);
        self.wheel = null;
        self.screen.dropFrame();
        const feed = self.workspace.releasePane(self.gpa, pane) orelse return;
        defer self.dropFeed(feed);
        if (feed.surface != null) return;
        if (self.session != null) {
            try self.enqueue(.{ .unsubscribe = try self.gpa.dupe(u8, self.agentOf(feed)) });
        }
    }

    /// Shows the tab at `index` with the focus on its focused pane.
    fn showTab(self: *Tui, index: u16) !void {
        const pane = self.workspace.showTab(index);
        self.wheel = null;
        self.clearSplitState();
        self.screen.dropFrame();
        self.clearCurrentTabUnseen();
        try self.focusPane(pane);
    }

    fn clearCurrentTabUnseen(self: *Tui) void {
        if (self.workspace.tabs.items.len == 0) return;
        const tab = self.workspace.currentTab();
        for (self.workspace.panes.items) |pane| {
            if (tab.layout.contains(pane)) pane.feed.unseen = false;
        }
    }

    pub fn focusPane(self: *Tui, pane: *Pane) !void {
        if (self.pane != pane) {
            self.pane.completion.dismiss();
            self.pane.completion_menu.reset();
            _ = self.pane.feed.transcript.blurPartInput();
        }
        self.workspace.focusPane(pane);
        self.pane = pane;
        pane.feed.unseen = false;
        self.done = false;
        self.jobsChanged();
        self.dirty = true;
        try self.showChrome();
    }

    /// The feed of the agent with id `agent`, if a pane shows it.
    fn feedOf(self: *const Tui, agent: []const u8) ?*Feed {
        return self.workspace.feedOf(agent, self.rootId());
    }

    /// The pane that a prompt for `feed` goes back to: the focused pane if it
    /// shows `feed`, or else the first pane that does.
    fn promptPane(self: *const Tui, feed: *const Feed) *Pane {
        return self.workspace.promptPane(feed);
    }

    fn noteOutput(self: *Tui, feed: *const Feed) void {
        self.workspace.noteOutput(feed);
    }

    fn toBottom(self: *Tui, feed: *const Feed) void {
        self.workspace.toBottom(feed);
    }

    /// Drops the last frames that point into the items of `feed`.
    fn dropFrames(self: *Tui, feed: *const Feed) void {
        self.workspace.dropFrames(feed);
    }

    /// The id of the agent of `feed`. A feed without an agent follows the root.
    fn agentOf(self: *const Tui, feed: *const Feed) []const u8 {
        return Workspace.agentOf(feed, self.rootId());
    }

    /// The id of the session's root agent, or an empty id before the core
    /// answers the attach.
    fn rootId(self: *const Tui) []const u8 {
        const session = self.session orelse return "";
        return session.id;
    }

    /// Sends a request and keeps it, with the text of a submit, until the
    /// response. Returns false when the core refused it.
    fn request(self: *Tui, method: protocol.Request.Method, prompt: ?Prompt) bool {
        if (!self.core.send(.{ .id = self.next_id, .method = method })) {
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
            .cancel_ticks => |widget| self.timers.cancel(widget),
            .copy_to_clipboard => |copy| {
                defer vxfw.freeClipboardCopy(self.ctx.alloc, copy);
                if (self.opened) try self.vx.copyToSystemClipboard(self.tty.writer(), copy, self.gpa);
                const has_reply = copy == .mime and self.vx.caps.clipboard;
                if (!has_reply) try self.showToast(.info, "Copied to clipboard", .{});
            },
            else => {},
        };
    }

    const busy = "The agent is busy; try again";

    const SubmitMode = enum { normal, interrupt };

    /// Sends the prompt in the editor to the core, or keeps it in the editor
    /// and reports why not. With `.interrupt`, interrupts an active turn
    /// without a notice so the prompt sends immediately.
    fn submit(self: *Tui, mode: SubmitMode) !void {
        if (self.pane.feed.surface != null) return;
        self.pane.completion.dismiss();
        self.pane.completion_menu.reset();
        if (self.pane.editor.isEmpty()) {
            return;
        }
        if (self.pane.editor.hasUnavailableAnnotation()) |provider| {
            try self.showToast(
                .err,
                "Attachment provider \"{s}\" is unavailable; remove or replace the reference",
                .{provider},
            );
            return;
        }
        if (!self.canRequest()) {
            return self.showToast(.err, busy, .{});
        }
        const sent = send: {
            const submitted = try self.pane.editor.submit(self.gpa);
            errdefer submitted.deinit(self.gpa);
            var image_count: usize = 0;
            for (submitted.items) |item| {
                if (item.kind == .image) image_count += 1;
            }
            if (image_count > content.max_prompt_images) {
                submitted.deinit(self.gpa);
                try self.showToast(.err, "Too many images on one prompt (max 8)", .{});
                return;
            }
            const agent = try self.gpa.dupe(u8, self.agentOf(self.pane.feed));
            errdefer self.gpa.free(agent);
            const kept_text = try self.gpa.dupe(u8, submitted.text);
            errdefer self.gpa.free(kept_text);
            const kept_items = try attachments.dupeSubmitted(self.gpa, submitted.items);
            errdefer attachments.deinitSubmitted(self.gpa, kept_items);
            if (self.request(
                .{ .prompt_send = .{
                    .agent = agent,
                    .text = submitted.text,
                    .attachments = submitted.items,
                    .interrupt = mode == .interrupt,
                } },
                .{ .text = kept_text, .items = kept_items, .feed = self.pane.feed },
            )) {
                self.pane.editor.clear();
                break :send true;
            }
            attachments.deinitSubmitted(self.gpa, kept_items);
            self.gpa.free(kept_text);
            self.gpa.free(agent);
            submitted.deinit(self.gpa);
            break :send false;
        };
        if (!sent) {
            try submit_tw.check(.notify_busy);
            try self.showToast(.err, busy, .{});
        }
    }

    fn resetChrome(self: *Tui) void {
        self.screen.footer_rows = &.{};
        for (self.workspace.panes.items) |pane| {
            pane.view.borders = .{ &.{}, &.{} };
            pane.view.queued_hints = &.{};
            pane.view.queued_hint_hover = null;
            pane.view.queued_hint_click = null;
            pane.view.job_rows = &.{};
            pane.view.job_click = null;
            pane.view.retry_text = null;
            pane.bar = &.{};
        }
        self.screen.key_hints = &.{};
        self.screen.key_hints_prefix = "";
        _ = self.chrome_arena.reset(.retain_capacity);
    }

    /// Expands the configured or default footer and editor border templates
    /// against the current session status.
    fn showChrome(self: *Tui) !void {
        std.debug.assert(self.pane == self.workspace.pane);
        self.resetChrome();
        const arena = self.chrome_arena.allocator();
        const now_ms = std.Io.Clock.real.now(self.io).toMilliseconds();
        var changes_at: ?i64 = null;
        const status = try self.feedStatus(arena, self.pane.feed);
        const footer_rows = self.options.footer orelse tui_options.default_footer;
        const made = try arena.alloc(chrome.Row, footer_rows.len);
        for (footer_rows, made) |row, *segments| segments.* = try chrome.expandRow(arena, row, status);
        self.screen.footer_rows = made;
        for (self.workspace.feeds.items) |feed| try self.syncToolActionHints(feed);
        const editor = self.options.editor orelse tui_options.default_editor;
        for (self.workspace.panes.items) |pane| {
            const shown = if (pane.feed == self.pane.feed) status else try self.feedStatus(arena, pane.feed);
            pane.view.borders = .{
                try chrome.expandRow(arena, editor.top, shown),
                try chrome.expandRow(arena, editor.bottom, shown),
            };
            pane.view.queued_hints = if (pane.feed.surface != null) &.{} else try self.queuedHints(arena, pane.feed);
            if (pane.view.queued_hint_hover) |idx| {
                if (idx >= pane.view.queued_hints.len) pane.view.queued_hint_hover = null;
            }
            pane.view.job_rows = try self.buildJobRows(arena, pane, now_ms, &changes_at);
            for (pane.feed.transcript.runningTools()) |tool| {
                if (!tool.job_running) continue;
                if (tool.runningStartedMs()) |started| {
                    const elapsed_s: i64 = @divFloor(@max(now_ms - started, 0), std.time.ms_per_s);
                    const next_tick = started + (elapsed_s + 1) * std.time.ms_per_s;
                    changes_at = if (changes_at) |prev| @min(prev, next_tick) else next_tick;
                }
            }
            pane.bar = try self.paneBar(arena, pane.feed, now_ms, &changes_at);
            pane.view.retry_text = if (self.restart_state != .none)
                try formatRestartPending(arena, self.restart_state, self.restart_reason orelse "")
            else if (self.feedTurn(pane.feed).retry) |retry|
                try formatRetry(arena, retry, now_ms, &changes_at)
            else
                null;
        }
        if (self.keymap.hints_visible and self.dialogs.isEmpty() and !self.info.isOpen()) {
            self.screen.key_hints_prefix = if (self.keymap.pending_keys_len > 0)
                status.keys
            else if (self.keymap.mode_depth > 0 and !self.pane.feed.transcript.hasFocusedPartInput())
                status.mode
            else
                "keys";
            self.screen.key_hints = try self.keymap.collectHints(arena, self.hintContext());
        }
        if (changes_at) |at| try self.armTimer(at - now_ms, onClockTick);
        try self.armReveals();
        if (self.opened) {
            // ziglint-ignore: Z026
            self.writeWindowTitle(arena, self.tty.writer(), status) catch {};
        }
    }

    fn agentInfo(self: *const Tui, feed: *const Feed) ?protocol.Agent {
        const id = self.agentOf(feed);
        for (self.agents.items) |agent| {
            if (std.mem.eql(u8, agent.id, id)) return agent;
        }
        return null;
    }

    /// The title or name of the agent `id` when the session has more than
    /// one visible agent (or `id` is a hidden agent), or else nothing.
    fn askerLabel(self: *const Tui, id: []const u8) []const u8 {
        var visible: usize = 0;
        var found: ?protocol.Agent = null;
        for (self.agents.items) |agent| {
            if (!agent.hidden) visible += 1;
            if (std.mem.eql(u8, agent.id, id)) found = agent;
        }
        const asker = found orelse return "";
        if (visible < 2 and !asker.hidden) return "";
        return if (asker.title.len > 0) asker.title else asker.name;
    }

    /// The agent's title, or its name or id when it has none.
    fn agentLabel(self: *const Tui, feed: *const Feed) []const u8 {
        if (feed.surface) |sid| {
            if (self.findSurface(sid)) |surf| return if (surf.title.len > 0) surf.title else surf.id;
            return sid;
        }
        const agent = self.agentInfo(feed) orelse return self.agentOf(feed);
        return if (agent.title.len > 0) agent.title else agent.name;
    }

    /// The tabs in order, for the tab bar.
    pub fn tabBar(self: *const Tui, arena: std.mem.Allocator) ![]const Screen.Tab {
        const out = try arena.alloc(Screen.Tab, self.workspace.tabs.items.len);
        for (self.workspace.tabs.items, out, 0..) |tab, *entry, index| {
            const panes = try tab.layout.leaves(arena);
            const label = self.agentLabel(tab.pane.feed);
            entry.* = .{
                .label = label[0 .. std.mem.findScalar(u8, label, '\n') orelse label.len],
                .states = self.tabStates(panes),
                .current = index == self.workspace.tab,
                .pane_count = @intCast(panes.len),
                .zoomed = tab.zoomed,
            };
        }
        return out;
    }

    fn tabStates(self: *const Tui, panes: []const *Pane) Screen.TabStates {
        var states: Screen.TabStates = .{};
        for (panes) |pane| {
            const feed = pane.feed;
            if (feed.surface != null) continue;
            const agent = self.agentOf(feed);
            if (self.waitingOn(agent) != null) {
                states.blocked = true;
            } else if (self.feedTurn(feed).started_ms != null or feed.activity.current() != null) {
                states.working = true;
            } else {
                if (feed.failure != null) states.@"error" = true;
                if (feed.unseen) states.done = true;
                if (self.hasRunningJobs(agent)) states.jobs = true;
            }
        }
        return states;
    }

    fn hasRunningJobs(self: *const Tui, agent_id: []const u8) bool {
        const wanted = protocol.bareId(if (agent_id.len == 0) self.rootId() else agent_id);
        for (self.jobs.items) |job| {
            if (job.status != null) continue;
            if (std.mem.eql(u8, protocol.bareId(job.agent), wanted)) return true;
        }
        return false;
    }

    fn stateLabel(has_jobs: bool) []const u8 {
        return if (has_jobs) "idle with jobs running" else "idle";
    }

    fn paneBarState(self: *const Tui, feed: *const Feed) Screen.PaneBarState {
        if (feed.surface != null) return .surface;
        const agent = self.agentOf(feed);
        if (self.waitingOn(agent) != null) return .waiting;
        if (self.feedTurn(feed).started_ms != null) return .running;
        if (feed.failure != null) return .failed;
        if (feed.unseen) return .done;
        if (self.hasRunningJobs(agent)) return .jobs;
        return .idle;
    }

    /// The bar of a pane on `feed`: the agent's title, then its name, state,
    /// and run time.
    fn paneBar(
        self: *const Tui,
        arena: std.mem.Allocator,
        feed: *const Feed,
        now_ms: i64,
        changes_at: *?i64,
    ) ![]const row_view.Segment {
        if (feed.surface) |sid| {
            const surf = self.findSurface(sid);
            const heading = if (surf) |s| (if (s.title.len > 0) s.title else s.id) else sid;
            const left = try arena.dupe(row_view.Span, &.{
                .{ .text = "surface ", .style = .{ .role = .accent } },
                .{ .text = heading },
            });
            const rest: []const row_view.Span = if (surf) |s| blk: {
                if (s.version > 1) {
                    break :blk try arena.dupe(row_view.Span, &.{.{
                        .text = try arena.print("v{d}", .{s.version}),
                        .style = .{ .role = .muted },
                    }});
                }
                break :blk &.{};
            } else &.{};
            return arena.dupe(row_view.Segment, &.{ left, rest });
        }
        const agent = self.agentInfo(feed);
        const title = self.agentLabel(feed);
        const agent_turn = self.feedTurn(feed);
        var spans: std.ArrayList(row_view.Span) = .empty;
        if (agent) |found| {
            try spans.append(arena, .{
                .text = found.name,
                .style = .{ .role = .muted },
            });
        }
        if (agent_turn.started_ms) |started| {
            const elapsed = try ui_status.formatElapsed(arena, now_ms - started);
            try spans.append(arena, .{
                .text = if (spans.items.len > 0) try arena.print(" \u{b7} {s}", .{elapsed}) else elapsed,
                .style = .{ .role = .muted },
            });
            const elapsed_s = @divFloor(@max(now_ms - started, 0), std.time.ms_per_s);
            const next_tick = started + (elapsed_s + 1) * std.time.ms_per_s;
            changes_at.* = if (changes_at.*) |prev| @min(prev, next_tick) else next_tick;
        }
        const left = try arena.dupe(row_view.Span, &.{.{ .text = title }});
        const rest = spans.items;
        return arena.dupe(row_view.Segment, &.{ left, rest });
    }

    fn setRestartPending(self: *Tui, state: std.meta.Tag(protocol.RestartPending), reason: []const u8) !void {
        if (state == .none) {
            self.clearRestartPending();
            return;
        }
        self.restart_state = state;
        if (self.restart_reason) |old| {
            if (std.mem.eql(u8, old, reason)) return;
            self.gpa.free(old);
            self.restart_reason = null;
        }
        if (reason.len > 0) self.restart_reason = try self.gpa.dupe(u8, reason);
    }

    fn clearRestartPending(self: *Tui) void {
        self.restart_state = .none;
        if (self.restart_reason) |old| {
            self.gpa.free(old);
            self.restart_reason = null;
        }
    }

    fn canCancelRestart(self: *const Tui) bool {
        return self.restart_state == .waiting;
    }

    fn formatRestartPending(
        arena: std.mem.Allocator,
        state: std.meta.Tag(protocol.RestartPending),
        reason: []const u8,
    ) ![]const u8 {
        if (state == .forcing) return "Forcing restart…";
        if (std.mem.eql(u8, reason, "end of step")) {
            return "Restarting at end of step (Ctrl+Shift+R to force · Esc to cancel)";
        }
        return arena.print("Restarting after {s} (Ctrl+Shift+R to force · Esc to cancel)", .{reason});
    }

    fn formatRetry(
        arena: std.mem.Allocator,
        retry: protocol.Retry,
        now_ms: i64,
        changes_at: ?*?i64,
    ) std.mem.Allocator.Error![]const u8 {
        var out: std.ArrayList(u8) = .empty;
        const label = if (retry.compaction) "Retrying compaction" else "Retrying";
        try out.print(arena, "{s} ({d}/{d})", .{ label, retry.attempt, retry.max_attempts });
        const remaining_ms: i64 = if (retry.next_attempt_ms) |at| at - now_ms else 0;
        if (remaining_ms > 0) {
            const secs: u64 = @intCast(@divTrunc(remaining_ms + 999, std.time.ms_per_s));
            if (changes_at) |slot| {
                const next_ms = retry.next_attempt_ms.? - @as(i64, @intCast(secs - 1)) * std.time.ms_per_s;
                slot.* = if (slot.*) |prev| @min(prev, next_ms) else next_ms;
            }
            try out.print(arena, " in {d}s", .{secs});
        }
        if (retry.reason.len > 0) try out.print(arena, ": {s}", .{retry.reason});
        return out.items;
    }

    fn armKeyHints(self: *Tui) !void {
        const delay = self.options.key_hints;
        const now_ms = std.Io.Clock.awake.now(self.io).toMilliseconds();
        if (self.keymap.armHints(now_ms, delay)) try self.armTimer(delay, onKeyHintsTick);
    }

    /// Sets the values named in the JSON object `json` and removes the ones
    /// that are null.
    fn useVars(self: *Tui, vars: *Feed.Vars, json: []const u8) !void {
        if (json.len == 0) return;
        const gpa = self.gpa;
        const parsed = std.json.parseFromSlice(std.json.Value, gpa, json, .{}) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return,
        };
        defer parsed.deinit();
        if (parsed.value != .object) return;
        var fields = parsed.value.object.iterator();
        while (fields.next()) |field| {
            const name = field.key_ptr.*;
            if (field.value_ptr.* == .null) {
                if (vars.fetchOrderedRemove(name)) |removed| {
                    gpa.free(removed.key);
                    gpa.free(removed.value);
                }
                continue;
            }
            const text = try std.json.Stringify.valueAlloc(gpa, field.value_ptr.*, .{});
            errdefer gpa.free(text);
            const entry = try vars.getOrPut(gpa, name);
            if (entry.found_existing) {
                gpa.free(entry.value_ptr.*);
            } else {
                entry.key_ptr.* = gpa.dupe(u8, name) catch |err| {
                    vars.swapRemoveAt(entry.index);
                    return err;
                };
            }
            entry.value_ptr.* = text;
        }
        self.dirty = true;
    }

    fn clearVars(self: *Tui) void {
        Feed.clearVars(self.gpa, &self.vars);
        for (self.workspace.feeds.items) |feed| Feed.clearVars(self.gpa, &feed.vars);
    }

    /// The session as the core told it, for the footer and the borders.
    fn feedStatus(self: *const Tui, arena: std.mem.Allocator, feed: *const Feed) !ui_status.Status {
        const pending_text = try self.keymap.formatPending(arena);
        const mode_text = try self.keymap.formatModes(arena);
        const session = self.session orelse return .{
            .model = "",
            .cwd = "",
            .keys = pending_text,
            .mode = mode_text,
        };
        const agent = self.agentInfo(feed);
        const selected = self.selectionOf(feed);
        var status: ui_status.Status = .{
            .model = selected.model,
            .level = selected.level,
            .cwd = if (agent) |found| if (found.cwd.len > 0) found.cwd else session.cwd else session.cwd,
            .title = if (agent) |found| found.title else "",
            .home = self.home,
            .vars = self.vars,
            .agent_vars = feed.vars,
            .keys = pending_text,
            .mode = mode_text,
        };
        if (feed.usage) |message| {
            const report = message.usage;
            status.usage = meter.totalOf(report.session);
            status.cost = report.cost;
            if (report.context_window > 0) {
                status.context = .{ .tokens = report.context_tokens, .window = report.context_window };
            }
        }
        status.activity = feed.activity.current();
        status.jobs = self.runningJobsCount(self.agentOf(feed));
        return status;
    }

    /// Shows the tools that are due and arms the timers that show the later tools and jobs.
    fn armReveals(self: *Tui) !void {
        try self.presentTools();
        try self.armJobsReveal();
    }

    fn presentTools(self: *Tui) !void {
        const now_ms = std.Io.Clock.awake.now(self.io).toMilliseconds();
        var earliest: ?i64 = null;
        for (self.workspace.feeds.items) |feed| {
            if (feed.replaying) continue;
            const at = try feed.transcript.present(now_ms) orelse continue;
            earliest = @min(at, earliest orelse at);
        }
        const at = earliest orelse return;
        try self.armTimer(at - now_ms, onToolsTick);
    }

    fn armJobsReveal(self: *Tui) !void {
        if (self.hasActiveMode("jobs") or self.options.jobs.max_rows == 0) return;
        const now_ms = std.Io.Clock.real.now(self.io).toMilliseconds();
        var earliest: ?i64 = null;
        for (self.jobs.items) |job| {
            if (job.status != null) continue;
            const at = job.started_ms + self.jobs_delay_ms;
            if (now_ms >= at) continue;
            earliest = @min(at, earliest orelse at);
        }
        const at = earliest orelse return;
        try self.armTimer(at - now_ms, onJobsTick);
    }

    fn syncGraphicsCaps(self: *Tui) void {
        self.icons.native_animation = self.opened and
            self.vx.caps.kitty_graphics and
            self.vx.caps.kitty_graphics_features.animation and
            !self.vx.caps.kitty_graphics_features_guessed;
        self.screen.icons = if (self.opened and self.vx.caps.kitty_graphics) &self.icons else null;
        self.screen.diagrams = if (self.opened and self.vx.caps.kitty_graphics) &self.diagrams else null;
        self.screen.conversions = &self.conversions;
        if (self.opened) {
            self.screen.scaled_text = self.vx.caps.scaled_text;
        }
        self.workspace.scaled_text = self.screen.scaled_text;
    }

    fn clearMemos(self: *Tui) void {
        self.workspace.clearMemos();
    }

    /// Lays out every item again, since blocks can have a new form.
    fn relayout(self: *Tui) void {
        for (self.workspace.feeds.items) |feed| self.workspace.holdPlaces(feed);
        self.clearMemos();
        self.dirty = true;
    }

    /// The theme's colors, or null while the terminal can still report them.
    fn formColors(self: *const Tui) ?Conversions.Colors {
        if (self.colors_pending) return null;
        const theme = &self.screen.look.theme;
        const normal = theme.role(.normal);
        const background = if (normal.reverse)
            self.palette.resolve(normal.fg, .fg)
        else
            self.palette.resolve(normal.bg, .bg);
        const rgb = background orelse .{ 0, 0, 0 };
        const luma = 299 * @as(u32, rgb[0]) + 587 * @as(u32, rgb[1]) + 114 * @as(u32, rgb[2]);
        var colors: Conversions.Colors = .{ .theme_mode = if (luma < 128 * 1000) .dark else .light };
        for (std.enums.values(content.Role)) |role| colors.roles.set(role, self.textColor(theme.role(role)));
        return colors;
    }

    /// The color of text in `style`, or null if it is unknown.
    fn textColor(self: *const Tui, style: vaxis.Style) ?[3]u8 {
        if (style.dim) {
            const flat = self.palette.flatten(style) orelse return null;
            return self.palette.resolve(flat.fg, .fg);
        }
        return if (style.reverse) self.palette.resolve(style.bg, .bg) else self.palette.resolve(style.fg, .fg);
    }

    /// How long to wait for the terminal to report its colors, in milliseconds.
    const color_wait_ms = 500;

    fn onColorsLate(self: *Tui, _: *vxfw.EventContext) anyerror!void {
        self.colors_pending = false;
        self.dirty = true;
    }

    /// Requests the converted code blocks and deferred content that were drawn.
    fn requestConversions(self: *Tui) !void {
        while (self.canRequest()) {
            const colors = self.conversions.colors orelse return;
            const entry = self.conversions.next() orelse return;
            const args = switch (entry.source) {
                .block => |block| try std.json.Stringify.valueAlloc(self.gpa, .{
                    .lang = block.language,
                    .data = block.text,
                    .options = colors,
                }, .{}),
                .content => try std.json.Stringify.valueAlloc(self.gpa, colors, .{}),
            };
            errdefer self.gpa.free(args);
            const method: protocol.Request.Method = switch (entry.source) {
                .block => blk: {
                    const agent = try self.gpa.dupe(u8, self.rootId());
                    errdefer self.gpa.free(agent);
                    const name = try self.gpa.dupe(u8, actions.convert.name);
                    errdefer self.gpa.free(name);
                    break :blk .{ .action_run = .{
                        .agent = agent,
                        .name = name,
                        .args = .{ .text = args },
                    } };
                },
                .content => |wanted| .{ .content_read = .{
                    .id = try self.gpa.dupe(u8, wanted.id),
                    .options = .{ .text = args },
                } },
            };
            const id = self.next_id;
            if (!self.request(method, null)) {
                (protocol.Request{ .id = 0, .method = method }).deinit(self.gpa);
                return;
            }
            entry.state = .{ .open = .{ .id = id } };
        }
    }

    fn onSyntaxReady(self: *Tui) void {
        for (self.surfaces.items) |surf| {
            if (self.workspace.surfaceFeed(surf.id)) |feed| {
                const heading = if (surf.title.len > 0) surf.title else surf.id;
                self.workspace.holdPlaces(feed);
                feed.transcript.setSurface(heading, surf.parts, &self.conversions);
                self.workspace.dropFrames(feed);
            }
        }
        self.clearMemos();
    }

    /// Moves the notices that highlighting left into their transcripts.
    /// Returns whether a transcript changed.
    fn drainSyntaxNotices(self: *Tui) bool {
        var changed = false;
        for (self.workspace.feeds.items) |feed| {
            const generation = feed.transcript.generation;
            feed.transcript.drainSyntaxNotice();
            changed = changed or feed.transcript.generation != generation;
        }
        return changed;
    }

    const max_pending_alerts = 16;

    fn clearPendingAlerts(self: *Tui) void {
        for (self.pending_alerts.items) |alert| freeAlert(self.gpa, alert);
        self.pending_alerts.clearRetainingCapacity();
    }

    fn freeAlert(gpa: std.mem.Allocator, alert: protocol.Notice.Alert) void {
        if (alert.title) |title| gpa.free(title);
        gpa.free(alert.body);
    }

    fn queueAlert(self: *Tui, alert: protocol.Notice.Alert) !void {
        const body = try self.gpa.dupe(u8, alert.body);
        errdefer self.gpa.free(body);
        const title = if (alert.title) |t| try self.gpa.dupe(u8, t) else null;
        errdefer if (title) |t| self.gpa.free(t);
        if (self.pending_alerts.items.len >= max_pending_alerts) {
            freeAlert(self.gpa, self.pending_alerts.orderedRemove(0));
        }
        try self.pending_alerts.append(self.gpa, .{ .title = title, .body = body });
    }

    fn sanitizeAlertText(out: []u8, text: []const u8, strip_semicolon: bool) []const u8 {
        const len = content.cut(text, out.len);
        for (out[0..len], text[0..len]) |*shown, byte| {
            shown.* = if (byte < 0x20 or byte == 0x7f or (strip_semicolon and byte == ';')) ' ' else byte;
        }
        return std.mem.trim(u8, out[0..len], " ");
    }

    /// Writes any queued notice alerts to `writer` as OSC 777 (with title) or
    /// OSC 9 (without title).
    pub fn flushAlerts(self: *Tui, writer: *std.Io.Writer) !void {
        defer self.clearPendingAlerts();
        var title_buf: [256]u8 = undefined;
        var body_buf: [1024]u8 = undefined;
        for (self.pending_alerts.items) |alert| {
            const body = sanitizeAlertText(&body_buf, alert.body, false);
            if (body.len == 0) continue;
            const title: ?[]const u8 = if (alert.title) |raw| blk: {
                const clean = sanitizeAlertText(&title_buf, raw, true);
                break :blk if (clean.len > 0) clean else null;
            } else null;
            try self.vx.notify(writer, title, body);
        }
    }

    /// Puts `notice` in the feeds of the agents that it lists. A notice that
    /// lists none goes to the feed of `tagged`, or else to every feed. Emits a
    /// terminal notification when `notice.alert` is set and skips the
    /// transcript when `notice.content` is empty.
    fn showNotice(self: *Tui, tagged: ?*Feed, notice: protocol.Notice) !void {
        defer (protocol.Message{ .notice = notice }).deinit(self.gpa);
        if (notice.alert) |alert| try self.queueAlert(alert);
        if (notice.content.entries.len == 0) return;
        for (self.workspace.feeds.items) |feed| {
            const wanted = if (notice.agents.len > 0)
                for (notice.agents) |id| {
                    if (std.mem.eql(u8, self.agentOf(feed), id)) break true;
                } else false
            else if (tagged) |only| feed == only else true;
            if (!wanted) continue;
            const copy = try notice.content.dupe(self.gpa);
            feed.transcript.apply(.{ .notice = .{ .kind = notice.kind, .content = copy } });
        }
    }

    /// Whether `pane` is visible in the current tab.
    fn shows(self: *const Tui, pane: *Pane) bool {
        return self.workspace.shows(pane);
    }

    /// Shows a new selection in the transcript. Takes ownership of the
    /// model name.
    fn select(self: *Tui, selection: protocol.Selection) !void {
        defer self.gpa.free(selection.agent);
        var unused: ?[]const u8 = selection.model;
        defer if (unused) |model| self.gpa.free(model);
        const session = if (self.session) |*session| session else return;
        if (std.mem.eql(u8, selection.agent, session.id)) {
            self.gpa.free(session.model);
            session.model = selection.model;
            session.level = selection.level;
            unused = null;
        }

        const feed = self.feedOf(selection.agent) orelse return;
        const text = if (selection.level) |level|
            try self.gpa.print("{s} • {t}", .{ selection.model, level })
        else
            try self.gpa.dupe(u8, selection.model);
        defer self.gpa.free(text);
        try self.note(feed, .info, text);
    }

    const Selected = struct { model: []const u8, level: ?protocol.Level };

    /// The model and reasoning level of the agent of `feed`.
    fn selectionOf(self: *const Tui, feed: *const Feed) Selected {
        if (self.agentInfo(feed)) |agent| return .{ .model = agent.model, .level = agent.level };
        const session = self.session orelse return .{ .model = "", .level = null };
        return .{ .model = session.model, .level = session.level };
    }

    /// Applies options JSON from the core, falling back to defaults if invalid.
    /// Keeps transcript memo and selection intact when only chrome options change.
    fn useOptions(self: *Tui, json: []const u8) !void {
        var next_arena: std.heap.ArenaAllocator = .init(self.gpa);
        var arena_committed = false;
        errdefer if (!arena_committed) next_arena.deinit();
        var problem: []const u8 = "";
        const options = if (json.len == 0) tui_options.Options{} else tui_options.read(
            next_arena.allocator(),
            json,
            &problem,
        ) catch |err| switch (err) {
            error.OutOfMemory => return err,
            error.Invalid => blk: {
                try self.notify(try next_arena.allocator().print("The TUI's options: {s}", .{problem}));
                break :blk tui_options.Options{};
            },
        };
        const next_look: tui_options.Look = .of(options);
        if (!next_look.eql(self.screen.look)) {
            const prev_normal = self.screen.look.theme.role(.normal);
            var next_look_arena: std.heap.ArenaAllocator = .init(self.gpa);
            errdefer next_look_arena.deinit();
            const cloned = try next_look.clone(next_look_arena.allocator());
            self.workspace.setLook(cloned);
            self.screen.setLook(cloned);
            self.look_arena.deinit();
            self.look_arena = next_look_arena;
            const next_normal = self.screen.look.theme.role(.normal);
            if (self.opened and !std.meta.eql(prev_normal, next_normal)) {
                try self.applyTerminalColors(self.tty.writer());
                try self.armTimer(color_wait_ms, onColorsLate);
            }
        }
        if (options.thinking != self.options.thinking) {
            self.workspace.setThinking(options.thinking);
        }
        if (options.tools != self.options.tools) {
            self.workspace.setTools(options.tools);
        }
        if (options.tool_group_min != self.options.tool_group_min) {
            self.workspace.setToolGroupMin(options.tool_group_min);
        }
        if (options.timestamps != self.options.timestamps) {
            self.workspace.setTimestamps(options.timestamps);
        }
        const icons_changed = try self.icons.configure(options.icons.enabled, options.icons.entries);
        if (icons_changed) {
            self.screen.dropFrame();
            for (self.workspace.feeds.items) |feed| self.dropFrames(feed);
        }
        try self.reloadLanguages(options.syntax.grammars);
        self.reconcileModes(options.modes);
        self.conversions.renew();
        if (self.conversions.entries.items.len > 0) self.relayout();
        self.options = options;
        self.options_arena.deinit();
        self.options_arena = next_arena;
        arena_committed = true;
        try self.applyBindings(self.options.keys, true);
        for (self.workspace.feeds.items) |feed| _ = try self.showHints(feed, .fresh);
        try self.showChrome();
    }

    fn notify(self: *Tui, text: []const u8) !void {
        return self.note(self.pane.feed, .err, text);
    }

    fn notifyFmt(self: *Tui, comptime fmt: []const u8, args: anytype) !void {
        const msg = try self.gpa.print(fmt, args);
        defer self.gpa.free(msg);
        try self.notify(msg);
    }

    fn note(self: *Tui, feed: *Feed, kind: protocol.Notice.Kind, text: []const u8) !void {
        const notice: protocol.Notice = try .initPlain(self.gpa, kind, text);
        errdefer notice.content.deinit(self.gpa);
        try feed.transcript.appendItem(.{ .notice = notice });
    }

    /// Shows `shape` as the mouse cursor from the next frame.
    fn showShape(self: *Tui, shape: vaxis.Mouse.Shape) void {
        if (self.mouse_shape == shape) return;
        self.mouse_shape = shape;
        self.dirty = true;
    }

    /// Hands a mouse event to the widgets under the pointer as vxfw does:
    /// each one from the outside in may capture it, then the innermost gets it,
    /// then it bubbles back out until one consumes it. An open dialog takes
    /// every mouse event.
    fn scrollCompletion(self: *Tui, mouse: vaxis.Mouse) !bool {
        if (mouse.row < 0 or mouse.col < 0) return false;
        var hits: std.ArrayList(vxfw.HitResult) = .empty;
        defer hits.deinit(self.gpa);
        try self.screen.hitTest(self.gpa, .{ .row = @intCast(mouse.row), .col = @intCast(mouse.col) }, &hits);
        const list = self.pane.completion_menu.list.widget();
        for (hits.items) |hit| {
            if (!hit.widget.eql(list)) continue;
            self.ctx.consume_event = false;
            try vxfw.MouseHandler.dispatch(&self.ctx, hits.items, mouse);
            if (self.ctx.redraw) self.dirty = true;
            return true;
        }
        return false;
    }

    fn route(self: *Tui, mouse: vaxis.Mouse) !void {
        if (mouse.row < 0 or mouse.col < 0) {
            self.showShape(.default);
            return self.leaveSplits(&.{});
        }
        if (self.dialogs.hasModal()) {
            try self.leaveSplits(&.{});
            for (self.workspace.panes.items) |pane| {
                if (pane.feed.transcript.setToolActionHover(null)) self.dirty = true;
                if (pane.feed.transcript.setPartInputHover(null)) self.dirty = true;
            }
            self.showShape(if (self.dialogs.hoverModal(@intCast(mouse.row), @intCast(mouse.col)))
                .pointer
            else
                .default);
            return;
        }
        var hits: std.ArrayList(vxfw.HitResult) = .empty;
        defer hits.deinit(self.gpa);
        try self.screen.hitTest(self.gpa, .{ .row = @intCast(mouse.row), .col = @intCast(mouse.col) }, &hits);
        try self.leaveSplits(hits.items);
        self.ctx.consume_event = false;
        self.ctx.redraw = false;
        const docked = self.dialogs.hoverDocked(@intCast(mouse.row), @intCast(mouse.col));
        var shape = self.screen.mouseShape(.{ .row = @intCast(mouse.row), .col = @intCast(mouse.col) }) orelse
            if (docked) .pointer else vaxis.Mouse.Shape.default;
        var prev_hover: ?struct { pane: *Pane, hover: View.JobHover } = null;
        var prev_queued_hover: ?struct { pane: *Pane, index: usize } = null;
        var prev_tool_hover: ?struct {
            feed: *Feed,
            hover: transcripts.Transcript.ToolActionHover,
        } = null;
        var prev_input_hover: ?struct {
            feed: *Feed,
            hover: transcripts.Transcript.PartInputHover,
        } = null;
        if (mouse.type == .motion) {
            for (self.workspace.panes.items) |pane| {
                if (pane.view.job_hover) |hover| prev_hover = .{ .pane = pane, .hover = hover };
                pane.view.job_hover = null;
                if (pane.view.queued_hint_hover) |index| prev_queued_hover = .{ .pane = pane, .index = index };
                pane.view.queued_hint_hover = null;
                if (pane.feed.transcript.tool_action_hover) |hover| {
                    prev_tool_hover = .{ .feed = pane.feed, .hover = hover };
                }
                pane.feed.transcript.tool_action_hover = null;
                if (pane.feed.transcript.part_input_hover) |hover| {
                    prev_input_hover = .{ .feed = pane.feed, .hover = hover };
                }
                pane.feed.transcript.part_input_hover = null;
            }
        }
        defer {
            if (mouse.type == .motion) {
                var next_hover: ?struct { pane: *Pane, hover: View.JobHover } = null;
                var next_queued_hover: ?struct { pane: *Pane, index: usize } = null;
                var next_tool_hover: ?struct {
                    feed: *Feed,
                    hover: transcripts.Transcript.ToolActionHover,
                } = null;
                var next_input_hover: ?struct {
                    feed: *Feed,
                    hover: transcripts.Transcript.PartInputHover,
                } = null;
                for (self.workspace.panes.items) |pane| {
                    if (pane.view.job_hover) |hover| next_hover = .{ .pane = pane, .hover = hover };
                    if (pane.view.queued_hint_hover) |index| next_queued_hover = .{ .pane = pane, .index = index };
                    if (pane.feed.transcript.tool_action_hover) |hover| {
                        next_tool_hover = .{ .feed = pane.feed, .hover = hover };
                    }
                    if (pane.feed.transcript.part_input_hover) |hover| {
                        next_input_hover = .{ .feed = pane.feed, .hover = hover };
                    }
                }
                const hover_changed = if (prev_hover) |prev|
                    if (next_hover) |next| prev.pane != next.pane or !prev.hover.eql(next.hover) else true
                else
                    next_hover != null;
                const queued_hover_changed = if (prev_queued_hover) |prev|
                    if (next_queued_hover) |next| prev.pane != next.pane or prev.index != next.index else true
                else
                    next_queued_hover != null;
                if (hover_changed or queued_hover_changed) self.dirty = true;
                const tool_hover_changed = if (prev_tool_hover) |prev|
                    if (next_tool_hover) |next| prev.feed != next.feed or !prev.hover.eql(next.hover) else true
                else
                    next_tool_hover != null;
                if (tool_hover_changed) {
                    if (prev_tool_hover) |prev| prev.feed.transcript.bumpToolRevision(prev.hover.index);
                    if (next_tool_hover) |next| next.feed.transcript.bumpToolRevision(next.hover.index);
                    self.dirty = true;
                }
                const input_hover_changed = if (prev_input_hover) |prev|
                    if (next_input_hover) |next| prev.feed != next.feed or !prev.hover.eql(next.hover) else true
                else
                    next_input_hover != null;
                if (input_hover_changed) {
                    if (prev_input_hover) |prev| prev.feed.transcript.bumpItemRevision(prev.hover.index);
                    if (next_input_hover) |next| next.feed.transcript.bumpItemRevision(next.hover.index);
                    self.dirty = true;
                }
            }
            if (self.ctx.redraw) self.dirty = true;
            var scrolled = mouse.button == .wheel_up or mouse.button == .wheel_down;
            for (self.workspace.panes.items) |pane| if (self.shows(pane)) {
                if (pane.view.bars.is_dragging_vertical_thumb or pane.view.bars.scroll_view.scroll.pending_lines != 0) {
                    scrolled = true;
                }
                pane.view.afterMouse();
            };
            if (scrolled) self.noteScroll();
            self.showShape(shape);
        }
        if (hits.items.len == 0) return;
        try vxfw.MouseHandler.dispatch(&self.ctx, hits.items, mouse);
        if (self.ctx.consume_event) for (self.ctx.cmds.items) |command| switch (command) {
            .set_mouse_shape => |commanded| shape = commanded,
            else => {},
        };
        try self.runCommands();
        try self.takeSearchClick();
        if (self.pane.completion_menu.clicked) |idx| {
            self.pane.completion_menu.clicked = null;
            if (self.pane.completion.session != null) {
                self.pane.completion.setSelected(idx);
                _ = try self.acceptCompletion();
                self.dirty = true;
                self.urgent_frame = true;
                return;
            }
        }
        if (self.ctx.consume_event and self.ctx.phase == .capturing) return;
        var chrome_changed = false;
        var hit_part_input = false;
        for (self.workspace.panes.items) |pane| {
            if (pane.feed.transcript.takeToolActionClick()) |action_click| {
                try self.runCallAction(pane.feed, action_click.action, action_click.call_id);
            }
            if (pane.feed.transcript.takePartActionClick()) |part_click| {
                const owned_name = try self.gpa.dupe(u8, part_click.name);
                defer self.gpa.free(owned_name);
                const owned_args = try self.gpa.dupe(u8, part_click.args);
                defer self.gpa.free(owned_args);
                const target_agent = self.partActionAgent(pane.feed);
                try self.runCoreActionForAgent(target_agent, owned_name, "", owned_args);
            }
            if (pane.feed.transcript.takePartInputClick()) |input_click| {
                hit_part_input = true;
                if (self.pane != pane) try self.focusPane(pane);
                try pane.feed.transcript.focusPartInput(input_click.index, input_click.key);
                if (input_click.submit) try self.submitPartInput(pane);
                self.dirty = true;
            }
            if (pane.feed.transcript.takeTabClick()) |tab_click| {
                if (self.pane != pane) try self.focusPane(pane);
                _ = self.switchSurfaceTab(pane, tab_click.index, tab_click.container, tab_click.child);
            }
            if (pane.view.queued_hint_click) |action_name| {
                pane.view.queued_hint_click = null;
                const owned_name = try self.gpa.dupe(u8, action_name);
                defer self.gpa.free(owned_name);
                try self.runCoreActionFor(pane.feed, owned_name, "", "");
            }
            if (pane.view.job_click) |job_click| {
                pane.view.job_click = null;
                switch (job_click) {
                    .toggle => {
                        pane.jobs_expanded = !pane.jobs_expanded;
                        chrome_changed = true;
                    },
                    .open => |id| {
                        const owned_id = try self.gpa.dupe(u8, id);
                        defer self.gpa.free(owned_id);
                        try self.openJob(pane, owned_id);
                        chrome_changed = true;
                    },
                    .stop => |id| {
                        const owned_id = try self.gpa.dupe(u8, id);
                        defer self.gpa.free(owned_id);
                        try self.stopJob(owned_id);
                    },
                }
            }
        }
        if (!hit_part_input and mouse.button == .left and mouse.type == .release) {
            if (self.pane.feed.transcript.blurPartInput()) self.dirty = true;
        }
        if (chrome_changed) {
            try self.showChrome();
            try self.armReveals();
        }
        if (self.ctx.consume_event and self.hasActiveMode("transcript") and self.pane.view.focus == null) {
            self.popModeNamed("transcript");
            try self.showChrome();
        }
    }

    const WheelTarget = union(enum) {
        tool: usize,
        attachment: transcript_view.AttachmentPlace,

        fn eql(a: WheelTarget, b: WheelTarget) bool {
            return switch (a) {
                .tool => |ai| switch (b) {
                    .tool => |bi| ai == bi,
                    .attachment => false,
                },
                .attachment => |ap| switch (b) {
                    .tool => false,
                    .attachment => |bp| ap.eql(bp),
                },
            };
        }
    };

    fn wheelCall(self: *Tui, mouse: vaxis.Mouse, only: ?WheelTarget, rows: u8) !?WheelTarget {
        if (mouse.row < 0 or mouse.col < 0) return null;
        var hits: std.ArrayList(vxfw.HitResult) = .empty;
        defer hits.deinit(self.gpa);
        try self.screen.hitTest(self.gpa, .{ .row = @intCast(mouse.row), .col = @intCast(mouse.col) }, &hits);
        for (hits.items) |hit| {
            const target: WheelTarget = if (view_tool.callOf(hit.widget, rows)) |index|
                .{ .tool = index }
            else if (transcript_view.attachmentBoxOf(hit.widget, rows)) |place|
                .{ .attachment = place }
            else
                continue;
            if (only) |wanted| if (!target.eql(wanted)) return null;
            self.ctx.consume_event = false;
            try hit.widget.handleEvent(&self.ctx, .{ .mouse = localTo(mouse, hit) });
            return if (self.ctx.consume_event) target else null;
        }
        return null;
    }

    const ReportedSurfaceViews = struct {
        id: []const u8,
        views: []const protocol.SurfaceView,

        fn deinit(self: ReportedSurfaceViews, gpa: std.mem.Allocator) void {
            gpa.free(self.id);
            if (self.views.len > 0) gpa.free(self.views);
        }
    };

    const Wheel = struct {
        pane: *Pane,
        call: ?WheelTarget,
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

    /// Processes events until the core answers `attach`. Test helper.
    pub fn awaitAttach(self: *Tui) !void {
        while (!self.core_answered) {
            if (!try self.handle(try self.loop.nextEvent())) return error.Ended;
        }
    }

    fn hasActiveMode(self: *const Tui, mode_name: []const u8) bool {
        return self.keymap.hasActiveMode(mode_name);
    }

    fn syncTranscriptFocus(self: *Tui, was_transcript: bool) void {
        if (was_transcript and !self.hasActiveMode("transcript")) self.pane.view.clearFocus();
    }

    fn reconcileModes(self: *Tui, modes: tui_options.Modes) void {
        const was_transcript = self.hasActiveMode("transcript");
        self.keymap.reconcileModes(modes);
        self.syncTranscriptFocus(was_transcript);
    }

    fn enterMode(self: *Tui, args: []const u8) !void {
        const Args = struct { name: ?[]const u8 = null, once: bool = false };
        var arena_state: std.heap.ArenaAllocator = .init(self.gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const parsed = std.json.parseFromSliceLeaky(Args, arena, if (args.len == 0) "{}" else args, .{
            .ignore_unknown_fields = true,
        }) catch return self.note(self.pane.feed, .err, "enter_mode takes { name, once? }");
        const mode_name = parsed.name orelse return self.note(self.pane.feed, .err, "enter_mode takes { name, once? }");
        const found = Keymap.findMode(self.options.modes, mode_name) orelse {
            return self.note(self.pane.feed, .err, try arena.print("The TUI has no mode {s}", .{mode_name}));
        };
        if (self.keymap.mode_depth >= Keymap.max_mode_depth) {
            return self.note(self.pane.feed, .err, "Too many active modes");
        }
        if (std.mem.eql(u8, found.name, "jobs")) {
            if (self.pane.feed.surface != null) return;
            if (self.feedJobsCount(self.pane.feed) == 0) {
                try self.showToast(.info, "No background jobs", .{});
                return;
            }
            self.jobs_selected = 0;
        }
        if (self.pane.feed.transcript.blurPartInput()) self.dirty = true;
        _ = self.keymap.pushMode(.{
            .name = found.name,
            .exclusive = found.exclusive,
            .once = parsed.once,
        });
        if (std.mem.eql(u8, found.name, "transcript") and self.pane.view.focus == null) {
            _ = try self.pane.view.focusMove(&self.pane.feed.transcript, .last);
        }
    }

    fn clearJobs(self: *Tui) void {
        for (self.jobs.items) |job| job.deinit(self.gpa);
        self.jobs.clearRetainingCapacity();
        self.jobs_selected = 0;
        for (self.workspace.panes.items) |pane| {
            pane.jobs_expanded = false;
            pane.view.job_rows = &.{};
            pane.view.job_click = null;
            pane.view.job_hover = null;
        }
    }

    fn feedJobsCount(self: *const Tui, feed: *const Feed) usize {
        if (feed.surface != null) return 0;
        const agent = self.agentOf(feed);
        var count: usize = 0;
        for (self.jobs.items) |job| {
            count += @intFromBool(std.mem.eql(u8, job.agent, agent));
        }
        return count;
    }

    fn runningJobsCount(self: *const Tui, agent: []const u8) usize {
        var count: usize = 0;
        for (self.jobs.items) |job| {
            count += @intFromBool(job.status == null and std.mem.eql(u8, job.agent, agent));
        }
        return count;
    }

    fn jobElapsedMs(started_ms: i64, ended_ms: ?i64) ?u64 {
        const end_ms = ended_ms orelse return null;
        if (end_ms < started_ms) return null;
        return @intCast(end_ms - started_ms);
    }

    fn onJobStart(self: *Tui, job: protocol.Job) !void {
        if (self.feedOf(job.agent)) |feed| {
            feed.transcript.startJob(
                job.call_id,
                job.status,
                job.result,
                job.started_ms,
                jobElapsedMs(job.started_ms, job.ended_ms),
            );
            if (job.status == null and (job.progress.len > 0 or job.display.text.len > 0)) {
                feed.transcript.setJobProgress(job.call_id, job.progress, job.display);
            }
        }
        for (self.jobs.items) |*existing| {
            if (std.mem.eql(u8, existing.id, job.id)) {
                existing.deinit(self.gpa);
                existing.* = job;
                return;
            }
        }
        self.jobs.append(self.gpa, job) catch |err| {
            job.deinit(self.gpa);
            return err;
        };
    }

    fn onJobEnd(self: *Tui, ended: @FieldType(protocol.Message, "job_ended")) void {
        defer self.gpa.free(ended.id);
        self.jobs.lockPointers();
        defer self.jobs.unlockPointers();
        for (self.jobs.items) |*job| {
            if (!std.mem.eql(u8, job.id, ended.id)) continue;
            content.deinitBody(self.gpa, job.result);
            job.status = ended.status;
            if (job.progress.len > 0) {
                self.gpa.free(job.progress);
                job.progress = "";
            }
            job.display.deinit(self.gpa);
            job.display = .{};
            job.result = ended.result;
            job.ended_ms = ended.ended_ms;
            const feed = self.feedOf(job.agent) orelse return;
            feed.transcript.endJob(
                job.call_id,
                ended.status,
                job.result,
                jobElapsedMs(job.started_ms, ended.ended_ms),
            );
            return;
        }
        content.deinitBody(self.gpa, ended.result);
    }

    fn onToolProgress(self: *Tui, prog: @FieldType(protocol.Message, "tool_progress")) bool {
        if (prog.call_id.len == 0) return false;
        self.jobs.lockPointers();
        defer self.jobs.unlockPointers();
        var updated = false;
        for (self.jobs.items) |*job| {
            if (job.status != null or !std.mem.eql(u8, job.call_id, prog.call_id)) continue;
            const next_progress = if (prog.text.len > 0) self.gpa.dupe(u8, prog.text) catch continue else "";
            const next_display = if (prog.display.text.len > 0) prog.display.dupe(self.gpa) catch {
                if (next_progress.len > 0) self.gpa.free(next_progress);
                continue;
            } else content.Block{};
            if (job.progress.len > 0) self.gpa.free(job.progress);
            job.display.deinit(self.gpa);
            job.progress = next_progress;
            job.display = next_display;
            updated = true;
        }
        return updated;
    }

    fn onAgentRemove(self: *Tui, id: []const u8) void {
        defer self.gpa.free(id);
        for (self.agents.items, 0..) |agent, index| {
            if (!std.mem.eql(u8, agent.id, id)) continue;
            self.agents.orderedRemove(index).deinit(self.gpa);
            break;
        }
        if (self.turns.fetchOrderedRemove(id)) |removed| {
            self.gpa.free(removed.key);
            removed.value.deinit(self.gpa);
        }
        var index: usize = 0;
        while (index < self.jobs.items.len) {
            if (std.mem.eql(u8, self.jobs.items[index].agent, id)) {
                self.jobs.orderedRemove(index).deinit(self.gpa);
            } else index += 1;
        }
        self.jobsChanged();
    }

    fn onJobRemove(self: *Tui, id: []const u8) void {
        defer self.gpa.free(id);
        for (self.jobs.items, 0..) |job, index| {
            if (!std.mem.eql(u8, job.id, id)) continue;
            self.jobs.orderedRemove(index).deinit(self.gpa);
            break;
        }
        self.jobsChanged();
    }

    /// Keeps the selection within the focused pane's jobs, and leaves jobs mode when it has none.
    fn jobsChanged(self: *Tui) void {
        const count = self.feedJobsCount(self.pane.feed);
        self.jobs_selected = @min(self.jobs_selected, count -| 1);
        if (count == 0) self.popModeNamed("jobs");
    }

    fn popModeNamed(self: *Tui, name: []const u8) void {
        _ = self.keymap.popModeNamed(name);
    }

    fn syncAgentLines(self: *Tui, feed: *Feed) !void {
        const parent = self.agentOf(feed);
        for (self.agents.items) |agent| {
            if (std.mem.eql(u8, agent.parent, parent)) try self.showAgentLine(agent);
        }
    }

    fn syncAllAgentLines(self: *Tui) !void {
        for (self.agents.items) |agent| try self.showAgentLine(agent);
    }

    fn showAgentLine(self: *Tui, agent: protocol.Agent) !void {
        if (agent.call_id.len == 0) return;
        const feed = self.feedOf(agent.parent) orelse return;
        var arena_state: std.heap.ArenaAllocator = .init(self.gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const agent_turn = self.turnOf(agent.id);
        const state = if (self.waitingOn(agent.id)) |text|
            text
        else if (agent_turn.started_ms != null)
            if (agent_turn.activity) |activity| activity.text else "running"
        else if (agent_turn.failure != null)
            "failed"
        else
            stateLabel(self.hasRunningJobs(agent.id));
        const calls = switch (agent_turn.calls) {
            0 => "",
            1 => " \u{b7} 1 call",
            else => try arena.print(" \u{b7} {d} calls", .{agent_turn.calls}),
        };
        const generation = feed.transcript.generation;
        try feed.transcript.setAgentLine(agent.call_id, try arena.print("{s}{s}", .{ state, calls }));
        if (feed.transcript.generation == generation) return;
        self.screen.dropFrame();
        self.dropFrames(feed);
    }

    fn syncTranscriptJobs(self: *Tui, feed: *Feed) void {
        self.jobs.lockPointers();
        defer self.jobs.unlockPointers();
        for (self.jobs.items) |job| {
            if (!std.mem.eql(u8, job.agent, self.agentOf(feed))) continue;
            feed.transcript.startJob(
                job.call_id,
                job.status,
                job.result,
                job.started_ms,
                jobElapsedMs(job.started_ms, job.ended_ms),
            );
            if (job.status == null and (job.progress.len > 0 or job.display.text.len > 0)) {
                feed.transcript.setJobProgress(job.call_id, job.progress, job.display);
            }
        }
    }

    /// The indices of the jobs for `feed`, running jobs first.
    fn orderedJobIndices(
        self: *const Tui,
        arena: std.mem.Allocator,
        feed: *const Feed,
        in_jobs_mode: bool,
        now_ms: i64,
    ) std.mem.Allocator.Error![]usize {
        if (feed.surface != null) return &.{};
        const agent = self.agentOf(feed);
        var list: std.ArrayList(usize) = .empty;
        for (self.jobs.items, 0..) |job, idx| {
            if (!std.mem.eql(u8, job.agent, agent)) continue;
            if (job.status != null) continue;
            if (!in_jobs_mode and now_ms < job.started_ms + self.jobs_delay_ms) continue;
            try list.append(arena, idx);
        }
        if (in_jobs_mode) {
            for (self.jobs.items, 0..) |job, idx| {
                if (!std.mem.eql(u8, job.agent, agent)) continue;
                if (job.status != null) try list.append(arena, idx);
            }
        }
        return list.items;
    }

    fn formatJobModeHint(
        self: *const Tui,
        arena: std.mem.Allocator,
        openable: bool,
        stoppable: bool,
    ) std.mem.Allocator.Error![]const u8 {
        var out: std.Io.Writer.Allocating = .init(arena);
        if (openable) {
            if (self.keymap.keyForActionInMode("jobs", "tui.job_open")) |key| {
                out.writer.print("{s} Open", .{key}) catch return error.OutOfMemory;
            }
        }
        if (stoppable) {
            if (self.keymap.keyForActionInMode("jobs", "tui.job_stop")) |key| {
                out.writer.writeAll(if (out.written().len == 0) "" else " \u{b7} ") catch return error.OutOfMemory;
                out.writer.print("{s} Stop", .{key}) catch return error.OutOfMemory;
            }
        }
        return out.written();
    }

    fn maxJobIdWidth(self: *const Tui, indices: []const usize) usize {
        var width: usize = 0;
        for (indices) |job_idx| {
            width = @max(width, shortJobSuffix(self.jobs.items[job_idx].id).len);
        }
        return width;
    }

    fn makeJobRow(
        self: *const Tui,
        arena: std.mem.Allocator,
        pane: *const Pane,
        job: *const protocol.Job,
        now_ms: i64,
        in_jobs_mode: bool,
        selected: bool,
        indent: bool,
        id_width: usize,
        changes_at: *?i64,
    ) std.mem.Allocator.Error!View.JobRow {
        const openable = job.call_id.len > 0 and (pane.feed.transcript.hasCall(job.call_id) or
            pane.feed.hasGaps() or
            pane.feed.loading != null or
            pane.feed.replaying);
        const stoppable = job.status == null;
        const row_hint = if (in_jobs_mode and selected)
            try self.formatJobModeHint(arena, openable, stoppable)
        else
            "";
        return .{
            .segments = try formatJobRow(
                arena,
                &pane.view.theme,
                &pane.view.look,
                self.screen.icons,
                job,
                now_ms,
                in_jobs_mode,
                selected,
                indent,
                id_width,
                row_hint,
                changes_at,
            ),
            .kind = .{ .job = .{
                .id = try arena.dupe(u8, job.id),
                .openable = openable,
                .stoppable = stoppable,
            } },
        };
    }

    fn buildJobRows(
        self: *Tui,
        arena: std.mem.Allocator,
        pane: *Pane,
        now_ms: i64,
        changes_at: *?i64,
    ) std.mem.Allocator.Error![]const View.JobRow {
        const in_jobs_mode = pane == self.pane and self.hasActiveMode("jobs");
        if (!in_jobs_mode and self.options.jobs.max_rows == 0) {
            pane.jobs_expanded = false;
            return &.{};
        }
        const ordered = try self.orderedJobIndices(arena, pane.feed, in_jobs_mode, now_ms);
        if (ordered.len == 0) {
            if (!in_jobs_mode) pane.jobs_expanded = false;
            return &.{};
        }

        if (in_jobs_mode) {
            const limit: usize = 10;
            if (self.jobs_selected >= ordered.len) self.jobs_selected = ordered.len - 1;
            var window_start: usize = 0;
            var window_len: usize = @min(ordered.len, limit);
            if (ordered.len > limit) {
                if (self.jobs_selected >= limit) window_start = self.jobs_selected - limit + 1;
                window_len = @min(ordered.len - window_start, limit);
            }
            const visible = ordered[window_start .. window_start + window_len];
            const id_width = self.maxJobIdWidth(visible);
            const rows = try arena.alloc(View.JobRow, window_len);
            for (visible, 0..) |job_idx, row_i| {
                const selected = window_start + row_i == self.jobs_selected;
                rows[row_i] = try self.makeJobRow(
                    arena,
                    pane,
                    &self.jobs.items[job_idx],
                    now_ms,
                    true,
                    selected,
                    false,
                    id_width,
                    changes_at,
                );
            }
            return rows;
        }

        const id_width = self.maxJobIdWidth(ordered);
        if (ordered.len <= self.options.jobs.max_rows) {
            pane.jobs_expanded = false;
            const rows = try arena.alloc(View.JobRow, ordered.len);
            for (ordered, 0..) |job_idx, row_i| {
                rows[row_i] = try self.makeJobRow(
                    arena,
                    pane,
                    &self.jobs.items[job_idx],
                    now_ms,
                    false,
                    false,
                    false,
                    id_width,
                    changes_at,
                );
            }
            return rows;
        }

        std.debug.assert(ordered.len >= 2);
        const summary: View.JobRow = .{
            .segments = try formatJobsSummaryRow(
                arena,
                &pane.view.theme,
                &pane.view.look,
                ordered.len,
                pane.jobs_expanded,
            ),
            .kind = .toggle,
        };
        if (!pane.jobs_expanded) {
            return arena.dupe(View.JobRow, &.{summary});
        }
        const rows = try arena.alloc(View.JobRow, 1 + ordered.len);
        rows[0] = summary;
        for (ordered, 0..) |job_idx, row_i| {
            rows[row_i + 1] = try self.makeJobRow(
                arena,
                pane,
                &self.jobs.items[job_idx],
                now_ms,
                false,
                false,
                true,
                id_width,
                changes_at,
            );
        }
        return rows;
    }

    fn formatJobsSummaryRow(
        arena: std.mem.Allocator,
        theme: *const view_theme.Theme,
        look: *const tui_options.Look,
        count: usize,
        expanded: bool,
    ) std.mem.Allocator.Error!chrome.Row {
        std.debug.assert(count >= 2);
        const left = try arena.dupe(row_view.Span, &.{
            .{
                .text = look.background.text,
                .resolved = look.background.style,
                .animation = look.background.animation,
            },
            .{
                .text = try arena.print(" {d} background jobs running ", .{count}),
                .resolved = theme.tool_running,
            },
            .{
                .text = if (expanded) "\u{25be}" else "\u{25b8}",
                .resolved = theme.decoration,
            },
        });
        return arena.dupe(row_view.Segment, &.{left});
    }

    fn formatJobRow(
        arena: std.mem.Allocator,
        theme: *const view_theme.Theme,
        look: *const tui_options.Look,
        icons: ?*const ui_icons.Icons,
        job: *const protocol.Job,
        now_ms: i64,
        in_jobs_mode: bool,
        selected: bool,
        indent: bool,
        id_width: usize,
        hint: []const u8,
        changes_at: *?i64,
    ) std.mem.Allocator.Error!chrome.Row {
        var left: std.ArrayList(row_view.Span) = .empty;
        if (in_jobs_mode) {
            if (selected) {
                try left.append(arena, .{ .text = "\u{25b8}", .resolved = theme.focus });
                try left.append(arena, .{ .text = " " });
            } else {
                try left.append(arena, .{ .text = "  " });
            }
        } else if (indent) {
            try left.append(arena, .{ .text = "  " });
        }
        const show_running_mark = !indent;
        if (job.status == null) {
            if (show_running_mark) {
                try left.append(arena, .{
                    .text = look.background.text,
                    .resolved = look.background.style,
                    .animation = look.background.animation,
                });
            }
        } else {
            const glyph, const mark_style = jobStatusGlyph(job.status.?, theme);
            try left.append(arena, .{ .text = glyph, .resolved = mark_style });
        }
        const short_id = shortJobSuffix(job.id);
        const prefix: []const u8 = if (job.status == null and !show_running_mark) "" else " ";
        const pad = id_width -| short_id.len;
        const id_buf = try arena.alloc(u8, prefix.len + 1 + short_id.len + 1 + pad);
        var pos: usize = 0;
        @memcpy(id_buf[pos .. pos + prefix.len], prefix);
        pos += prefix.len;
        id_buf[pos] = '#';
        pos += 1;
        @memcpy(id_buf[pos .. pos + short_id.len], short_id);
        pos += short_id.len;
        @memset(id_buf[pos..], ' ');
        try left.append(arena, .{
            .text = id_buf,
            .style = .{ .role = .muted },
        });
        const row_style, const name_style, const icon_style = if (selected)
            .{ theme.selected, theme.selected, theme.selected }
        else if (job.status == null)
            .{ theme.tool_running, theme.tool_running_name, theme.tool_running_icon }
        else if (jobStatusIsError(job.status.?))
            .{ theme.tool_failed, theme.tool_failed_name, theme.tool_failed_icon }
        else
            .{ theme.tool_done, theme.tool_done_name, theme.tool_done_icon };
        const mode = look.tool_presentation;
        const show_icon = mode == .icon or mode == .both;
        const resolved_icon: ?[]const u8 = if (show_icon) if (icons) |cache|
            if (cache.enabled) if (job.icon) |value|
                if (cache.sourceFor(value) != null) value else null
            else
                null else null
        else
            null else null;
        const label = mode.label(job.tool, resolved_icon != null);
        const has_tool = resolved_icon != null or label.len > 0;
        if (resolved_icon) |value| {
            try left.append(arena, .{
                .text = "",
                .resolved = icon_style,
                .icon = try arena.dupe(u8, value),
            });
        }
        if (label.len > 0) {
            try left.append(arena, .{
                .text = if (resolved_icon != null) try arena.print(" {s}", .{label}) else try arena.dupe(u8, label),
                .resolved = name_style,
            });
        }
        const sep_after_tool: []const u8 = if (has_tool) "  " else "";
        if (job.status == null and job.display.text.len > 0) {
            try appendBlockSpans(arena, &left, job.display, selected, row_style, 80, has_tool);
        } else {
            const first_line = std.mem.sliceTo(job.summary, '\n');
            if (first_line.len > 0 and !std.mem.eql(u8, first_line, job.tool)) {
                const shown = first_line[0..content.cut(first_line, 80)];
                try left.append(arena, .{
                    .text = try arena.print("{s}{s}", .{ sep_after_tool, shown }),
                    .resolved = row_style,
                });
            }
            if (job.status == null and job.progress.len > 0) {
                const prog_line = std.mem.sliceTo(job.progress, '\n');
                if (prog_line.len > 0) {
                    const shown = prog_line[0..content.cut(prog_line, 80)];
                    const sep = if (first_line.len > 0 and !std.mem.eql(u8, first_line, job.tool))
                        " \u{b7} "
                    else
                        sep_after_tool;
                    try left.append(arena, .{
                        .text = try arena.print("{s}{s}", .{ sep, shown }),
                        .style = .{ .role = .muted },
                        .resolved = if (selected) theme.selected else null,
                    });
                }
            }
        }

        const end_ms = job.ended_ms orelse now_ms;
        const elapsed = try ui_status.formatElapsed(arena, end_ms - job.started_ms);
        if (job.status == null) {
            const elapsed_s: i64 = @divFloor(@max(now_ms - job.started_ms, 0), std.time.ms_per_s);
            const next_tick = job.started_ms + (elapsed_s + 1) * std.time.ms_per_s;
            changes_at.* = if (changes_at.*) |prev| @min(prev, next_tick) else next_tick;
        }
        const right_text = if (job.status) |status|
            try arena.print("{s} \u{b7} {s}", .{ jobStatusText(status), elapsed })
        else
            elapsed;
        const right_role: content.Role = if (job.status) |status|
            if (jobStatusIsError(status)) .err else .muted
        else
            .muted;
        var right_spans: std.ArrayList(row_view.Span) = .empty;
        if (hint.len > 0) {
            try right_spans.append(arena, .{ .text = hint, .style = .{ .role = .hint } });
            try right_spans.append(arena, .{ .text = " \u{b7} ", .style = .{ .role = .muted } });
        }
        try right_spans.append(arena, .{ .text = right_text, .style = .{ .role = right_role } });
        return arena.dupe(row_view.Segment, &.{ left.items, right_spans.items });
    }

    fn shortJobSuffix(id: []const u8) []const u8 {
        if (std.mem.findScalarLast(u8, id, '/')) |slash| return id[slash + 1 ..];
        return id;
    }

    fn jobStatusIsError(status: protocol.Job.Status) bool {
        return status == .failed;
    }

    fn appendBlockSpans(
        arena: std.mem.Allocator,
        out: *std.ArrayList(row_view.Span),
        block: content.Block,
        selected: bool,
        row_style: vaxis.Style,
        limit: usize,
        leading_gap: bool,
    ) std.mem.Allocator.Error!void {
        const line = std.mem.sliceTo(block.text, '\n');
        if (line.len == 0) return;
        const max_end = content.cut(line, limit);
        if (leading_gap) try out.append(arena, .{ .text = "  ", .resolved = row_style });
        if (block.runs.len == 0) {
            try out.append(arena, .{ .text = try arena.dupe(u8, line[0..max_end]), .resolved = row_style });
            return;
        }
        for (block.runs) |span| {
            const start = @min(@as(usize, span.start), max_end);
            const end = @min(@as(usize, span.start) + span.len, max_end);
            if (start >= end) continue;
            const plain_style = span.style.role == .normal and !span.style.bold and !span.style.italic;
            try out.append(arena, .{
                .text = try arena.dupe(u8, line[start..end]),
                .style = span.style,
                .resolved = if (selected or plain_style) row_style else null,
            });
        }
    }

    fn jobStatusGlyph(
        status: protocol.Job.Status,
        theme: *const view_theme.Theme,
    ) struct { []const u8, vaxis.Style } {
        return switch (status) {
            .completed => .{ "\u{2713}", theme.done },
            .stopped => .{ "\u{25a0}", theme.role(.muted) },
            .failed => .{ "\u{2717}", theme.failed },
        };
    }

    fn jobStatusText(status: protocol.Job.Status) []const u8 {
        return switch (status) {
            .completed => "done",
            .failed => "failed",
            .stopped => "stopped",
        };
    }

    fn selectedJob(self: *const Tui) ?*const protocol.Job {
        var arena_state: std.heap.ArenaAllocator = .init(self.gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const ordered = self.orderedJobIndices(arena, self.pane.feed, true, 0) catch return null;
        if (ordered.len == 0) return null;
        const idx = ordered[@min(self.jobs_selected, ordered.len - 1)];
        return &self.jobs.items[idx];
    }

    fn findJobById(self: *const Tui, id: []const u8) ?*const protocol.Job {
        for (self.jobs.items) |*job| {
            if (std.mem.eql(u8, job.id, id)) return job;
        }
        return null;
    }

    fn jobOpen(self: *Tui) !void {
        const job = self.selectedJob() orelse return;
        try self.openJob(self.pane, job.id);
    }

    fn openJob(self: *Tui, pane: *Pane, id: []const u8) !void {
        const job = self.findJobById(id) orelse return;
        if (pane.feed.transcript.openCall(job.call_id)) |idx| {
            pane.feed.clearPendingOpenCall(self.gpa);
            try self.focusOpenedCall(pane, idx);
            return;
        }
        const can_page = job.call_id.len > 0 and
            (pane.feed.hasGaps() or pane.feed.loading != null or pane.feed.replaying);
        if (can_page) {
            if (pane != self.pane) try self.focusPane(pane);
            self.popModeNamed("jobs");
            try pane.feed.setPendingOpenCall(self.gpa, job.call_id);
            try self.loadLastGap(pane.feed);
            return;
        }
        try self.showToast(.err, "Job call is not in this transcript", .{});
    }

    fn focusOpenedCall(self: *Tui, pane: *Pane, idx: usize) !void {
        if (pane != self.pane) try self.focusPane(pane);
        self.popModeNamed("jobs");
        _ = pane.feed.transcript.blurPartInput();
        self.screen.dropFrame();
        pane.view.dropFrame();
        pane.view.focusItem(idx);
        if (!self.hasActiveMode("transcript")) {
            if (Keymap.findMode(self.options.modes, "transcript")) |mode| {
                _ = self.keymap.pushMode(.{
                    .name = mode.name,
                    .exclusive = mode.exclusive,
                    .once = false,
                });
            }
        }
    }

    fn resolvePendingOpenCall(self: *Tui, feed: *Feed) !void {
        const call_id = feed.pending_open_call orelse return;
        if (feed.transcript.openCall(call_id)) |idx| {
            feed.clearPendingOpenCall(self.gpa);
            const target = if (self.pane.feed == feed)
                self.pane
            else
                self.workspace.firstPaneOn(feed) orelse return;
            try self.focusOpenedCall(target, idx);
            return;
        }
        if (feed.hasGaps()) {
            try self.loadLastGap(feed);
            return;
        }
        feed.clearPendingOpenCall(self.gpa);
        try self.showToast(.err, "Job call is not in this transcript", .{});
    }

    fn jobStop(self: *Tui) !void {
        const job = self.selectedJob() orelse return;
        try self.stopJob(job.id);
    }

    fn stopJob(self: *Tui, id: []const u8) !void {
        const job = self.findJobById(id) orelse return;
        if (job.status != null) {
            try self.showToast(.info, "Job already ended", .{});
            return;
        }
        try self.tryRequest(.{ .job_stop = try self.gpa.dupe(u8, job.id) });
    }

    fn cancelPendingKeys(self: *Tui) void {
        self.keymap.cancelPending();
    }

    /// Parses and installs `list` as the active key bindings.
    fn applyBindings(
        self: *Tui,
        list: []const tui_options.KeyBinding,
        notify_errors: bool,
    ) std.mem.Allocator.Error!void {
        var problems: std.ArrayList(Keymap.Problem) = .empty;
        defer problems.deinit(self.gpa);
        try self.keymap.apply(
            self.gpa,
            self.options_arena.allocator(),
            self.options.modes,
            list,
            if (notify_errors) &problems else null,
        );
        for (problems.items) |problem| switch (problem) {
            .invalid_mode => |name| try self.notifyFmt("The TUI cannot use the mode {s}", .{name}),
            .invalid_key => |key_text| try self.notifyFmt("The TUI cannot read the key {s}", .{key_text}),
            .unknown_mode => |name| try self.notifyFmt("The TUI has no mode {s}", .{name}),
            .unknown_action => |name| try self.notifyFmt("The TUI has no action {s}", .{name}),
        };
    }

    /// The core actions that keys can run in the focused pane. A surface pane
    /// has only `interrupt`, for the surface's agent.
    fn paneActions(self: *const Tui) []const protocol.Available {
        const pane_feed = self.pane.feed;
        if (pane_feed.surface == null) {
            return if (pane_feed.available) |message| message.actions else &.{};
        }
        const agent = self.partActionAgent(pane_feed);
        const message = (if (self.feedOf(agent)) |feed| feed.available else null) orelse
            return if (self.turnOf(agent).started_ms != null) &.{actions.interrupt} else &.{};
        for (message.actions, 0..) |action, index| {
            if (std.mem.eql(u8, action.name, actions.interrupt.name)) return message.actions[index..][0..1];
        }
        return &.{};
    }

    /// Whether the action `name` can run now in the focused pane.
    fn canRun(self: *const Tui, name: []const u8) bool {
        for (self.paneActions()) |action| {
            if (std.mem.eql(u8, action.name, name)) return true;
        }
        return false;
    }

    const ScopeMatch = union(enum) {
        none,
        prefix: keys.Key,
        blocked,
        done: KeyResult,
    };

    /// Matches `[pending_keys..., key]` against bindings in one mode scope
    /// (or global when `mode == null`), newest first.
    fn matchInScope(self: *Tui, key: vaxis.Key, mode: ?[]const u8, dialog_open: bool) !ScopeMatch {
        self.keymap.bindings.lockPointers();
        defer self.keymap.bindings.unlockPointers();
        var iter = self.keymap.matchScope(key, mode, dialog_open);
        while (iter.next()) |hit| switch (hit) {
            .prefix => |step| return .{ .prefix = step },
            .blocked => {
                self.cancelPendingKeys();
                return .blocked;
            },
            .action => |act| {
                const saved_len = self.keymap.pending_keys_len;
                self.keymap.pending_keys_len = 0;
                if (ownAction(act.name)) |name| {
                    const result = try self.runUiAction(name, act.args);
                    if (result == .passed) {
                        self.keymap.pending_keys_len = saved_len;
                        continue;
                    }
                    if (std.mem.eql(u8, name, "show_keys")) {
                        self.keymap.pending_keys_len = 0;
                        self.keymap.hints_due_ms = null;
                    } else {
                        self.cancelPendingKeys();
                        if (std.mem.eql(u8, name, "search") and self.search.editor.isEmpty()) try self.armKeyHints();
                    }
                    return .{ .done = result };
                }
                if (!dialog_open and try self.runCallKey(act.name)) {
                    self.cancelPendingKeys();
                    return .{ .done = .handled };
                }
                if (dialog_open or !self.canRun(act.name)) {
                    self.keymap.pending_keys_len = saved_len;
                    continue;
                }
                self.cancelPendingKeys();
                try self.startCoreAction(act.name, act.args, act.args.len == 0);
                return .{ .done = .handled };
            },
        };
        return .none;
    }

    fn isModifierOrLockKey(key: vaxis.Key) bool {
        return key.isModifier() or
            key.codepoint == vaxis.Key.iso_level_3_shift or
            key.codepoint == vaxis.Key.iso_level_5_shift or
            key.codepoint == vaxis.Key.caps_lock or
            key.codepoint == vaxis.Key.num_lock or
            key.codepoint == vaxis.Key.scroll_lock;
    }

    /// Routes `key` through dialogs, active modes, global bindings, or the editor.
    fn pressKey(self: *Tui, key: vaxis.Key) !KeyResult {
        if (isModifierOrLockKey(key)) return .handled;
        if (!self.dialogs.hasModal() and self.info.isOpen()) {
            if (key.matches(vaxis.Key.escape, .{}) or key.matches(vaxis.Key.enter, .{})) {
                self.info.close();
                self.showShape(.default);
            }
            return .handled;
        }
        if (self.dialogs.isEmpty()) {
            if (self.search.open) return self.searchKey(key);
        }
        const outcome = try self.dialogs.handleKey(key);
        switch (outcome) {
            .none, .ignored => {},
            .handled => return .handled,
            .toggle_sessions_scope => {
                try self.openSessions(!self.sessions_all);
                return .handled;
            },
            .answered => |answered| return try self.answer(answered),
        }
        const dialog_open = outcome == .ignored;
        if (!dialog_open and self.pane.feed.transcript.hasFocusedPartInput()) {
            return self.handlePartInputKey(key);
        }
        if (!dialog_open and self.pane.feed.surface == null and self.pane.completion.session != null and
            self.keymap.pending_keys_len == 0 and self.keymap.mode_depth == 0)
        {
            if (try self.handleCompletionKey(key)) return .handled;
        }
        const had_pending = self.keymap.pending_keys_len > 0;
        const was_help_open = self.keymap.hints_visible and !had_pending;
        if (had_pending and key.matches(vaxis.Key.escape, .{})) {
            self.cancelPendingKeys();
            return .handled;
        }
        if (was_help_open and key.matches(vaxis.Key.escape, .{})) {
            self.keymap.hints_visible = false;
            return .handled;
        }
        var exclusive = false;
        if (!dialog_open and self.keymap.mode_depth > 0) {
            const top = self.keymap.mode_depth - 1;
            var idx = self.keymap.mode_depth;
            while (idx > 0) {
                idx -= 1;
                const active = self.keymap.mode_stack[idx];
                const depth_before = self.keymap.mode_depth;
                switch (try self.matchInScope(key, active.name, false)) {
                    .prefix => |step| {
                        if (was_help_open) self.keymap.hints_visible = false;
                        self.keymap.pushPending(step);
                        try self.armKeyHints();
                        return .handled;
                    },
                    .blocked => return .handled,
                    .done => |result| {
                        if (active.once and self.keymap.mode_depth == depth_before and idx < self.keymap.mode_depth) {
                            self.keymap.removeModeAt(idx);
                        }
                        return result;
                    },
                    .none => {},
                }
                if (idx == top and !had_pending and key.matches(vaxis.Key.escape, .{})) {
                    const was_transcript = self.hasActiveMode("transcript");
                    _ = self.keymap.popMode();
                    self.syncTranscriptFocus(was_transcript);
                    return .handled;
                }
                if (active.exclusive) exclusive = true;
            }
        }
        if (exclusive) {
            if (!had_pending and self.pane.feed.surface != null and
                self.hasActiveMode("transcript") and self.handleSurfaceTabKey(key))
            {
                if (was_help_open) self.keymap.hints_visible = false;
                return .handled;
            }
            if (key.matches('?', .{}) or self.keymap.runsGlobally(key, "tui.show_keys")) {
                self.keymap.toggleHints();
                return .handled;
            }
            if (had_pending) self.cancelPendingKeys();
            if (was_help_open) self.keymap.hints_visible = false;
            return .handled;
        }
        if (!had_pending and !dialog_open and key.matches(vaxis.Key.escape, .{})) {
            if (self.pane.view.selection != null) {
                self.pane.view.unselect();
                return .handled;
            }
            if (self.pane.view.focus != null) {
                self.pane.view.clearFocus();
                return .handled;
            }
        }
        switch (try self.matchInScope(key, null, dialog_open)) {
            .prefix => |step| {
                if (was_help_open) self.keymap.hints_visible = false;
                self.keymap.pushPending(step);
                try self.armKeyHints();
                return .handled;
            },
            .blocked => return .handled,
            .done => |result| return result,
            .none => {},
        }
        if (had_pending) {
            if (key.matches('?', .{})) {
                self.keymap.toggleHints();
                return .handled;
            }
            self.cancelPendingKeys();
            return .handled;
        }
        if (was_help_open) self.keymap.hints_visible = false;
        if (outcome == .none and self.pane.feed.surface != null) {
            if (self.handleSurfaceTabKey(key)) return .handled;
        }
        if (outcome == .none and self.pane.feed.surface == null) {
            if (try self.pane.editor.handleUnboundKey(key, self.focusedPaneWidth())) {
                try self.syncCompletion(self.pane);
            }
        }
        return .handled;
    }

    fn setAttachmentProviders(
        self: *Tui,
        list: []const attachments.AttachmentProvider,
    ) std.mem.Allocator.Error!void {
        owned.deinit(self.gpa, self.attachment_providers);
        self.attachment_providers = list;
        for (self.workspace.panes.items) |pane| {
            pane.completion.syncProviders(self.attachment_providers, pane.editor.annotations.items);
            pane.completion_menu.reset();
        }
        for (self.workspace.saved.items) |saved| {
            for (saved.panes.items) |pane| {
                pane.completion.syncProviders(self.attachment_providers, pane.editor.annotations.items);
                pane.completion_menu.reset();
            }
        }
        self.dirty = true;
    }

    fn clearPendingCompletionForPane(self: *Tui, pane: *Pane) void {
        for (self.pending.items) |*sent| {
            if (sent.complete) |*comp| {
                if (comp.pane == pane) comp.pane = null;
            }
        }
    }

    fn handleCompletionKey(self: *Tui, key: vaxis.Key) !bool {
        if (key.matches(vaxis.Key.escape, .{})) {
            self.pane.completion.dismiss();
            self.pane.completion_menu.reset();
            self.dirty = true;
            return true;
        }
        if (key.matches(vaxis.Key.up, .{}) or key.matches('p', .{ .ctrl = true })) {
            self.pane.completion.moveSelection(-1);
            self.dirty = true;
            return true;
        }
        if (key.matches(vaxis.Key.down, .{}) or key.matches('n', .{ .ctrl = true })) {
            self.pane.completion.moveSelection(1);
            self.dirty = true;
            return true;
        }
        if (key.matches(vaxis.Key.tab, .{}) or key.matches(vaxis.Key.enter, .{})) {
            const consumed = try self.acceptCompletion();
            if (consumed) return true;
            if (self.pane.completion.session != null) return true;
            return key.matches(vaxis.Key.tab, .{});
        }
        return false;
    }

    fn syncCompletion(self: *Tui, pane: *Pane) !void {
        if (pane.feed.surface != null) {
            pane.completion.dismiss();
            pane.completion_menu.reset();
            return;
        }
        try pane.completion.setAgent(self.agentOf(pane.feed));
        const now_ms = std.Io.Clock.awake.now(self.io).toMilliseconds();
        const maybe_req = try pane.completion.onTextChanged(
            pane.editor.slice(),
            pane.editor.cursor,
            self.attachment_providers,
            now_ms,
        );
        if (maybe_req) |req| {
            defer req.deinit(self.gpa);
            try self.sendCompleteFetch(pane, req);
        } else if (pane.completion.session) |*sess| {
            if (sess.pending_due_ms) |due| {
                try self.armTimer(@max(due - now_ms, 1), onCompletionTick);
            }
        } else {
            pane.completion_menu.reset();
        }
        self.dirty = true;
    }

    fn acceptCompletion(self: *Tui) !bool {
        const pane = self.pane;
        const outcome = try pane.completion.accept();
        defer outcome.deinit(self.gpa);
        switch (outcome) {
            .none => {
                if (pane.completion.session == null) pane.completion_menu.reset();
                return false;
            },
            .navigate => |nav| {
                try pane.editor.replaceCompletionRange(nav.range, nav.replacement, null);
                pane.completion_menu.reset();
                if (nav.request) |req| try self.sendCompleteFetch(pane, req);
                self.dirty = true;
                return true;
            },
            .commit => |com| {
                const ann: ?completion.Annotation = if (com.annotation) |a| .{
                    .range = a.range,
                    .provider = try self.gpa.dupe(u8, a.provider),
                    .value = try self.gpa.dupe(u8, a.value),
                    .available = a.available,
                } else null;
                try pane.editor.replaceCompletionRange(com.range, com.replacement, ann);
                pane.completion_menu.reset();
                self.dirty = true;
                return true;
            },
        }
    }

    fn sendCompleteFetch(self: *Tui, pane: *Pane, req: completion.FetchRequest) !void {
        if (!self.attached or !self.canRequest()) {
            pane.completion.failRequest(req.request_id);
            return;
        }
        const args: actions.CompleteArgs = .{
            .provider = req.provider,
            .query = req.query,
        };
        const args_json = try std.json.Stringify.valueAlloc(self.gpa, args, .{});
        errdefer self.gpa.free(args_json);
        const name = try self.gpa.dupe(u8, "complete");
        errdefer self.gpa.free(name);
        const agent = try self.gpa.dupe(u8, req.agent_id);
        errdefer self.gpa.free(agent);
        const comp_agent = try self.gpa.dupe(u8, req.agent_id);
        errdefer self.gpa.free(comp_agent);
        const comp_base = try self.gpa.dupe(u8, req.base);
        errdefer self.gpa.free(comp_base);
        if (!self.core.send(.{
            .id = self.next_id,
            .method = .{ .action_run = .{
                .agent = agent,
                .name = name,
                .args = .{ .text = args_json },
            } },
        })) {
            self.gpa.free(comp_base);
            self.gpa.free(comp_agent);
            self.gpa.free(agent);
            self.gpa.free(name);
            self.gpa.free(args_json);
            pane.completion.failRequest(req.request_id);
            return;
        }
        self.pending.appendAssumeCapacity(.{
            .id = self.next_id,
            .complete = .{
                .pane = pane,
                .request_id = req.request_id,
                .agent_id = comp_agent,
                .providers_epoch = req.providers_epoch,
                .base = comp_base,
            },
        });
        self.next_id +%= 1;
    }

    fn handleCompleteReply(self: *Tui, comp: PendingComplete, outcome: protocol.Response.Outcome) !void {
        const pane = comp.pane orelse return;
        switch (outcome) {
            .err => pane.completion.failRequest(comp.request_id),
            .result => |res| {
                if (res != .action_run or res.action_run.text.len == 0) {
                    pane.completion.failRequest(comp.request_id);
                    return;
                }
                const parsed = std.json.parseFromSlice(
                    actions.CompleteResult,
                    self.gpa,
                    res.action_run.text,
                    .{ .ignore_unknown_fields = true },
                ) catch {
                    pane.completion.failRequest(comp.request_id);
                    return;
                };
                defer parsed.deinit();
                _ = try pane.completion.onReply(
                    comp.request_id,
                    comp.agent_id,
                    comp.providers_epoch,
                    comp.base,
                    parsed.value,
                );
                if (try pane.completion.tick(0)) |req| {
                    defer req.deinit(self.gpa);
                    try self.sendCompleteFetch(pane, req);
                }
            },
        }
        self.dirty = true;
    }

    fn onCompletionTick(self: *Tui, _: *vxfw.EventContext) anyerror!void {
        const now_ms = std.Io.Clock.awake.now(self.io).toMilliseconds();
        for (self.workspace.panes.items) |pane| {
            const req = try pane.completion.tick(now_ms) orelse continue;
            defer req.deinit(self.gpa);
            try self.sendCompleteFetch(pane, req);
            self.dirty = true;
        }
    }

    /// Acts on the answer to the dialog on top, then closes the dialog.
    fn answer(self: *Tui, answered: dialog_view.Answered) !KeyResult {
        switch (answered.source) {
            .core => {
                if (!self.canRequest()) {
                    try self.showToast(.err, busy, .{});
                    return .handled;
                }
                const copy = try answered.reply.dupe(self.gpa);
                if (!self.request(.{ .dialog_reply = copy }, null)) {
                    copy.deinit(self.gpa);
                    try self.showToast(.err, busy, .{});
                    return .handled;
                }
                self.dialogs.pop();
            },
            .action_param => try self.handleActionParamAnswer(answered.reply.answer),
            .command_palette => {
                self.dialogs.pop();
                const index = if (answered.reply.answer.first()) |choice| choice.index else std.math.maxInt(u32);
                const picked: ?PaletteEntry = if (index < self.palette_entries.items.len)
                    self.palette_entries.orderedRemove(index)
                else
                    null;
                self.clearPaletteEntries();
                const target = picked orelse return .handled;
                defer target.deinit(self.gpa);
                switch (target) {
                    .tui => |name| {
                        const result = try self.runUiAction(name, "");
                        return if (result == .passed) .handled else result;
                    },
                    .core => |name| try self.startCoreAction(name, "", true),
                    .surface => |sid| try self.showSurface(sid, null),
                    .call => |call| try self.runCallAction(self.pane.feed, call.name, call.call_id),
                    .all_calls => |name| for (self.pane.feed.transcript.runningTools()) |tool| {
                        if (offers(tool, name)) try self.runCallAction(self.pane.feed, name, tool.id);
                    },
                }
            },
            .agent_picker => {
                self.dialogs.pop();
                var chosen_id: ?[]u8 = null;
                var next_view: ?AgentPickerView = null;
                if (answered.reply.answer.first()) |choice| {
                    const index = choice.index;
                    if (index < self.agent_choices.len) {
                        switch (self.agent_choices[index]) {
                            .agent => |id| chosen_id = try self.gpa.dupe(u8, id),
                            .view => |view| next_view = view,
                        }
                    }
                }
                const target_split = self.agent_picker_split;
                self.clearAgentChoices();
                if (next_view) |view| {
                    try self.openAgentPickerView(view);
                } else {
                    self.agent_picker_split = null;
                    if (chosen_id) |id| {
                        defer self.gpa.free(id);
                        if (target_split) |split| {
                            try self.openPane(id, split);
                        } else {
                            try self.showAgent(self.pane, id);
                        }
                    }
                }
            },
            .session_picker => {
                self.dialogs.pop();
                defer self.clearSessionChoices();
                const index = if (answered.reply.answer.first()) |picked| picked.index else std.math.maxInt(u32);
                if (index < self.session_choices.len) {
                    const choice = self.session_choices[index];
                    const current_id = if (self.session) |session| session.id else "";
                    if (choice.id.len > 0 and std.mem.eql(u8, choice.id, current_id)) {
                        return .handled;
                    }
                    if (choice.olderCore()) {
                        try self.notify("Cannot open session: it is held by an older jig");
                        return .handled;
                    }
                    const id = try self.gpa.dupe(u8, choice.id);
                    errdefer self.gpa.free(id);
                    const cwd = try self.gpa.dupe(u8, choice.cwd);
                    errdefer self.gpa.free(cwd);
                    const socket: ?[]const u8 = if (choice.socket) |path| try self.gpa.dupe(u8, path) else null;
                    if (self.switch_target) |old| old.deinit(self.gpa);
                    self.switch_target = .{ .id = id, .cwd = cwd, .socket = socket };
                    return .switch_session;
                }
            },
        }
        return .handled;
    }

    fn clearPaletteEntries(self: *Tui) void {
        for (self.palette_entries.items) |entry| entry.deinit(self.gpa);
        self.palette_entries.clearRetainingCapacity();
    }

    fn clearAgents(self: *Tui) void {
        for (self.agents.items) |agent| agent.deinit(self.gpa);
        self.agents.clearRetainingCapacity();
        self.clearRuns();
    }

    fn clearRuns(self: *Tui) void {
        for (self.turns.keys(), self.turns.values()) |id, agent_turn| {
            self.gpa.free(id);
            agent_turn.deinit(self.gpa);
        }
        self.turns.clearRetainingCapacity();
    }

    /// The turn state of the agent `id`.
    fn turnOf(self: *const Tui, id: []const u8) AgentTurn {
        return self.turns.get(id) orelse .{};
    }

    /// The turn state of the agent that `feed` follows.
    fn feedTurn(self: *const Tui, feed: *const Feed) AgentTurn {
        if (feed.surface != null) return .{};
        return self.turnOf(self.agentOf(feed));
    }

    fn clearSurfaces(self: *Tui) void {
        for (self.surfaces.items) |surf| surf.deinit(self.gpa);
        self.surfaces.clearRetainingCapacity();
        self.clearReportedSurfaceViews();
    }

    fn clearReportedSurfaceViews(self: *Tui) void {
        for (self.reported_surface_views.items) |entry| entry.deinit(self.gpa);
        self.reported_surface_views.clearRetainingCapacity();
    }

    fn dropReportedSurfaceViews(self: *Tui, surface_id: []const u8) void {
        for (self.reported_surface_views.items, 0..) |entry, idx| {
            if (std.mem.eql(u8, entry.id, surface_id)) {
                entry.deinit(self.gpa);
                _ = self.reported_surface_views.orderedRemove(idx);
                return;
            }
        }
    }

    fn surfaceViewForRect(
        self: *const Tui,
        rect: layout.Rect,
        win_width: u16,
        win_height: u16,
    ) ?protocol.SurfaceView {
        const bar_rows: u16 = if (rect.height > 0) @min(rect.height, self.screen.barRows()) else 0;
        const cols: u16 = rect.width -| (1 + gutters.width);
        const rows: u16 = (rect.height -| bar_rows) -| 2;
        if (cols == 0 or rows == 0) return null;
        var view: protocol.SurfaceView = .{ .cols = cols, .rows = rows };
        if (self.vx.screen.width_pix > 0 and self.vx.screen.height_pix > 0 and win_width > 0 and win_height > 0) {
            const cell_w: u32 = self.vx.screen.width_pix / win_width;
            const cell_h: u32 = self.vx.screen.height_pix / win_height;
            if (cell_w > 0 and cell_h > 0) {
                view.width = @as(u32, cols) * cell_w;
                view.height = @as(u32, rows) * cell_h;
            }
        }
        return view;
    }

    fn equalSurfaceViews(a: []const protocol.SurfaceView, b: []const protocol.SurfaceView) bool {
        if (a.len != b.len) return false;
        for (a, b) |lhs, rhs| {
            if (!lhs.eql(rhs)) return false;
        }
        return true;
    }

    fn sendSurfaceView(
        self: *Tui,
        surface_id: []const u8,
        views: []const protocol.SurfaceView,
    ) !bool {
        if (!self.hasRoom()) return false;
        const id_copy = try self.gpa.dupe(u8, surface_id);
        errdefer self.gpa.free(id_copy);
        const views_copy: []const protocol.SurfaceView = if (views.len > 0)
            try self.gpa.dupe(protocol.SurfaceView, views)
        else
            &.{};
        errdefer if (views_copy.len > 0) self.gpa.free(views_copy);
        if (!self.request(.{ .surface_view = .{ .surface = id_copy, .views = views_copy } }, null)) {
            self.gpa.free(id_copy);
            if (views_copy.len > 0) self.gpa.free(views_copy);
            return false;
        }
        return true;
    }

    fn syncSurfaceViews(
        self: *Tui,
        arena: std.mem.Allocator,
        placed: []const layout.Tree(*Pane).Placed,
        win_width: u16,
        win_height: u16,
    ) !void {
        if (!self.attached or self.session == null) return;
        const Group = struct {
            id: []const u8,
            views: std.ArrayList(protocol.SurfaceView) = .empty,
        };
        var desired: std.ArrayList(Group) = .empty;
        for (placed) |entry| {
            const sid = entry.leaf.feed.surface orelse continue;
            const view = self.surfaceViewForRect(entry.rect, win_width, win_height) orelse continue;
            var found: ?*Group = null;
            for (desired.items) |*existing| {
                if (std.mem.eql(u8, existing.id, sid)) {
                    found = existing;
                    break;
                }
            }
            const target_group = found orelse blk: {
                try desired.append(arena, .{ .id = sid });
                break :blk &desired.items[desired.items.len - 1];
            };
            if (target_group.views.items.len < protocol.max_surface_views) {
                try target_group.views.append(arena, view);
            }
        }

        var i: usize = 0;
        while (i < self.reported_surface_views.items.len) {
            const id = self.reported_surface_views.items[i].id;
            var still_open = false;
            for (desired.items) |group| {
                if (std.mem.eql(u8, group.id, id)) {
                    still_open = true;
                    break;
                }
            }
            if (still_open) {
                i += 1;
                continue;
            }
            if (!try self.sendSurfaceView(id, &.{})) return;
            self.reported_surface_views.items[i].deinit(self.gpa);
            _ = self.reported_surface_views.orderedRemove(i);
        }

        for (desired.items) |group| {
            var existing_idx: ?usize = null;
            for (self.reported_surface_views.items, 0..) |entry, idx| {
                if (std.mem.eql(u8, entry.id, group.id)) {
                    existing_idx = idx;
                    break;
                }
            }
            if (existing_idx) |idx| {
                if (equalSurfaceViews(self.reported_surface_views.items[idx].views, group.views.items)) {
                    continue;
                }
            }
            if (!try self.sendSurfaceView(group.id, group.views.items)) return;
            const id_copy = try self.gpa.dupe(u8, group.id);
            errdefer self.gpa.free(id_copy);
            const views_copy = try self.gpa.dupe(protocol.SurfaceView, group.views.items);
            errdefer self.gpa.free(views_copy);
            const updated: ReportedSurfaceViews = .{ .id = id_copy, .views = views_copy };
            if (existing_idx) |idx| {
                self.reported_surface_views.items[idx].deinit(self.gpa);
                self.reported_surface_views.items[idx] = updated;
            } else {
                try self.reported_surface_views.append(self.gpa, updated);
            }
        }
    }

    fn findSurface(self: *const Tui, surface_id: []const u8) ?*const protocol.Surface {
        for (self.surfaces.items) |*surf| {
            if (std.mem.eql(u8, surf.id, surface_id)) return surf;
        }
        return null;
    }

    fn onSurfaceUpdate(self: *Tui, surf: protocol.Surface) !void {
        const gpa = self.gpa;
        var stored_ptr: *const protocol.Surface = undefined;
        var replaced = false;
        for (self.surfaces.items) |*existing| {
            if (std.mem.eql(u8, existing.id, surf.id)) {
                existing.deinit(gpa);
                existing.* = surf;
                stored_ptr = existing;
                replaced = true;
                break;
            }
        }
        if (!replaced) {
            self.surfaces.append(gpa, surf) catch |err| {
                surf.deinit(gpa);
                return err;
            };
            stored_ptr = &self.surfaces.items[self.surfaces.items.len - 1];
        }

        const heading = if (stored_ptr.title.len > 0) stored_ptr.title else stored_ptr.id;
        if (self.workspace.surfaceFeed(stored_ptr.id)) |feed| {
            self.workspace.holdPlaces(feed);
            feed.transcript.setSurface(heading, stored_ptr.parts, &self.conversions);
            self.workspace.dropFrames(feed);
            try self.showChrome();
            self.dirty = true;
            return;
        }

        if (!stored_ptr.open) {
            try self.showChrome();
            return;
        }

        if (self.workspace.currentTabSurfacePane()) |existing_pane| {
            try self.switchPaneToSurface(existing_pane, stored_ptr);
            return;
        }

        const area = self.screen.area(self.width, self.height);
        const opened = try self.workspace.openSurfacePane(
            gpa,
            self.io,
            stored_ptr.id,
            .vertical,
            self.workspaceDefaults(),
            area,
            self.width,
            self.height,
        );
        if (opened) |pane| {
            self.clearSplitState();
            pane.feed.transcript.setSurface(heading, stored_ptr.parts, &self.conversions);
            self.workspace.dropFrames(pane.feed);
            try self.showChrome();
            self.dirty = true;
        }
    }

    fn onSurfaceRemove(self: *Tui, remove: []const u8) !void {
        const gpa = self.gpa;
        defer gpa.free(remove);
        self.dropReportedSurfaceViews(remove);
        for (self.surfaces.items, 0..) |surf, idx| {
            if (std.mem.eql(u8, surf.id, remove)) {
                surf.deinit(gpa);
                _ = self.surfaces.orderedRemove(idx);
                break;
            }
        }
        self.closeActionFlowIf(.pick_surface);
        self.closeActionFlowIf(.remove_surface);
        while (self.workspace.firstPaneOnSurface(remove)) |pane| {
            self.clearSplitState();
            switch (try self.workspace.closeAnyPane(gpa, pane)) {
                .keep => {
                    try self.showAgent(pane, self.rootId());
                    break;
                },
                .removed => |removed| {
                    if (removed.next_focus) |next| try self.focusPane(next);
                    try self.releasePane(pane);
                },
            }
        }
        try self.showChrome();
        self.dirty = true;
    }

    fn switchPaneToSurface(self: *Tui, pane: *Pane, surf: *const protocol.Surface) !void {
        if (pane == self.pane) _ = pane.feed.transcript.blurPartInput();
        const orphan = try self.workspace.switchPaneSurface(
            self.gpa,
            pane,
            surf.id,
            self.workspaceDefaults(),
        );
        if (orphan) |old_feed| self.dropFeed(old_feed);
        const heading = if (surf.title.len > 0) surf.title else surf.id;
        pane.feed.transcript.setSurface(heading, surf.parts, &self.conversions);
        self.workspace.dropFrames(pane.feed);
        try self.showChrome();
        self.dirty = true;
    }

    /// Focuses `pane` and shows its tab.
    fn revealPane(self: *Tui, pane: *Pane) !void {
        for (self.workspace.tabs.items, 0..) |tab, idx| {
            if (tab.layout.contains(pane)) {
                try self.showTab(@intCast(idx));
                break;
            }
        }
        try self.focusPane(pane);
    }

    /// Focuses the prompt of the agent whose surface the focused pane shows, or
    /// else the root agent's prompt. Opens a pane when no pane shows these
    /// agents. Returns false when the focused pane shows no surface.
    fn leaveSurface(self: *Tui) !bool {
        if (self.pane.feed.surface == null) return false;
        const agent = self.partActionAgent(self.pane.feed);
        const feed = self.feedOf(agent) orelse self.feedOf(self.rootId()) orelse {
            try self.openPane(self.rootId(), .vertical);
            return true;
        };
        const layout_shown = &self.currentTab().layout;
        const pane = for (self.workspace.panes.items) |pane| {
            if (pane.feed == feed and layout_shown.contains(pane)) break pane;
        } else self.workspace.firstPaneOn(feed) orelse return false;
        try self.revealPane(pane);
        return true;
    }

    /// Moves the focus from a text field or a surface to a prompt. Returns
    /// false when there is no room for a pane with a prompt.
    fn focusPrompt(self: *Tui) !bool {
        if (self.pane.feed.transcript.blurPartInput()) self.dirty = true;
        _ = try self.leaveSurface();
        return self.pane.feed.surface == null;
    }

    pub fn showSurface(self: *Tui, surface_id: []const u8, split: ?Split) !void {
        const surf = self.findSurface(surface_id) orelse {
            try self.notify("Unknown surface");
            return;
        };
        if (split) |mode| {
            try self.openSurface(surface_id, mode);
            return;
        }
        if (self.workspace.firstPaneOnSurface(surface_id)) |existing| return self.revealPane(existing);
        const target: ?*Pane = if (self.pane.feed.surface != null)
            self.pane
        else
            self.workspace.currentTabSurfacePane();
        if (target) |pane| {
            try self.switchPaneToSurface(pane, surf);
            try self.focusPane(pane);
            return;
        }
        try self.openSurface(surface_id, .vertical);
    }

    pub fn openSurface(self: *Tui, surface_id: []const u8, split: Split) !void {
        self.clearSplitState();
        if (self.workspace.firstPaneOnSurface(surface_id)) |existing| return self.revealPane(existing);
        const area = self.screen.area(self.width, self.height);
        const opened = try self.workspace.openSurfacePane(
            self.gpa,
            self.io,
            surface_id,
            split,
            self.workspaceDefaults(),
            area,
            self.width,
            self.height,
        ) orelse {
            try self.showToast(.warning, "Not enough space for another pane", .{});
            return;
        };
        if (self.findSurface(surface_id)) |surf| {
            const heading = if (surf.title.len > 0) surf.title else surf.id;
            opened.feed.transcript.setSurface(heading, surf.parts, &self.conversions);
            self.workspace.dropFrames(opened.feed);
        }
        try self.focusPane(opened);
    }

    /// The activity of the oldest open core dialog that the agent `id` waits
    /// for, or null when there is none.
    fn waitingOn(self: *const Tui, id: []const u8) ?[]const u8 {
        for (self.dialogs.open.items) |shown| {
            if (shown.source != .core) continue;
            const asker = shown.dialog.agent;
            if (asker.len > 0 and std.mem.eql(u8, protocol.bareId(asker), id)) return shown.dialog.activity;
        }
        return null;
    }

    /// The turn state of the agent `id`, which it adds when missing.
    fn turnFor(self: *Tui, id: []const u8) !*AgentTurn {
        const entry = try self.turns.getOrPut(self.gpa, id);
        if (!entry.found_existing) {
            entry.key_ptr.* = self.gpa.dupe(u8, id) catch |err| {
                self.turns.swapRemoveAt(entry.index);
                return err;
            };
            entry.value_ptr.* = .{};
        }
        return entry.value_ptr;
    }

    /// Takes ownership of `snapshot`.
    fn useAgent(self: *Tui, snapshot: protocol.AgentSnapshot) !void {
        defer snapshot.state.deinit(self.gpa);
        const agent = snapshot.agent;
        var replaced = false;
        for (self.agents.items) |*existing| if (std.mem.eql(u8, existing.id, agent.id)) {
            existing.deinit(self.gpa);
            existing.* = agent;
            replaced = true;
            break;
        };
        if (!replaced) {
            self.agents.append(self.gpa, agent) catch |err| {
                agent.deinit(self.gpa);
                return err;
            };
        }
        try self.useState(agent.id, snapshot.state);
        try self.showAgentLine(agent);
    }

    fn onRunning(self: *Tui, id: []const u8) !void {
        for (self.workspace.feeds.items) |feed| {
            if (!std.mem.eql(u8, self.agentOf(feed), id)) continue;
            feed.transcript.setRunning(true);
            feed.unseen = false;
            self.done = false;
            if (feed.failure) |text| self.gpa.free(text);
            feed.failure = null;
            _ = try self.showActivity(feed);
        }
    }

    fn onIdle(self: *Tui, id: []const u8, failure: ?[]const u8, completed: bool) !void {
        for (self.workspace.feeds.items) |feed| {
            if (!std.mem.eql(u8, self.agentOf(feed), id)) continue;
            feed.transcript.setRunning(false);
            if (feed.failure) |text| self.gpa.free(text);
            feed.failure = if (failure) |text| try self.gpa.dupe(u8, text) else null;
            feed.unseen = completed and (!self.focused or feed != self.pane.feed);
            if (completed) self.done = true;
            _ = try self.showActivity(feed);
        }
    }

    fn copyTurn(self: *Tui, state: protocol.AgentState) !AgentTurn {
        var copy: AgentTurn = .{
            .started_ms = state.started_ms,
            .calls = state.calls,
            .active_ms = state.active_ms,
        };
        errdefer copy.deinit(self.gpa);
        if (state.activity) |activity| if (activity.text.len > 0) {
            copy.activity = .{ .text = try self.gpa.dupe(u8, activity.text), .progress = activity.progress };
        };
        if (state.retry) |retry| copy.retry = try owned.dupe(self.gpa, retry);
        if (state.ended) |ended| if (ended.@"error") |text| {
            copy.failure = try self.gpa.dupe(u8, firstLine(text));
        };
        return copy;
    }

    /// Applies the turn state of the agent `id`. Copies what it keeps.
    fn useState(self: *Tui, id: []const u8, state: protocol.AgentState) !void {
        const known = self.turns.contains(id);
        const agent_turn = try self.turnFor(id);
        const was_running = agent_turn.started_ms != null;
        const next = try self.copyTurn(state);
        agent_turn.deinit(self.gpa);
        agent_turn.* = next;
        if (state.started_ms != null) {
            if (!was_running) try self.onRunning(id);
        } else if (state.ended) |ended| if (was_running or !known) {
            const completed = was_running and ended.reason == .completed and next.failure == null;
            try self.onIdle(id, next.failure, completed);
        };
        for (self.workspace.feeds.items) |feed| {
            if (std.mem.eql(u8, self.agentOf(feed), id)) _ = try self.showActivity(feed);
        }
    }

    fn clearAgentChoices(self: *Tui) void {
        owned.deinit(self.gpa, self.agent_choices);
        self.agent_choices = &.{};
    }

    fn clearActionFlow(self: *Tui) void {
        if (self.action_flow) |*flow| {
            flow.deinit(self.gpa);
            self.action_flow = null;
        }
    }

    fn closeActionFlowIf(self: *Tui, action: UiAction) void {
        const flow = self.action_flow orelse return;
        switch (flow.target) {
            .tui => |target| if (target.action == action) {
                self.dialogs.close(.action_param, 0);
                self.clearActionFlow();
            },
            .core => {},
        }
    }

    fn parseInitialArgs(gpa: std.mem.Allocator, flow: *ActionFlow, args_json: []const u8) !void {
        if (args_json.len == 0) return;
        var parsed = std.json.parseFromSlice(std.json.Value, gpa, args_json, .{}) catch return;
        defer parsed.deinit();
        if (parsed.value != .object) return;
        var it = parsed.value.object.iterator();
        while (it.next()) |entry| {
            const val_json = try std.json.Stringify.valueAlloc(gpa, entry.value_ptr.*, .{});
            defer gpa.free(val_json);
            try flow.putArg(gpa, entry.key_ptr.*, val_json);
        }
    }

    fn startCoreAction(self: *Tui, name: []const u8, args_json: []const u8, interactive: bool) !void {
        const params: []const actions.Param = blk: {
            for (self.paneActions()) |action| {
                if (std.mem.eql(u8, action.name, name)) break :blk action.params;
            }
            break :blk &.{};
        };
        var needs_flow = false;
        for (params) |param| {
            if (param.required or (interactive and param.prompt)) {
                needs_flow = true;
                break;
            }
        }
        if (!needs_flow) return self.runCoreAction(name, args_json);

        const owned_name = try self.gpa.dupe(u8, name);
        const owned_params = owned.dupe(self.gpa, params) catch |err| {
            self.gpa.free(owned_name);
            return err;
        };
        try self.setActionFlow(.{
            .target = .{ .core = owned_name },
            .params = owned_params,
            .interactive = interactive,
        }, args_json);
        try self.advanceActionFlow(null);
    }

    fn startTuiParamFlow(
        self: *Tui,
        action: UiAction,
        split: ?Split,
        params: []const actions.Param,
        args_json: []const u8,
        hints: ?[]const []const u8,
    ) !void {
        try self.setActionFlow(.{
            .target = .{ .tui = .{ .action = action, .split = split } },
            .params = try owned.dupe(self.gpa, params),
            .interactive = args_json.len == 0,
        }, args_json);
        try self.advanceActionFlow(hints);
    }

    /// Replaces the action flow with `new`, and takes ownership of it.
    fn setActionFlow(self: *Tui, new: ActionFlow, args_json: []const u8) !void {
        var flow = new;
        errdefer flow.deinit(self.gpa);
        try parseInitialArgs(self.gpa, &flow, args_json);
        self.dialogs.close(.action_param, 0);
        self.clearActionFlow();
        self.action_flow = flow;
    }

    fn paramOptionJson(arena: std.mem.Allocator, opt: actions.ParamOption) ![]const u8 {
        if (opt.value.text.len > 0) return opt.value.text;
        return std.json.Stringify.valueAlloc(arena, opt.label, .{});
    }

    fn advanceActionFlow(self: *Tui, hints: ?[]const []const u8) !void {
        while (true) {
            const flow = if (self.action_flow) |*f| f else return;
            if (flow.index >= flow.params.len) {
                var scratch_state: std.heap.ArenaAllocator = .init(self.gpa);
                defer scratch_state.deinit();
                const args_json = try flow.serializeArgs(scratch_state.allocator());
                const args_copy = try self.gpa.dupe(u8, args_json);
                defer self.gpa.free(args_copy);
                switch (flow.target) {
                    .core => |name| {
                        const name_copy = try self.gpa.dupe(u8, name);
                        defer self.gpa.free(name_copy);
                        self.clearActionFlow();
                        try self.runCoreAction(name_copy, args_copy);
                    },
                    .tui => |target| {
                        self.clearActionFlow();
                        try self.finishTuiParamAction(target.action, target.split, args_copy);
                    },
                }
                return;
            }
            const param = flow.params[flow.index];
            if (flow.collected.contains(param.name) or (!param.required and !(flow.interactive and param.prompt))) {
                flow.index += 1;
                continue;
            }
            if (param.dynamic) {
                if (!self.canRequest()) {
                    self.clearActionFlow();
                    try self.showToast(.err, busy, .{});
                    return;
                }
                const target_name = switch (flow.target) {
                    .core => |n| n,
                    .tui => {
                        self.clearActionFlow();
                        return;
                    },
                };
                var scratch_state: std.heap.ArenaAllocator = .init(self.gpa);
                defer scratch_state.deinit();
                const partial = try flow.serializeArgs(scratch_state.allocator());
                const agent = try self.gpa.dupe(u8, self.agentOf(self.pane.feed));
                errdefer self.gpa.free(agent);
                const owned_name = try self.gpa.dupe(u8, target_name);
                errdefer self.gpa.free(owned_name);
                const owned_param = try self.gpa.dupe(u8, param.name);
                errdefer self.gpa.free(owned_param);
                const owned_args = try self.gpa.dupe(u8, partial);
                const req_id = self.next_id;
                if (!self.request(.{ .action_options = .{
                    .agent = agent,
                    .name = owned_name,
                    .param = owned_param,
                    .args = .{ .text = owned_args },
                } }, null)) {
                    self.gpa.free(agent);
                    self.gpa.free(owned_name);
                    self.gpa.free(owned_param);
                    self.gpa.free(owned_args);
                    self.clearActionFlow();
                    try self.showToast(.err, busy, .{});
                    return;
                }
                flow.pending_options_id = req_id;
                return;
            }
            if (param.kind == .choice and param.skip_single and !param.custom and param.options.len == 1) {
                var scratch_state: std.heap.ArenaAllocator = .init(self.gpa);
                defer scratch_state.deinit();
                const val = try paramOptionJson(scratch_state.allocator(), param.options[0]);
                try flow.putArg(self.gpa, param.name, val);
                flow.index += 1;
                continue;
            }
            try self.openActionParamDialog(
                param,
                param.options,
                param.selected,
                param.value,
                param.placeholder,
                hints,
            );
            return;
        }
    }

    fn handleActionOptions(self: *Tui, id: protocol.RequestId, result: actions.OptionsResult) !void {
        const flow = if (self.action_flow) |*f| f else return;
        if (flow.pending_options_id != id) return;
        flow.pending_options_id = null;
        if (flow.index >= flow.params.len) {
            self.clearActionFlow();
            return;
        }
        const param = flow.params[flow.index];
        if (param.kind == .choice and param.skip_single and !param.custom and result.options.len == 1) {
            var scratch_state: std.heap.ArenaAllocator = .init(self.gpa);
            defer scratch_state.deinit();
            const val = try paramOptionJson(scratch_state.allocator(), result.options[0]);
            try flow.putArg(self.gpa, param.name, val);
            flow.index += 1;
            try self.advanceActionFlow(null);
            return;
        }
        const init_val = if (result.value.len > 0) result.value else param.value;
        const placeholder = if (result.placeholder.len > 0) result.placeholder else param.placeholder;
        try self.openActionParamDialog(param, result.options, result.selected, init_val, placeholder, null);
    }

    fn openActionParamDialog(
        self: *Tui,
        param: actions.Param,
        options: []const actions.ParamOption,
        selected: []const u32,
        init_value: []const u8,
        placeholder: []const u8,
        hints: ?[]const []const u8,
    ) !void {
        const flow = if (self.action_flow) |*f| f else return;
        const header = if (param.label.len > 0) param.label else param.name;
        var scratch_state: std.heap.ArenaAllocator = .init(self.gpa);
        defer scratch_state.deinit();
        const arena = scratch_state.allocator();

        flow.custom_index = null;
        if (param.kind == .text or (options.len == 0 and param.custom)) {
            try flow.setCurrentOptions(self.gpa, &.{});
            try self.showDialog(.{ .id = 0, .questions = &.{.{
                .header = header,
                .text = .{ .text = param.description },
                .options = &.{.{ .label = "", .input = .{ .value = init_value, .placeholder = placeholder } }},
            }} }, .action_param);
            return;
        }
        try flow.setCurrentOptions(self.gpa, options);
        const extra: usize = @intFromBool(param.custom);
        const items = try arena.alloc(dialog_view.Option, options.len + extra);
        for (options, 0..) |opt, idx| {
            const hint: []const u8 = if (hints) |h| (if (idx < h.len) h[idx] else "") else "";
            items[idx] = .{ .label = opt.label, .detail = opt.detail, .hint = hint };
        }
        if (param.custom) {
            flow.custom_index = @intCast(options.len);
            items[options.len] = .{
                .label = "Custom",
                .input = .{ .value = init_value, .placeholder = placeholder },
            };
        }
        try self.showDialog(.{ .id = 0, .questions = &.{.{
            .header = header,
            .text = .{ .text = param.description },
            .options = items,
            .multiple = param.multiple,
            .selected = selected,
        }} }, .action_param);
    }

    fn handleActionParamAnswer(self: *Tui, reply_answer: dialogs_ui.Answer) !void {
        const flow = if (self.action_flow) |*f| f else {
            self.dialogs.pop();
            return;
        };
        var scratch_state: std.heap.ArenaAllocator = .init(self.gpa);
        defer scratch_state.deinit();
        const arena = scratch_state.allocator();

        const choices: []const dialogs_ui.Choice = switch (reply_answer) {
            .cancel => {
                self.dialogs.pop();
                self.clearActionFlow();
                return;
            },
            .chosen => |chosen| if (chosen.len > 0) try owned.dupe(arena, chosen[0]) else &.{},
        };
        self.dialogs.pop();

        if (flow.index >= flow.params.len) {
            self.clearActionFlow();
            return;
        }
        const param = flow.params[flow.index];
        const is_text = param.kind == .text or (flow.current_options.len == 0 and param.custom);
        if (is_text) {
            const raw = if (choices.len > 0) choices[0].text orelse "" else "";
            const trimmed = std.mem.trim(u8, raw, " \t\r\n");
            if (trimmed.len == 0 and !param.required) {
                if (flow.target == .tui and flow.target.tui.action == .rename_session) {
                    try flow.putArg(self.gpa, param.name, "\"\"");
                }
            } else {
                const enc = try std.json.Stringify.valueAlloc(arena, trimmed, .{});
                try flow.putArg(self.gpa, param.name, enc);
            }
        } else if (param.multiple) {
            var out: std.Io.Writer.Allocating = .init(arena);
            try out.writer.writeByte('[');
            var written: usize = 0;
            for (choices) |ch| {
                const elem_json: ?[]const u8 = if (flow.custom_index != null and ch.index == flow.custom_index)
                    try std.json.Stringify.valueAlloc(arena, ch.text orelse "", .{})
                else if (ch.index < flow.current_options.len)
                    try paramOptionJson(arena, flow.current_options[ch.index])
                else
                    null;
                if (elem_json) |json| {
                    if (written > 0) try out.writer.writeByte(',');
                    try out.writer.writeAll(json);
                    written += 1;
                }
            }
            try out.writer.writeByte(']');
            try flow.putArg(self.gpa, param.name, out.written());
        } else if (choices.len > 0) {
            const ch = choices[0];
            if (flow.custom_index != null and ch.index == flow.custom_index) {
                const enc = try std.json.Stringify.valueAlloc(arena, ch.text orelse "", .{});
                try flow.putArg(self.gpa, param.name, enc);
            } else if (ch.index < flow.current_options.len) {
                const val = try paramOptionJson(arena, flow.current_options[ch.index]);
                try flow.putArg(self.gpa, param.name, val);
            }
        }
        flow.index += 1;
        try self.advanceActionFlow(null);
    }

    fn finishTuiParamAction(self: *Tui, action: UiAction, split: ?Split, args_json: []const u8) !void {
        var arena_state: std.heap.ArenaAllocator = .init(self.gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const json = if (args_json.len == 0) "{}" else args_json;
        switch (action) {
            .pick_model => {
                const Args = struct { model: ?[]const u8 = null };
                const parsed = std.json.parseFromSliceLeaky(
                    Args,
                    arena,
                    json,
                    .{ .ignore_unknown_fields = true },
                ) catch return;
                if (parsed.model) |model| try self.setModel(model);
            },
            .pick_thinking => {
                const Args = struct { level: ?[]const u8 = null };
                const parsed = std.json.parseFromSliceLeaky(
                    Args,
                    arena,
                    json,
                    .{ .ignore_unknown_fields = true },
                ) catch return;
                if (parsed.level) |name| {
                    if (std.meta.stringToEnum(protocol.Level, name)) |level| try self.setThinking(level);
                }
            },
            .pick_surface => {
                const Args = struct { id: ?[]const u8 = null };
                const parsed = std.json.parseFromSliceLeaky(
                    Args,
                    arena,
                    json,
                    .{ .ignore_unknown_fields = true },
                ) catch return;
                if (parsed.id) |id| try self.showSurface(id, split);
            },
            .remove_surface => {
                const Args = struct { id: ?[]const u8 = null };
                const parsed = std.json.parseFromSliceLeaky(
                    Args,
                    arena,
                    json,
                    .{ .ignore_unknown_fields = true },
                ) catch return;
                if (parsed.id) |id| try self.removeSurface(id);
            },
            .rename_session => {
                const Args = struct { title: []const u8 = "" };
                const parsed = std.json.parseFromSliceLeaky(
                    Args,
                    arena,
                    json,
                    .{ .ignore_unknown_fields = true },
                ) catch return;
                if (!self.canRequest()) {
                    try self.showToast(.err, busy, .{});
                    return;
                }
                const title = try self.gpa.dupe(u8, parsed.title);
                errdefer self.gpa.free(title);
                const agent = try self.gpa.dupe(u8, self.agentOf(self.pane.feed));
                if (!self.request(.{ .agent_update = .{ .agent = agent, .title = title } }, null)) {
                    self.gpa.free(agent);
                    self.gpa.free(title);
                    try self.showToast(.err, busy, .{});
                }
            },
            else => {},
        }
    }

    /// Current title of the root agent, or empty when unset.
    pub fn rootTitle(self: *const Tui) []const u8 {
        for (self.agents.items) |agent| {
            if (agent.parent.len == 0) return agent.title;
        }
        return "";
    }

    /// The state of the session, for the session list.
    pub fn liveState(self: *const Tui) session_list.LiveState {
        for (self.dialogs.open.items) |shown| {
            if (shown.source == .core) return .blocked;
        }
        var it = self.turns.iterator();
        while (it.next()) |entry| {
            if (entry.value_ptr.started_ms == null) continue;
            if (self.isHiddenAgent(entry.key_ptr.*)) continue;
            return .running;
        }
        return .idle;
    }

    fn isHiddenAgent(self: *const Tui, id: []const u8) bool {
        for (self.agents.items) |agent| {
            if (std.mem.eql(u8, agent.id, id)) return agent.hidden;
        }
        return false;
    }

    fn hasChildren(self: *const Tui) bool {
        for (self.agents.items) |agent| {
            if (agent.parent.len > 0) return true;
        }
        return false;
    }

    fn showDialog(self: *Tui, dialog: dialog_view.Dialog, source: dialog_view.Source) !void {
        const copy = try dialog.dupe(self.gpa);
        try self.dialogs.show(copy, source);
    }

    /// Opens a new pane (split or tab) on `args.id`, or on the focused pane's
    /// current agent when `id` is omitted.
    fn openPaneAction(self: *Tui, args: []const u8) !void {
        const Args = struct { id: ?[]const u8 = null, split: Split = .vertical };
        var arena_state: std.heap.ArenaAllocator = .init(self.gpa);
        defer arena_state.deinit();
        const json = if (args.len == 0) "{}" else args;
        const parsed = std.json.parseFromSliceLeaky(Args, arena_state.allocator(), json, .{
            .ignore_unknown_fields = true,
        }) catch {
            try self.notify("open_pane takes { id?, split = \"vertical\", \"horizontal\" or \"tab\" }");
            return;
        };
        try self.openPane(parsed.id orelse self.agentOf(self.pane.feed), parsed.split);
    }

    fn openAgentAction(self: *Tui, args: []const u8) !bool {
        const Args = struct { split: Split = .vertical };
        var arena_state: std.heap.ArenaAllocator = .init(self.gpa);
        defer arena_state.deinit();
        const json = if (args.len == 0) "{}" else args;
        const parsed = std.json.parseFromSliceLeaky(Args, arena_state.allocator(), json, .{
            .ignore_unknown_fields = true,
        }) catch {
            try self.notify("open_agent takes { split = \"vertical\", \"horizontal\" or \"tab\" }");
            return true;
        };
        const agent_id = self.focusedAgentId() orelse return false;
        const owned_id = try self.gpa.dupe(u8, agent_id);
        defer self.gpa.free(owned_id);
        const old_pane = self.pane;
        try self.openPane(owned_id, parsed.split);
        if (self.pane != old_pane) {
            old_pane.view.clearFocus();
            _ = self.keymap.popModeNamed("transcript");
            try self.showChrome();
        }
        return true;
    }

    fn focusedAgentId(self: *const Tui) ?[]const u8 {
        const focused = self.pane.view.focus orelse return null;
        const transcript = &self.pane.feed.transcript;
        const items = transcript.items.items;
        if (focused.index >= items.len) return null;
        const parent = self.agentOf(self.pane.feed);
        if (focused.group) return self.groupAgentId(transcript, focused.index, parent);
        return switch (items[focused.index]) {
            .user => |user| if (user.from.len > 0) user.from else null,
            .tool => |tool| self.callAgentId(tool, parent),
            else => null,
        };
    }

    fn groupAgentId(
        self: *const Tui,
        transcript: *const transcripts.Transcript,
        start: usize,
        parent: []const u8,
    ) ?[]const u8 {
        const last = transcript.groupLast(start) orelse return null;
        for (transcript.items.items[start .. last + 1]) |item| {
            if (item == .tool) if (self.callAgentId(item.tool, parent)) |id| return id;
        }
        return null;
    }

    fn callAgentId(self: *const Tui, tool: *const transcripts.ToolResult, parent: []const u8) ?[]const u8 {
        for (self.agents.items) |agent| {
            if (std.mem.eql(u8, agent.call_id, tool.id) and std.mem.eql(u8, agent.parent, parent)) {
                return agent.id;
            }
        }
        if (tool.id.len > 0) {
            for (self.agents.items) |agent| {
                if (!std.mem.eql(u8, agent.parent, parent)) continue;
                if (agent.call_id.len > tool.id.len and
                    std.mem.startsWith(u8, agent.call_id, tool.id) and
                    agent.call_id[tool.id.len] == '/')
                {
                    return agent.id;
                }
            }
        }
        if (std.mem.eql(u8, tool.name, "agent__message") or std.mem.eql(u8, tool.name, "agent.message")) {
            return self.messageRecipientAgentId(tool.call.text);
        }
        return null;
    }

    fn messageRecipientAgentId(self: *const Tui, summary: []const u8) ?[]const u8 {
        const trimmed = std.mem.trimStart(u8, summary, " ");
        if (!std.mem.startsWith(u8, trimmed, "to ")) return null;
        const rest = trimmed["to ".len..];
        const end = std.mem.findAny(u8, rest, ", \t\r\n") orelse rest.len;
        if (end == 0) return null;
        const id = rest[0..end];
        const root = self.rootId();
        if (root.len > 0 and protocol.matchesAgentId(root, id)) return root;
        for (self.agents.items) |agent| {
            if (protocol.matchesAgentId(agent.id, id)) return agent.id;
        }
        return null;
    }

    fn pickAgentAction(self: *Tui, args: []const u8) !bool {
        const Args = struct { id: ?[]const u8 = null };
        var arena_state: std.heap.ArenaAllocator = .init(self.gpa);
        defer arena_state.deinit();
        const json = if (args.len == 0) "{}" else args;
        const parsed = std.json.parseFromSliceLeaky(Args, arena_state.allocator(), json, .{
            .ignore_unknown_fields = true,
        }) catch {
            try self.notify("pick_agent takes { id? }");
            return true;
        };
        if (parsed.id) |id| {
            try self.showAgent(self.pane, id);
            return true;
        }
        if (!self.hasChildren()) return false;
        try self.openAgentPicker();
        return true;
    }

    fn pickSurfaceAction(self: *Tui, args: []const u8) !bool {
        const Args = struct { id: ?[]const u8 = null, split: ?Split = null };
        var arena_state: std.heap.ArenaAllocator = .init(self.gpa);
        defer arena_state.deinit();
        const json = if (args.len == 0) "{}" else args;
        const parsed = std.json.parseFromSliceLeaky(Args, arena_state.allocator(), json, .{
            .ignore_unknown_fields = true,
        }) catch {
            try self.notify("pick_surface takes { id?, split? }");
            return true;
        };
        if (parsed.id) |id| {
            try self.showSurface(id, parsed.split);
            return true;
        }
        if (self.surfaces.items.len == 0) return false;
        try self.openSurfacePicker(.pick_surface, parsed.split);
        return true;
    }

    /// Removes the surface in `args`. Without one, asks about the focused
    /// pane's surface, or which surface to remove when the pane shows none.
    fn removeSurfaceAction(self: *Tui, args: []const u8) !bool {
        const Args = struct { id: ?[]const u8 = null };
        var arena_state: std.heap.ArenaAllocator = .init(self.gpa);
        defer arena_state.deinit();
        const json = if (args.len == 0) "{}" else args;
        const parsed = std.json.parseFromSliceLeaky(Args, arena_state.allocator(), json, .{
            .ignore_unknown_fields = true,
        }) catch {
            try self.notify("remove_surface takes { id? }");
            return true;
        };
        if (parsed.id) |id| {
            try self.removeSurface(id);
            return true;
        }
        if (self.surfaces.items.len == 0) return false;
        if (self.pane.feed.surface) |id| {
            try self.confirmRemoveSurface(id);
        } else {
            try self.openSurfacePicker(.remove_surface, null);
        }
        return true;
    }

    fn removeSurface(self: *Tui, surface_id: []const u8) !void {
        if (self.findSurface(surface_id) == null) {
            try self.notify("Unknown surface");
            return;
        }
        if (!self.canRequest()) {
            try self.showToast(.err, busy, .{});
            return;
        }
        const id = try self.gpa.dupe(u8, surface_id);
        if (!self.request(.{ .surface_remove = id }, null)) {
            self.gpa.free(id);
            try self.showToast(.err, busy, .{});
        }
    }

    fn confirmRemoveSurface(self: *Tui, surface_id: []const u8) !void {
        var arena_state: std.heap.ArenaAllocator = .init(self.gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const title = if (self.findSurface(surface_id)) |surf| surf.title else "";
        const param: actions.Param = .{
            .name = "id",
            .label = try arena.print("Remove {s}?", .{if (title.len > 0) title else surface_id}),
            .kind = .choice,
            .options = &.{
                .{ .label = "Remove", .value = .{ .text = try std.json.Stringify.valueAlloc(arena, surface_id, .{}) } },
            },
        };
        try self.startTuiParamFlow(.remove_surface, null, &.{param}, "", null);
    }

    fn openSurfacePicker(self: *Tui, action: UiAction, split: ?Split) !void {
        var scratch_state: std.heap.ArenaAllocator = .init(self.gpa);
        defer scratch_state.deinit();
        const arena = scratch_state.allocator();

        const Entry = struct {
            surf: *const protocol.Surface,
            order: usize,
        };
        const lessThan = struct {
            fn call(_: void, a: Entry, b: Entry) bool {
                if (a.surf.updated_ms != b.surf.updated_ms) return a.surf.updated_ms > b.surf.updated_ms;
                return a.order > b.order;
            }
        }.call;

        const entries = try arena.alloc(Entry, self.surfaces.items.len);
        for (self.surfaces.items, entries, 0..) |*surf, *dst, order| {
            dst.* = .{ .surf = surf, .order = order };
        }
        std.sort.heap(Entry, entries, {}, lessThan);

        var opts: std.ArrayList(actions.ParamOption) = .empty;
        var hints: std.ArrayList([]const u8) = .empty;
        const tab = self.currentTab();
        for (entries) |entry| {
            const surf = entry.surf;
            const label = if (surf.title.len > 0) surf.title else surf.id;
            const detail = if (surf.title.len > 0 and !std.mem.eql(u8, surf.title, surf.id))
                try arena.print("{s} \u{00b7} v{d}", .{ surf.id, surf.version })
            else
                try arena.print("v{d}", .{surf.version});
            const is_focused = if (self.pane.feed.surface) |sid| std.mem.eql(u8, sid, surf.id) else false;
            const is_open = if (self.workspace.firstPaneOnSurface(surf.id)) |p| tab.layout.contains(p) else false;
            const hint: []const u8 = if (is_focused) "current" else if (is_open) "open" else "";
            const val_json = try std.json.Stringify.valueAlloc(arena, surf.id, .{});
            try opts.append(arena, .{ .label = label, .detail = detail, .value = .{ .text = val_json } });
            try hints.append(arena, hint);
        }

        const param: actions.Param = .{
            .name = "id",
            .label = if (action == .remove_surface) "Remove surface" else "Switch surface",
            .kind = .choice,
            .options = opts.items,
        };
        try self.startTuiParamFlow(action, split, &.{param}, "", hints.items);
    }

    fn shortAgentId(arena: std.mem.Allocator, session_id: []const u8, id: []const u8) ![]const u8 {
        if (session_id.len > 0) {
            if (std.mem.eql(u8, id, session_id)) return "root";
            if (std.mem.startsWith(u8, id, session_id) and
                id.len > session_id.len + 1 and
                id[session_id.len] == '/')
            {
                const suffix = id[session_id.len + 1 ..];
                if (std.mem.eql(u8, suffix, "0")) return "root";
                return arena.print("#{s}", .{suffix});
            }
        }
        return id;
    }

    const max_visible_finished_agents: usize = 5;

    const AgentPickerView = enum { active_and_recent, all_finished, hidden };

    const AgentChoice = union(enum) {
        agent: []const u8,
        view: AgentPickerView,
    };

    fn openAgentPicker(self: *Tui) !void {
        self.agent_picker_split = null;
        try self.openAgentPickerView(.active_and_recent);
    }

    fn openNewTabPicker(self: *Tui) !void {
        if (self.agents.items.len == 0) {
            try self.openPane(self.rootId(), .tab);
            return;
        }
        self.agent_picker_split = .tab;
        try self.openAgentPickerView(.active_and_recent);
    }

    fn openAgentPickerView(self: *Tui, mode: AgentPickerView) !void {
        var scratch_state: std.heap.ArenaAllocator = .init(self.gpa);
        defer scratch_state.deinit();
        const arena = scratch_state.allocator();
        const now_ms = std.Io.Clock.real.now(self.io).toMilliseconds();
        const session_id = self.rootId();
        const current_agent = self.agentOf(self.pane.feed);

        const Entry = struct {
            agent: protocol.Agent,
            tier: u8,
            active_ms: i64,
            order: usize,
        };
        const lessThan = struct {
            fn call(_: void, a: Entry, b: Entry) bool {
                if (a.tier != b.tier) return a.tier < b.tier;
                if (a.active_ms != b.active_ms) return a.active_ms > b.active_ms;
                return a.order > b.order;
            }
        }.call;

        var entries: std.ArrayList(Entry) = try .initCapacity(arena, self.agents.items.len);
        var finished_total: usize = 0;
        var hidden_total: usize = 0;
        for (self.agents.items, 0..) |agent, order| {
            const agent_turn = self.turnOf(agent.id);
            const is_current = std.mem.eql(u8, agent.id, current_agent);
            const is_hidden = agent.hidden and !is_current;
            if (is_hidden) hidden_total += 1;
            if (is_hidden != (mode == .hidden)) continue;
            const is_root = agent.parent.len == 0 or std.mem.eql(u8, agent.id, session_id);
            const tier: u8 = if (self.waitingOn(agent.id) != null)
                0
            else if (agent_turn.started_ms != null)
                1
            else if (self.hasRunningJobs(agent.id))
                2
            else if (agent_turn.failure != null or is_current or is_root)
                3
            else
                4;
            if (tier == 4) finished_total += 1;
            const active_ms: i64 = if (agent_turn.active_ms > 0)
                agent_turn.active_ms
            else
                agent_turn.started_ms orelse 0;
            entries.appendAssumeCapacity(.{ .agent = agent, .tier = tier, .active_ms = active_ms, .order = order });
        }
        std.sort.heap(Entry, entries.items, {}, lessThan);

        var choices: std.ArrayList(AgentChoice) = .empty;
        var items: std.ArrayList(dialog_view.Option) = .empty;
        var finished_shown: usize = 0;
        for (entries.items) |entry| {
            if (mode == .all_finished and entry.tier != 4) continue;
            if (mode == .active_and_recent and entry.tier == 4) {
                if (finished_shown >= max_visible_finished_agents) continue;
                finished_shown += 1;
            }
            const agent = entry.agent;
            try choices.append(arena, .{ .agent = agent.id });
            const short_id = try shortAgentId(arena, session_id, agent.id);
            const is_current = std.mem.eql(u8, agent.id, current_agent);
            const agent_turn = self.turnOf(agent.id);
            const state_badge = if (entry.tier == 0)
                "waiting"
            else if (entry.tier == 1)
                "running"
            else if (entry.tier == 2)
                "jobs"
            else if (agent_turn.failure != null)
                "failed"
            else
                "idle";
            const hint = if (is_current)
                if (std.mem.eql(u8, state_badge, "idle"))
                    "current"
                else
                    try arena.print("{s} \u{00b7} current", .{state_badge})
            else
                state_badge;

            var detail: std.Io.Writer.Allocating = .init(arena);
            try detail.writer.writeAll(short_id);
            if (agent.name.len > 0) try detail.writer.print(" \u{00b7} {s}", .{agent.name});
            if (agent_turn.activity) |activity| {
                try detail.writer.print(" \u{00b7} {s}", .{activity.text});
            } else if (agent_turn.failure) |failure| {
                try detail.writer.print(" \u{00b7} failed: {s}", .{failure});
            }
            if (entry.tier >= 3 and entry.active_ms > 0) {
                var age_buf: [32]u8 = undefined;
                try detail.writer.print(" \u{00b7} {s}", .{formatRelativeAge(&age_buf, now_ms, entry.active_ms)});
            }

            const label = if (agent.title.len > 0)
                agent.title
            else if (agent.name.len > 0)
                agent.name
            else
                short_id;
            try items.append(arena, .{ .label = label, .detail = detail.written(), .hint = hint });
        }
        if (mode == .active_and_recent and finished_total > finished_shown) {
            try choices.append(arena, .{ .view = .all_finished });
            try items.append(arena, .{
                .label = try arena.print("Show all {d} finished agents\u{2026}", .{finished_total}),
                .detail = try arena.print("{d} more quiescent child agents", .{finished_total - finished_shown}),
                .hint = "all",
            });
        }
        if (mode == .active_and_recent and hidden_total > 0) {
            try choices.append(arena, .{ .view = .hidden });
            try items.append(arena, .{
                .label = try arena.print("Show {d} hidden agent{s}\u{2026}", .{
                    hidden_total,
                    if (hidden_total == 1) "" else "s",
                }),
                .hint = "hidden",
            });
        }
        const agent_choices = try owned.dupe(self.gpa, choices.items);
        errdefer owned.deinit(self.gpa, agent_choices);
        const header = switch (mode) {
            .all_finished => "Finished agents",
            .hidden => "Hidden agents",
            .active_and_recent => if (self.agent_picker_split == .tab) "New tab" else "Switch agent",
        };
        self.dialogs.close(.agent_picker, 0);
        try self.showDialog(
            .{ .id = 0, .questions = &.{.{ .header = header, .options = items.items }} },
            .agent_picker,
        );
        self.clearAgentChoices();
        self.agent_choices = agent_choices;
    }

    fn clearSessionChoices(self: *Tui) void {
        if (self.session_choices.len == 0) return;
        session_list.freeEntries(self.gpa, self.session_choices);
        self.session_choices = &.{};
    }

    fn keyForAction(self: *const Tui, action_name: []const u8) ?[]const u8 {
        return self.keymap.keyForAction(action_name);
    }

    fn activeModelLevels(self: *const Tui) []const protocol.Level {
        const session = self.session orelse return &.{};
        const model = self.selectionOf(self.pane.feed).model;
        for (session.models) |choice| {
            if (std.mem.eql(u8, choice.name, model)) return choice.levels;
        }
        return &.{};
    }

    /// Runs the call action `name` on the only running call that offers it,
    /// or opens a picker of the calls when several offer it. Returns false
    /// when no running call offers it.
    fn runCallKey(self: *Tui, name: []const u8) !bool {
        const feed = self.pane.feed;
        var only: ?*const transcripts.ToolResult = null;
        var count: usize = 0;
        for (feed.transcript.runningTools()) |tool| {
            if (!offers(tool, name)) continue;
            only = tool;
            count += 1;
        }
        switch (count) {
            0 => return false,
            1 => try self.runCallAction(feed, name, only.?.id),
            else => try self.openCallPicker(name),
        }
        return true;
    }

    fn runCallAction(self: *Tui, feed: *Feed, name: []const u8, call_id: []const u8) !void {
        try self.runCoreActionFor(feed, name, call_id, "");
    }

    /// Opens a picker with an entry for each running call that offers the
    /// action `name`, and one entry for all of them.
    fn openCallPicker(self: *Tui, name: []const u8) !void {
        self.clearPaletteEntries();
        errdefer self.clearPaletteEntries();
        var scratch_state: std.heap.ArenaAllocator = .init(self.gpa);
        defer scratch_state.deinit();
        const arena = scratch_state.allocator();
        var options: std.ArrayList(dialog_view.Option) = .empty;
        var label: []const u8 = name;
        for (self.pane.feed.transcript.runningTools()) |tool| {
            const action = offeredAction(tool, name) orelse continue;
            label = action.label;
            const text = try arena.print("{s} \u{b7} {s} {s}", .{ label, tool.name, tool.call.text });
            try options.append(arena, .{ .label = text });
            try self.appendPaletteEntry(try self.callEntry(name, tool.id));
        }
        try options.append(arena, .{ .label = try arena.print("{s} \u{b7} all calls", .{label}) });
        try self.appendPaletteEntry(.{ .all_calls = try self.gpa.dupe(u8, name) });
        try self.showDialog(
            .{ .id = 0, .questions = &.{.{ .header = label, .options = options.items }} },
            .command_palette,
        );
    }

    fn callEntry(self: *Tui, name: []const u8, call_id: []const u8) !PaletteEntry {
        const owned_name = try self.gpa.dupe(u8, name);
        errdefer self.gpa.free(owned_name);
        return .{ .call = .{ .name = owned_name, .call_id = try self.gpa.dupe(u8, call_id) } };
    }

    fn appendPaletteEntry(self: *Tui, entry: PaletteEntry) !void {
        self.palette_entries.append(self.gpa, entry) catch |err| {
            entry.deinit(self.gpa);
            return err;
        };
    }

    fn runCoreAction(self: *Tui, name: []const u8, args_json: []const u8) !void {
        if (std.mem.eql(u8, name, actions.recall.name)) _ = self.pane.feed.transcript.blurPartInput();
        return self.runCoreActionForAgent(self.partActionAgent(self.pane.feed), name, "", args_json);
    }

    fn switchSurfaceTab(
        self: *Tui,
        pane: *Pane,
        index: usize,
        container: folding.Key,
        child: folding.Key,
    ) bool {
        const switched = pane.feed.transcript.selectTab(index, container, child) orelse return false;
        if (pane.feed.transcript.document) {
            const current = pane.view.documentScroll();
            pane.feed.transcript.saveTabScroll(switched.prev_tab, current);
            pane.view.setDocumentScroll(pane.feed.transcript.tabScroll(switched.next_tab));
        }
        self.dirty = true;
        return true;
    }

    fn handleSurfaceTabKey(self: *Tui, key: vaxis.Key) bool {
        const primary = self.pane.feed.transcript.primaryTabsSection() orelse return false;
        const tabs = primary.section.tabs;
        if (tabs.len == 0) return false;
        var active_idx: usize = 0;
        for (tabs, 0..) |tab, i| {
            if (tab.active) {
                active_idx = i;
                break;
            }
        }
        const next_idx: usize = if (key.matches('[', .{}))
            (active_idx + tabs.len - 1) % tabs.len
        else if (key.matches(']', .{}))
            (active_idx + 1) % tabs.len
        else if (!key.mods.ctrl and !key.mods.alt and !key.mods.super and !key.mods.shift and
            key.codepoint >= '1' and key.codepoint <= '9')
        blk: {
            const target: usize = @intCast(key.codepoint - '1');
            if (target >= tabs.len) return false;
            break :blk target;
        } else return false;
        _ = self.switchSurfaceTab(self.pane, primary.index, primary.section.key, tabs[next_idx].key);
        return true;
    }

    const EditTarget = struct { editor: *editors.Editor, width: u16 };

    /// The editor that editing actions change: the focused text field, or else
    /// the prompt.
    fn editTarget(self: *Tui) EditTarget {
        const transcript = &self.pane.feed.transcript;
        if (transcript.hasFocusedPartInput()) if (transcript.part_input) |*input| {
            transcript.clearPartInputFeedback();
            transcript.bumpItemRevision(input.index);
            self.dirty = true;
            return .{ .editor = &input.editor, .width = if (input.wrap_width > 0) input.wrap_width else 80 };
        };
        return .{ .editor = &self.pane.editor, .width = self.focusedPaneWidth() };
    }

    /// Applies `key` to the focused text field. Active modes do not apply.
    fn handlePartInputKey(self: *Tui, key: vaxis.Key) !KeyResult {
        const had_pending = self.keymap.pending_keys_len > 0;
        if (key.matches(vaxis.Key.escape, .{})) {
            if (had_pending) {
                self.cancelPendingKeys();
            } else if (self.keymap.hints_visible) {
                self.keymap.hints_visible = false;
            } else if (self.pane.feed.transcript.blurPartInput()) self.dirty = true;
            return .handled;
        }
        if (!had_pending) self.keymap.hints_visible = false;
        switch (try self.matchInScope(key, null, false)) {
            .prefix => |step| {
                self.keymap.pushPending(step);
                try self.armKeyHints();
            },
            .blocked => {},
            .done => |result| return result,
            .none => if (had_pending) {
                if (key.matches('?', .{})) self.keymap.toggleHints() else self.cancelPendingKeys();
            } else {
                const target = self.editTarget();
                _ = try target.editor.handleUnboundKey(key, target.width);
            },
        }
        return .handled;
    }

    fn submitPartInput(self: *Tui, pane: *Pane) !void {
        const pi = &(pane.feed.transcript.part_input orelse return);
        const spec = pane.feed.transcript.findPartInputSpec(pi.index, pi.key) orelse {
            _ = pane.feed.transcript.blurPartInput();
            self.dirty = true;
            return;
        };
        const owned_name = try self.gpa.dupe(u8, spec.action);
        defer self.gpa.free(owned_name);
        const owned_args = try buildPartInputArgsJson(self.gpa, spec, pi.editor.text.items);
        defer self.gpa.free(owned_args);
        const target_agent = self.partActionAgent(pane.feed);
        pane.feed.transcript.triggerPartInputFeedback(pi.index, pi.key);
        pane.feed.transcript.clearPartInputDraft();
        self.dirty = true;
        try self.runCoreActionForAgent(target_agent, owned_name, "", owned_args);
    }

    fn buildPartInputArgsJson(
        gpa: std.mem.Allocator,
        spec: content.PartInput,
        text: []const u8,
    ) ![]u8 {
        const field = spec.field orelse "text";
        var arena_state: std.heap.ArenaAllocator = .init(gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();

        var out: std.Io.Writer.Allocating = .init(gpa);
        errdefer out.deinit();
        var json: std.json.Stringify = .{ .writer = &out.writer };
        try json.beginObject();
        if (spec.args.text.len > 0) {
            if (std.json.parseFromSlice(std.json.Value, arena, spec.args.text, .{})) |parsed| {
                if (parsed.value == .object) {
                    var iter = parsed.value.object.iterator();
                    while (iter.next()) |entry| {
                        if (std.mem.eql(u8, entry.key_ptr.*, field)) continue;
                        try json.objectField(entry.key_ptr.*);
                        try json.write(entry.value_ptr.*);
                    }
                }
            } else |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => {},
            }
        }
        try json.objectField(field);
        try json.write(text);
        try json.endObject();
        return out.toOwnedSlice();
    }

    fn partActionAgent(self: *const Tui, feed: *const Feed) []const u8 {
        if (feed.surface) |sid| {
            return if (self.findSurface(sid)) |surf| surf.agent else self.rootId();
        }
        return self.agentOf(feed);
    }

    fn runCoreActionFor(
        self: *Tui,
        feed: *Feed,
        name: []const u8,
        call_id: []const u8,
        args_json: []const u8,
    ) !void {
        return self.runCoreActionForAgent(self.agentOf(feed), name, call_id, args_json);
    }

    fn runCoreActionForAgent(
        self: *Tui,
        target_agent: []const u8,
        name: []const u8,
        call_id: []const u8,
        args_json: []const u8,
    ) !void {
        const sent = send: {
            if (!self.canRequest()) break :send false;
            const agent = try self.gpa.dupe(u8, target_agent);
            errdefer self.gpa.free(agent);
            const owned_name = try self.gpa.dupe(u8, name);
            errdefer self.gpa.free(owned_name);
            const owned_call = try self.gpa.dupe(u8, call_id);
            errdefer self.gpa.free(owned_call);
            const owned_args = try self.gpa.dupe(u8, args_json);
            if (self.request(.{ .action_run = .{
                .agent = agent,
                .name = owned_name,
                .call_id = owned_call,
                .args = .{ .text = owned_args },
            } }, null)) {
                break :send true;
            }
            self.gpa.free(agent);
            self.gpa.free(owned_name);
            self.gpa.free(owned_call);
            self.gpa.free(owned_args);
            break :send false;
        };
        if (!sent) {
            try run_action_tw.check(.notify_busy);
            try self.showToast(.err, busy, .{});
        }
    }

    fn hintContext(self: *const Tui) Keymap.HintContext {
        var model_count: usize = 0;
        if (self.session) |session| {
            for (session.models) |choice| {
                if (choice.kind == .chat) model_count += 1;
            }
        }
        const level_count = self.activeModelLevels().len;
        return .{
            .modes = !self.pane.feed.transcript.hasFocusedPartInput(),
            .has_models = model_count > 0,
            .multi_models = model_count >= 2,
            .has_levels = level_count > 0,
            .multi_levels = level_count >= 2,
            .has_agents = self.hasChildren(),
            .has_surfaces = self.surfaces.items.len > 0,
            .multi_panes = self.workspace.panes.items.len > 1,
            .split_tab = self.currentTab().layout.count() > 1,
            .multi_tabs = self.workspace.tabs.items.len > 1,
            .restart_pending = self.canCancelRestart(),
            .available = self.paneActions(),
        };
    }

    /// Opens the command palette listing user-facing TUI, core, tool and extension actions,
    /// sorted alphabetically by label.
    fn openCommandPalette(self: *Tui) !void {
        self.clearPaletteEntries();
        errdefer self.clearPaletteEntries();

        var scratch_state: std.heap.ArenaAllocator = .init(self.gpa);
        defer scratch_state.deinit();
        const arena = scratch_state.allocator();
        const Row = struct {
            option: dialog_view.Option,
            entry: PaletteEntry,
        };
        const lessThan = struct {
            fn call(_: void, a: Row, b: Row) bool {
                return switch (std.ascii.orderIgnoreCase(a.option.label, b.option.label)) {
                    .lt => true,
                    .gt => false,
                    .eq => std.mem.order(u8, a.option.label, b.option.label) == .lt,
                };
            }
        }.call;
        var rows: std.ArrayList(Row) = .empty;
        errdefer for (rows.items) |row| row.entry.deinit(self.gpa);
        const ctx = self.hintContext();

        for (tui_actions) |spec| {
            if (spec.label.len == 0) continue;
            if (!ctx.applies(spec.when)) continue;
            var name_buf: [64]u8 = undefined;
            const full_name = std.mem.print(
                &name_buf,
                "{s}.{s}",
                .{ tui_options.name, spec.name() },
            ) catch spec.name();
            try rows.append(arena, .{
                .option = .{
                    .label = spec.label,
                    .detail = spec.description,
                    .hint = self.keyForAction(full_name) orelse "",
                },
                .entry = .{ .tui = spec.name() },
            });
        }

        const running = self.pane.feed.transcript.runningTools();
        for (running) |tool| {
            if (tool.state != .running) continue;
            for (tool.actions) |action| {
                var offering: usize = 0;
                for (running) |other| offering += @intFromBool(offers(other, action.name));
                const entry = try self.callEntry(action.name, tool.id);
                rows.append(arena, .{
                    .option = .{
                        .label = try arena.print("{s} \u{b7} {s} {s}", .{ action.label, tool.name, tool.call.text }),
                        .hint = if (offering == 1) self.keyForAction(action.name) orelse "" else "",
                    },
                    .entry = entry,
                }) catch |err| {
                    entry.deinit(self.gpa);
                    return err;
                };
            }
        }

        if (self.pane.feed.available) |message| {
            for (message.actions) |action| {
                if (action.hidden) continue;
                const entry: PaletteEntry = .{ .core = try self.gpa.dupe(u8, action.name) };
                rows.append(arena, .{
                    .option = .{
                        .label = action.label,
                        .detail = action.description,
                        .hint = self.keyForAction(action.name) orelse "",
                    },
                    .entry = entry,
                }) catch |err| {
                    entry.deinit(self.gpa);
                    return err;
                };
            }
        }

        for (self.surfaces.items) |surf| {
            const heading = if (surf.title.len > 0) surf.title else surf.id;
            const entry: PaletteEntry = .{ .surface = try self.gpa.dupe(u8, surf.id) };
            rows.append(arena, .{
                .option = .{
                    .label = try arena.print("Surface \u{b7} {s}", .{heading}),
                    .detail = if (surf.title.len > 0 and !std.mem.eql(u8, surf.title, surf.id)) surf.id else "",
                    .hint = try arena.print("v{d}", .{surf.version}),
                },
                .entry = entry,
            }) catch |err| {
                entry.deinit(self.gpa);
                return err;
            };
        }

        std.sort.insertion(Row, rows.items, {}, lessThan);

        const items = try arena.alloc(dialog_view.Option, rows.items.len);
        try self.palette_entries.ensureTotalCapacityPrecise(self.gpa, rows.items.len);
        for (rows.items, items) |row, *dst| {
            dst.* = row.option;
            self.palette_entries.appendAssumeCapacity(row.entry);
        }
        rows.clearRetainingCapacity();

        try self.showDialog(
            .{ .id = 0, .questions = &.{.{ .placeholder = "Search commands\u{2026}", .options = items }} },
            .command_palette,
        );
    }

    fn openRenameInput(self: *Tui, args: []const u8) !void {
        if (self.session == null) return;
        const root = self.pane.feed.agent.len == 0;
        const title = if (self.agentInfo(self.pane.feed)) |agent| agent.title else "";
        const param: actions.Param = .{
            .name = "title",
            .label = if (root) "Session title" else "Agent title",
            .kind = .text,
            .required = false,
            .prompt = true,
            .value = title,
            .placeholder = "Leave empty to clear",
        };
        try self.startTuiParamFlow(.rename_session, null, &.{param}, args, null);
    }

    fn openSessionInfo(self: *Tui, details: protocol.AgentDetails, usage: ?protocol.UsageReport) !void {
        var scratch: std.heap.ArenaAllocator = .init(self.gpa);
        defer scratch.deinit();
        const arena = scratch.allocator();
        var fields: std.ArrayList(Info.Field) = .empty;

        try fields.append(arena, .{
            .label = "Session:",
            .value = details.session_id,
            .copy = .{ .name = "session ID", .value = details.session_id },
        });
        if (details.agent_id.len > 0 and !std.mem.eql(u8, details.agent_id, details.session_id)) {
            try fields.append(arena, .{
                .label = "Agent:",
                .value = if (details.agent_name.len > 0)
                    try arena.print("{s} ({s})", .{ details.agent_id, details.agent_name })
                else
                    details.agent_id,
                .copy = .{ .name = "agent ID", .value = details.agent_id },
            });
        }
        if (details.title.len > 0) try fields.append(arena, .{ .label = "Title:", .value = details.title });
        if (details.cwd.len > 0) try fields.append(arena, .{
            .label = "Directory:",
            .value = details.cwd,
            .copy = .{ .name = "directory", .value = details.cwd },
        });
        if (details.journal_path.len > 0) {
            var size_buf: [32]u8 = undefined;
            try fields.append(arena, .{
                .label = "Journal:",
                .value = if (details.journal_bytes) |bytes|
                    try arena.print("{s} ({s})", .{ details.journal_path, formatBytes(&size_buf, bytes) })
                else
                    details.journal_path,
                .copy = .{ .name = "journal path", .value = details.journal_path },
            });
        } else {
            try fields.append(arena, .{ .label = "Journal:", .value = "unrecorded" });
        }
        if (details.socket_path.len > 0) try fields.append(arena, .{
            .label = "Socket:",
            .value = details.socket_path,
            .copy = .{ .name = "socket path", .value = details.socket_path },
        });
        try fields.append(arena, .{ .label = "Core:", .value = try arena.print("pid {d} · {d} UI{s}", .{
            details.pid,
            details.clients,
            if (details.clients == 1) "" else "s",
        }) });
        if (details.model.len > 0) try fields.append(arena, .{
            .label = "Model:",
            .value = if (details.level) |level|
                try arena.print("{s} · {t}", .{ details.model, level })
            else
                details.model,
        });
        if (usage) |report| try appendUsageFields(arena, &fields, report);
        if (details.cache) |cache| try appendCacheWarmingField(arena, &fields, cache.warming);
        try fields.append(arena, .{ .label = "Messages:", .value = try arena.print(
            "{d} prompts · {d} replies · {d} tool calls · {d} compactions",
            .{ details.user_messages, details.assistant_messages, details.tool_calls, details.compactions },
        ) });
        try fields.append(arena, .{ .label = "Activity:", .value = try arena.print(
            "{d} agents ({d} active) · {d} jobs ({d} running)",
            .{ details.agents, details.active_agents, details.total_jobs, details.running_jobs },
        ) });

        var tables: std.ArrayList(Info.Table) = .empty;
        if (usage) |report| {
            if (report.session.map.count() > 1) try tables.append(arena, try modelTable(arena, report));
        }
        try self.info.show("Session info", fields.items, tables.items);
    }

    fn appendUsageFields(
        arena: std.mem.Allocator,
        fields: *std.ArrayList(Info.Field),
        report: protocol.UsageReport,
    ) !void {
        if (report.context_window > 0) {
            const pct = @as(f64, @floatFromInt(report.context_tokens)) * 100.0 /
                @as(f64, @floatFromInt(report.context_window));
            try fields.append(arena, .{ .label = "Context:", .value = try arena.print("{d} / {d} ({d:.1}%)", .{
                report.context_tokens,
                report.context_window,
                pct,
            }) });
        }
        const total = meter.totalOf(report.session);
        try fields.append(arena, .{ .label = "Tokens:", .value = try arena.print(
            "in {d} · out {d} · cache r {d} / w {d}",
            .{ total.input, total.output, total.cache_read, total.cache_write },
        ) });
        if (total.cacheHit()) |hit| {
            try fields.append(arena, .{ .label = "Cache hit:", .value = try arena.print("{d:.1}%", .{hit * 100}) });
        }
        if (report.cost.usd > 0) try fields.append(arena, .{ .label = "Cost:", .value = try arena.print(
            "${d:.4}{s}",
            .{ report.cost.usd, if (report.cost.unpriced > 0) "+" else "" },
        ) });
    }

    fn appendCacheWarmingField(
        arena: std.mem.Allocator,
        fields: *std.ArrayList(Info.Field),
        warming: protocol.CacheWarmingInfo,
    ) !void {
        var out: std.ArrayList(u8) = .empty;
        switch (warming.state) {
            .waiting => {
                try out.appendSlice(arena, "waiting");
                if (warming.next_in_s != null or warming.interval_s != null) {
                    try out.appendSlice(arena, " (");
                    if (warming.next_in_s) |rem| {
                        try out.appendSlice(arena, "next in ");
                        try appendWarmDuration(arena, &out, rem);
                    }
                    if (warming.interval_s) |iv| {
                        if (warming.next_in_s != null) try out.appendSlice(arena, " · ");
                        try out.appendSlice(arena, "every ");
                        try appendWarmDuration(arena, &out, iv);
                    }
                    try out.append(arena, ')');
                }
            },
            .pinging => try out.appendSlice(arena, "pinging"),
            .stopped => {
                try out.appendSlice(arena, "stopped");
                if (warming.reason) |why| try out.print(arena, " ({s})", .{warmReasonLabel(why)});
            },
            .unavailable => {
                try out.appendSlice(arena, "off");
                if (warming.reason) |why| try out.print(arena, " ({s})", .{warmReasonLabel(why)});
            },
            .idle => {
                try out.appendSlice(arena, "idle");
                if (warming.interval_s) |iv| {
                    try out.appendSlice(arena, " (every ");
                    try appendWarmDuration(arena, &out, iv);
                    try out.append(arena, ')');
                }
            },
        }
        if (warming.pings > 0) {
            const unit = if (warming.pings == 1) "ping" else "pings";
            if (warming.cost_usd > 0) {
                try out.print(arena, " · {d} {s} (${d:.4})", .{ warming.pings, unit, warming.cost_usd });
            } else {
                try out.print(arena, " · {d} {s}", .{ warming.pings, unit });
            }
        }
        try fields.append(arena, .{ .label = "Cache warming:", .value = out.items });
    }

    fn warmReasonLabel(reason: protocol.CacheWarmingInfo.Reason) []const u8 {
        return switch (reason) {
            .break_even => "break-even",
            .max_idle => "max idle",
            .cache_miss => "cache miss",
            .failed => "failed",
            .no_cost => "unpriced",
            .no_discount => "no cache discount",
            .small_prefix => "prefix < 4k",
            .threads => "threads",
            .disabled => "disabled",
        };
    }

    fn appendWarmDuration(arena: std.mem.Allocator, out: *std.ArrayList(u8), seconds: u32) !void {
        const mins = seconds / 60;
        const secs = seconds % 60;
        if (mins == 0) {
            try out.print(arena, "{d}s", .{secs});
        } else if (secs == 0) {
            try out.print(arena, "{d}m", .{mins});
        } else {
            try out.print(arena, "{d}m {d}s", .{ mins, secs });
        }
    }

    fn modelTable(arena: std.mem.Allocator, report: protocol.UsageReport) !Info.Table {
        var rows: std.ArrayList([]const []const u8) = .empty;
        try rows.append(arena, &.{ "Model", "In", "Out", "Cache", "Hit", "Cost" });
        var entries = report.session.map.iterator();
        while (entries.next()) |entry| {
            const used = entry.value_ptr.*;
            try rows.append(arena, try arena.dupe([]const u8, &.{
                entry.key_ptr.*,
                try arena.print("{d}", .{used.input}),
                try arena.print("{d}", .{used.output}),
                try arena.print("{d}", .{used.cache_read}),
                if (used.cacheHit()) |hit| try arena.print("{d:.1}%", .{hit * 100}) else "\u{2014}",
                if (report.costs.map.get(entry.key_ptr.*)) |usd| try arena.print("${d:.4}", .{usd}) else "\u{2014}",
            }));
        }
        return .{ .title = "By model", .rows = rows.items };
    }

    fn copyText(self: *Tui, text: []const u8, name: []const u8) !void {
        if (self.opened) try self.vx.copyToSystemClipboard(self.tty.writer(), .{ .text = text }, null);
        try self.showToast(.info, "Copied {s}", .{name});
    }

    /// Shows a short message as a pill over the focused transcript. A warning
    /// or an error shows longer than info. A later toast replaces it. A
    /// message longer than the buffer does not show.
    fn showToast(self: *Tui, kind: protocol.Notice.Kind, comptime fmt: []const u8, args: anytype) !void {
        var buffer: [toast_buffer_len]u8 = undefined;
        const text = std.mem.print(&buffer, fmt, args) catch |err| switch (err) {
            error.NoSpaceLeft => return,
        };
        @memcpy(self.toast_buffer[0..text.len], text);
        self.toast = .{ .kind = kind, .text = self.toast_buffer[0..text.len], .fade = &self.toast_fade };
        self.toast_fade.userdata = self;
        self.dirty = true;
        var ctx: vxfw.EventContext = .{ .io = self.io, .alloc = self.gpa, .cmds = .empty };
        defer ctx.cmds.deinit(self.gpa);
        try self.toast_fade.show(&ctx);
        try self.armTicks(&ctx);
        const wait_ms = switch (kind) {
            .info => toast_info_ms,
            .warning, .err => toast_problem_ms,
        };
        self.toast_due = std.Io.Timestamp.now(self.io, .awake).addDuration(.fromMilliseconds(wait_ms));
        try self.armTimer(wait_ms, onToastTick);
    }

    fn formatBytes(buf: *[32]u8, bytes: u64) []const u8 {
        if (bytes < 1024) return std.mem.print(buf, "{d} B", .{bytes}) catch "";
        if (bytes < 1024 * 1024) {
            return std.mem.print(buf, "{d:.1} KiB", .{@as(f64, @floatFromInt(bytes)) / 1024.0}) catch "";
        }
        return std.mem.print(buf, "{d:.1} MiB", .{@as(f64, @floatFromInt(bytes)) / (1024.0 * 1024.0)}) catch "";
    }

    /// Opens a picker for the active model's supported thinking levels, or sets
    /// the level directly when `args` supplies `{ level = "..." }`.
    fn pickThinking(self: *Tui, args: []const u8) !void {
        if (self.session == null) return;
        const current = self.selectionOf(self.pane.feed).level;
        const levels = self.activeModelLevels();
        if (levels.len == 0) return;
        var scratch_state: std.heap.ArenaAllocator = .init(self.gpa);
        defer scratch_state.deinit();
        const arena = scratch_state.allocator();
        const opts = try arena.alloc(actions.ParamOption, levels.len);
        const hints = try arena.alloc([]const u8, levels.len);
        var selected: u32 = 0;
        for (levels, opts, hints, 0..) |level, *opt, *hint, index| {
            const is_current = current == level;
            opt.* = .{ .label = @tagName(level) };
            hint.* = if (is_current) "current" else "";
            if (is_current) selected = @intCast(index);
        }
        const param: actions.Param = .{
            .name = "level",
            .label = "Thinking level",
            .kind = .choice,
            .options = opts,
            .selected = &.{selected},
        };
        try self.startTuiParamFlow(.pick_thinking, null, &.{param}, args, hints);
    }

    fn openSessions(self: *Tui, all: bool) !void {
        const provider = self.sessions orelse return self.notify("Sessions are not available");
        const current_cwd = if (self.session) |session| session.cwd else "";
        const list = provider.list(provider.ctx, self.gpa, all, current_cwd) catch |err| {
            return self.notifyFmt("Cannot list sessions: {t}", .{err});
        };
        self.openSessionPicker(list, all) catch |err| {
            session_list.freeEntries(self.gpa, list);
            return err;
        };
    }

    fn openSessionPicker(self: *Tui, list: []const session_list.Entry, all: bool) !void {
        const now_ms = std.Io.Clock.real.now(self.io).toMilliseconds();
        const current_id = if (self.session) |session| session.id else "";
        var scratch_state: std.heap.ArenaAllocator = .init(self.gpa);
        defer scratch_state.deinit();
        const arena = scratch_state.allocator();
        const title = if (all) "Sessions (all · alt+a: cwd)" else "Sessions (cwd · alt+a: all)";
        const items = try arena.alloc(dialog_view.Option, list.len);
        for (list, items) |entry, *item| {
            const text = if (entry.title.len > 0)
                entry.title
            else if (entry.preview.len > 0)
                entry.preview
            else
                entry.id;
            const is_current = entry.id.len > 0 and std.mem.eql(u8, entry.id, current_id);
            const hint = if (is_current)
                "current"
            else if (entry.live) |state|
                state.label()
            else
                "";
            item.* = .{
                .label = text,
                .detail = try formatSessionDetail(arena, entry, now_ms, all, current_id),
                .hint = hint,
            };
        }
        self.sessions_all = all;
        self.dialogs.close(.session_picker, 0);
        try self.showDialog(
            .{ .id = 0, .questions = &.{.{ .header = title, .options = items }} },
            .session_picker,
        );
        self.clearSessionChoices();
        self.session_choices = list;
    }

    fn formatSessionDetail(
        gpa: std.mem.Allocator,
        entry: session_list.Entry,
        now_ms: i64,
        show_dir: bool,
        current_id: []const u8,
    ) ![]u8 {
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(gpa);
        var age_buf: [32]u8 = undefined;
        try out.appendSlice(gpa, formatRelativeAge(&age_buf, now_ms, entry.mtime_ms));
        if (show_dir and entry.cwd.len > 0) {
            const base = std.Io.Dir.path.basename(entry.cwd);
            try out.print(gpa, " · {s}", .{if (base.len > 0) base else entry.cwd});
        }
        if (entry.live) |state| {
            try out.print(gpa, " · {s}", .{state.label()});
        } else if (entry.olderCore()) {
            try out.appendSlice(gpa, " · held by an older core");
        }
        if (entry.id.len > 0 and std.mem.eql(u8, entry.id, current_id)) {
            try out.appendSlice(gpa, " · current");
        }
        return out.toOwnedSlice(gpa);
    }

    fn formatRelativeAge(buf: []u8, now_ms: i64, mtime_ms: i64) []const u8 {
        const diff_ms = now_ms -| mtime_ms;
        if (diff_ms < 60_000) return "just now";
        if (diff_ms < 3_600_000) return std.mem.print(buf, "{d}m ago", .{@divTrunc(diff_ms, 60_000)}) catch "now";
        if (diff_ms < 86_400_000) return std.mem.print(buf, "{d}h ago", .{@divTrunc(diff_ms, 3_600_000)}) catch "now";
        return std.mem.print(buf, "{d}d ago", .{@divTrunc(diff_ms, 86_400_000)}) catch "now";
    }

    /// Opens a picker of the models of the session, or sets the model directly
    /// when `args` supplies `{ model = "..." }`.
    fn pickModel(self: *Tui, args: []const u8) !void {
        const session = self.session orelse return;
        var chat_count: usize = 0;
        for (session.models) |choice| {
            if (choice.kind == .chat) chat_count += 1;
        }
        if (chat_count == 0) return;
        var scratch_state: std.heap.ArenaAllocator = .init(self.gpa);
        defer scratch_state.deinit();
        const arena = scratch_state.allocator();
        const opts = try arena.alloc(actions.ParamOption, chat_count);
        const hints = try arena.alloc([]const u8, chat_count);
        const current = self.selectionOf(self.pane.feed).model;
        var selected: u32 = 0;
        var out_index: usize = 0;
        for (session.models) |choice| {
            if (choice.kind != .chat) continue;
            const is_current = std.mem.eql(u8, choice.name, current);
            opts[out_index] = .{ .label = choice.name };
            hints[out_index] = if (is_current) "current" else "";
            if (is_current) selected = @intCast(out_index);
            out_index += 1;
        }
        const param: actions.Param = .{
            .name = "model",
            .label = "Model",
            .kind = .choice,
            .options = opts,
            .selected = &.{selected},
        };
        try self.startTuiParamFlow(.pick_model, null, &.{param}, args, hints);
    }

    fn tryRequest(self: *Tui, method: protocol.Request.Method) !void {
        if (!self.canRequest() or !self.request(method, null)) {
            (protocol.Request{ .id = 0, .method = method }).deinit(self.gpa);
            try self.showToast(.err, busy, .{});
        }
    }

    /// Cycles to the next model, wrapping from last to first.
    fn cycleModel(self: *Tui) !void {
        const session = self.session orelse return;
        const current = self.selectionOf(self.pane.feed).model;
        var first: ?[]const u8 = null;
        var next_name: ?[]const u8 = null;
        var seen_current = false;
        var chat_count: usize = 0;
        for (session.models) |choice| {
            if (choice.kind != .chat) continue;
            chat_count += 1;
            if (first == null) first = choice.name;
            if (seen_current and next_name == null) next_name = choice.name;
            if (std.mem.eql(u8, choice.name, current)) seen_current = true;
        }
        if (chat_count < 2) return;
        if (next_name orelse first) |target| try self.setModel(target);
    }

    /// Selects the model named `name` for the focused pane's agent.
    fn setModel(self: *Tui, name: []const u8) !void {
        if (self.session == null) return;
        const agent = try self.gpa.dupe(u8, self.agentOf(self.pane.feed));
        const model = self.gpa.dupe(u8, name) catch |err| {
            self.gpa.free(agent);
            return err;
        };
        if (self.canRequest() and self.request(.{ .agent_update = .{ .agent = agent, .model = model } }, null)) return;
        self.gpa.free(agent);
        self.gpa.free(model);
        try self.showToast(.err, busy, .{});
    }

    /// Selects `level` for the focused pane's agent.
    fn setThinking(self: *Tui, level: protocol.Level) !void {
        if (self.session == null) return;
        const agent = try self.gpa.dupe(u8, self.agentOf(self.pane.feed));
        if (self.canRequest() and self.request(.{ .agent_update = .{ .agent = agent, .level = level } }, null)) return;
        self.gpa.free(agent);
        try self.showToast(.err, busy, .{});
    }

    /// Cycles to the next supported thinking level, wrapping to the first.
    fn cycleLevel(self: *Tui) !void {
        if (self.session == null) return;
        const current = self.selectionOf(self.pane.feed).level orelse return;
        const levels = self.activeModelLevels();
        if (levels.len < 2) return;
        const at = std.mem.findScalar(protocol.Level, levels, current) orelse levels.len - 1;
        try self.setThinking(levels[(at + 1) % levels.len]);
    }

    fn setView(self: *Tui, args: []const u8) !void {
        const Args = struct { thinking: ?[]const u8 = null, tools: ?[]const u8 = null };
        var arena_state: std.heap.ArenaAllocator = .init(self.gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const view = std.json.parseFromSliceLeaky(Args, arena, if (args.len == 0) "{}" else args, .{
            .ignore_unknown_fields = true,
        }) catch return self.note(self.pane.feed, .err, "set_view takes { thinking?, tools? }");
        if (view.thinking) |name| {
            if (std.meta.stringToEnum(transcripts.ThinkingDisplay, name)) |thinking| {
                self.pane.feed.transcript.setThinking(thinking);
            } else try self.note(self.pane.feed, .err, try arena.print("Unknown thinking display \"{s}\"", .{name}));
        }
        if (view.tools) |name| {
            if (std.meta.stringToEnum(transcripts.ToolsDisplay, name)) |tools| {
                self.pane.feed.transcript.setTools(tools);
            } else try self.note(self.pane.feed, .err, try arena.print("Unknown tools display \"{s}\"", .{name}));
        }
    }

    fn openEditor(self: *Tui, args: []const u8) !void {
        const Args = struct { path: ?[]const u8 = null };
        var arena_state: std.heap.ArenaAllocator = .init(self.gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const parsed = std.json.parseFromSliceLeaky(Args, arena, if (args.len == 0) "{}" else args, .{
            .ignore_unknown_fields = true,
        }) catch return self.note(self.pane.feed, .err, "open_editor takes { path? }");

        const editor_cmd = self.editorCommand() orelse
            return self.note(self.pane.feed, .err, "Set VISUAL or EDITOR to open an external editor");

        if (parsed.path) |raw| {
            if (raw.len == 0) return self.note(self.pane.feed, .err, "open_editor: path must not be empty");
            const target = try self.resolveEditorPath(arena, raw);
            _ = try self.runExternalEditor(arena, editor_cmd, target);
            return;
        }

        if (!self.pane.feed.transcript.hasFocusedPartInput() and !try self.focusPrompt()) return;
        const temp_path = self.writePromptTempFile(arena) catch |err| {
            return self.note(self.pane.feed, .err, try arena.print("Could not create temporary file: {t}", .{err}));
        };
        defer std.Io.Dir.cwd().deleteFile(self.io, temp_path) catch {};

        const ok = try self.runExternalEditor(arena, editor_cmd, temp_path);
        if (!ok) return;

        const edited = std.Io.Dir.cwd().readFileAlloc(
            self.io,
            temp_path,
            arena,
            .limited(max_editor_bytes),
        ) catch |err| {
            return self.note(self.pane.feed, .err, try arena.print("Could not read edited prompt: {t}", .{err}));
        };
        try self.replacePrompt(arena, edited);
    }

    fn pasteImage(self: *Tui) !void {
        if (self.pane.feed.surface != null or self.pane.feed.transcript.hasFocusedPartInput()) return;
        if (!self.opened or !self.vx.caps.clipboard) {
            return self.showToast(.warning, "The terminal does not support the Kitty clipboard protocol", .{});
        }
        try self.vx.requestSystemClipboard(
            self.tty.writer(),
            .{ .mime = .{ .types = "image/png image/jpeg image/gif image/webp" } },
        );
    }

    fn editorCommand(self: *const Tui) ?[]const u8 {
        const env_map = self.env_map orelse return null;
        if (env_map.get("VISUAL")) |value| {
            const trimmed = std.mem.trim(u8, value, " \t\r\n");
            if (trimmed.len > 0) return trimmed;
        }
        if (env_map.get("EDITOR")) |value| {
            const trimmed = std.mem.trim(u8, value, " \t\r\n");
            if (trimmed.len > 0) return trimmed;
        }
        return null;
    }

    fn resolveEditorPath(self: *const Tui, arena: std.mem.Allocator, raw: []const u8) ![]const u8 {
        var expanded = raw;
        if (self.home) |home| {
            if (std.mem.eql(u8, raw, "~")) {
                expanded = home;
            } else if (std.mem.startsWith(u8, raw, "~/")) {
                expanded = try std.Io.Dir.path.join(arena, &.{ home, raw[2..] });
            }
        }
        if (std.Io.Dir.path.isAbsolute(expanded)) return expanded;
        const base_cwd = if (self.agentInfo(self.pane.feed)) |agent|
            if (agent.cwd.len > 0) agent.cwd else null
        else
            null;
        const cwd = base_cwd orelse if (self.session) |session|
            if (session.cwd.len > 0) session.cwd else null
        else
            null;
        if (cwd) |dir| {
            return std.Io.Dir.path.resolveAlloc(arena, &.{ dir, expanded });
        }
        return expanded;
    }

    fn writePromptTempFile(self: *Tui, arena: std.mem.Allocator) ![]const u8 {
        const tmp_base = blk: {
            if (self.env_map) |env_map| {
                if (env_map.get("TMPDIR")) |dir| {
                    if (dir.len > 0) break :blk dir;
                }
            }
            break :blk "/tmp";
        };
        const text = try self.editTarget().editor.expand();
        defer self.gpa.free(text);
        for (0..16) |_| {
            var bytes: [8]u8 = undefined;
            self.io.random(&bytes);
            const leaf = try arena.print("jig-prompt-{x}.md", .{bytes});
            const temp_path = try std.Io.Dir.path.join(arena, &.{ tmp_base, leaf });
            const file = std.Io.Dir.cwd().createFile(self.io, temp_path, .{
                .truncate = true,
                .exclusive = true,
                .permissions = .fromMode(0o600),
            }) catch |err| switch (err) {
                error.PathAlreadyExists => continue,
                else => return err,
            };
            defer file.close(self.io);
            if (text.len > 0) try file.writePositionalAll(self.io, text, 0);
            return temp_path;
        }
        return error.PathAlreadyExists;
    }

    fn replacePrompt(self: *Tui, arena: std.mem.Allocator, raw: []const u8) !void {
        var normalized: std.ArrayList(u8) = .empty;
        var index: usize = 0;
        while (index < raw.len) : (index += 1) {
            if (raw[index] == '\r') {
                try normalized.append(arena, '\n');
                if (index + 1 < raw.len and raw[index + 1] == '\n') index += 1;
            } else {
                try normalized.append(arena, raw[index]);
            }
        }
        var text = normalized.items;
        if (std.mem.endsWith(u8, text, "\n")) {
            text = text[0 .. text.len - 1];
        }
        const target = self.editTarget();
        if (target.editor == &self.pane.editor) {
            self.pane.completion.dismiss();
            self.pane.completion_menu.reset();
        }
        try target.editor.replaceTextKeepingImages(text);
        self.dirty = true;
    }

    fn runExternalEditor(
        self: *Tui,
        arena: std.mem.Allocator,
        editor_cmd: []const u8,
        file_path: []const u8,
    ) !bool {
        const use_tty = vaxis.Tty == vaxis.tty.PosixTty and self.opened;
        if (use_tty) try self.pauseTerminal();

        const outcome = self.spawnEditor(arena, editor_cmd, file_path);

        if (use_tty) try self.resumeTerminal();

        const term = outcome catch |err| {
            try self.note(self.pane.feed, .err, try arena.print("Could not run editor: {t}", .{err}));
            return false;
        };
        switch (term) {
            .exited => |code| {
                if (code == 0) return true;
                try self.showToast(.warning, "Editor exited with status {d}", .{code});
                return false;
            },
            .signal => |sig| {
                try self.showToast(.warning, "Editor ended by signal {t}", .{sig});
                return false;
            },
            else => {
                try self.showToast(.warning, "Editor did not exit cleanly", .{});
                return false;
            },
        }
    }

    fn spawnEditor(
        self: *const Tui,
        arena: std.mem.Allocator,
        editor_cmd: []const u8,
        file_path: []const u8,
    ) !std.process.Child.Term {
        const needs_shell = std.mem.findAny(u8, editor_cmd, " \t'\"\\$;|&<>()*?[]~`") != null;
        const argv: []const []const u8 = if (needs_shell) blk: {
            const script = try arena.print("exec {s} \"$1\"", .{editor_cmd});
            break :blk &.{ "/bin/sh", "-c", script, "sh", file_path };
        } else &.{ editor_cmd, file_path };

        const cwd: std.process.Child.Cwd = if (self.session) |session|
            if (session.cwd.len > 0) .{ .path = session.cwd } else .inherit
        else
            .inherit;

        var child = try std.process.spawn(self.io, .{
            .argv = argv,
            .cwd = cwd,
            .environ_map = self.env_map,
            .stdin = .inherit,
            .stdout = .inherit,
            .stderr = .inherit,
        });
        return child.wait(self.io);
    }

    fn runUiAction(self: *Tui, name: []const u8, args: []const u8) !KeyResult {
        const action = std.meta.stringToEnum(UiAction, name) orelse return .passed;
        // Modal dialogs block global bindings except terminal job control and
        // read-only transcript inspection needed while answering a dialog.
        if (!self.dialogs.isEmpty()) switch (action) {
            .@"suspend",
            .page_up,
            .page_down,
            .scroll_bottom,
            .prev_prompt,
            .next_prompt,
            .cycle_tools,
            .cycle_thinking,
            .set_view,
            .toggle_timestamps,
            => {},
            else => return .passed,
        };
        switch (action) {
            .quit, .detach => return .quit,
            .clear_prompt => {
                const editor = self.editTarget().editor;
                if (!editor.isEmpty()) {
                    if (editor == &self.pane.editor) {
                        self.pane.completion.dismiss();
                        self.pane.completion_menu.reset();
                    }
                    editor.clear();
                } else if (!self.pane.feed.transcript.blurPartInput()) {
                    if (!try self.leaveSurface()) return .passed;
                }
            },
            .submit => if (self.pane.feed.transcript.hasFocusedPartInput())
                try self.submitPartInput(self.pane)
            else
                try self.submit(.normal),
            .submit_now => {
                if (self.pane.feed.transcript.hasFocusedPartInput()) {
                    try self.submitPartInput(self.pane);
                    return .handled;
                }
                if (self.pane.editor.isEmpty()) return .passed;
                try self.submit(.interrupt);
            },
            .newline => {
                const target = self.editTarget();
                try target.editor.newline();
                if (target.editor == &self.pane.editor) try self.syncCompletion(self.pane);
            },
            .cursor_home => {
                const target = self.editTarget();
                try target.editor.cursorHome(target.width);
                if (target.editor == &self.pane.editor) try self.syncCompletion(self.pane);
            },
            .cursor_end => {
                const target = self.editTarget();
                try target.editor.cursorEnd(target.width);
                if (target.editor == &self.pane.editor) try self.syncCompletion(self.pane);
            },
            .cursor_left => {
                const target = self.editTarget();
                target.editor.left();
                if (target.editor == &self.pane.editor) try self.syncCompletion(self.pane);
            },
            .cursor_right => {
                const target = self.editTarget();
                target.editor.right();
                if (target.editor == &self.pane.editor) try self.syncCompletion(self.pane);
            },
            .word_left => {
                const target = self.editTarget();
                target.editor.wordLeft();
                if (target.editor == &self.pane.editor) try self.syncCompletion(self.pane);
            },
            .word_right => {
                const target = self.editTarget();
                target.editor.wordRight();
                if (target.editor == &self.pane.editor) try self.syncCompletion(self.pane);
            },
            .delete_word_back => {
                const target = self.editTarget();
                target.editor.deleteWordBack();
                if (target.editor == &self.pane.editor) try self.syncCompletion(self.pane);
            },
            .delete_word_forward => {
                const target = self.editTarget();
                target.editor.deleteWordForward();
                if (target.editor == &self.pane.editor) try self.syncCompletion(self.pane);
            },
            .delete_to_start => {
                const target = self.editTarget();
                target.editor.deleteToStart();
                if (target.editor == &self.pane.editor) try self.syncCompletion(self.pane);
            },
            .delete_to_end => {
                const target = self.editTarget();
                target.editor.deleteToEnd();
                if (target.editor == &self.pane.editor) try self.syncCompletion(self.pane);
            },
            .delete_forward => {
                const target = self.editTarget();
                target.editor.delete();
                if (target.editor == &self.pane.editor) try self.syncCompletion(self.pane);
            },
            .cycle_tools => {
                self.pane.feed.transcript.cycleTools();
                self.pane.view.unselect();
            },
            .set_view => {
                try self.setView(args);
                self.pane.view.unselect();
            },
            .toggle_timestamps => {
                self.pane.view.timestamps = !self.pane.view.timestamps;
                self.pane.view.unselect();
            },
            .cycle_thinking => {
                self.pane.feed.transcript.cycleThinking();
                self.pane.view.unselect();
            },
            .cycle_level => try self.cycleLevel(),
            .cycle_model => try self.cycleModel(),
            .pick_model => try self.pickModel(args),
            .pick_thinking => try self.pickThinking(args),
            .command_palette => try self.openCommandPalette(),
            .search => try self.openSearch(),
            .search_older => try self.moveHit(false),
            .search_newer => try self.moveHit(true),
            .search_filter => try self.cycleFilter(args),
            .search_open => if (self.search.wide) {
                if (!self.search.chosen) try self.goToHit(self.search.selected);
                self.search.accepted = true;
                _ = self.keymap.popModeNamed("search");
            } else try self.moveHit(false),
            .search_scope => {
                if (self.search.wide) try self.showOrigin();
                self.search.wide = !self.search.wide;
                self.screen.dropFrame();
                try self.runSearch(false);
            },
            .search_group => if (self.search.wide) try self.search.setGrouped(!self.search.grouped),
            .search_list => if (!self.search.wide) {
                self.search.expanded = !self.search.expanded;
                self.search.pane.reveal = true;
                self.screen.dropFrame();
                if (self.search.editor.isEmpty()) try self.runSearch(false);
            },
            .new_session => return .new_session,
            .resume_session => try self.openSessions(false),
            .rename_session => try self.openRenameInput(args),
            .session_info => {
                if (self.session == null) return .handled;
                if (!self.canRequest()) {
                    try self.showToast(.err, busy, .{});
                    return .handled;
                }
                const agent = try self.gpa.dupe(u8, self.agentOf(self.pane.feed));
                if (!self.request(.{ .status = .{ .agent = agent, .details = true, .usage = true } }, null)) {
                    self.gpa.free(agent);
                    try self.showToast(.err, busy, .{});
                }
            },
            .open_pane => try self.openPaneAction(args),
            .pick_agent => if (!try self.pickAgentAction(args)) return .passed,
            .pick_surface => if (!try self.pickSurfaceAction(args)) return .passed,
            .remove_surface => if (!try self.removeSurfaceAction(args)) return .passed,
            .close_pane => if (self.workspace.panes.items.len > 1) try self.closePane(self.pane) else return .passed,
            .close_other_panes => {
                const tree = &self.currentTab().layout;
                if (tree.count() == 1) return .passed;
                while (tree.count() > 1) {
                    const order = try tree.leaves(self.gpa);
                    defer self.gpa.free(order);
                    try self.closePane(if (order[0] == self.pane) order[1] else order[0]);
                }
            },
            .close_tab => if (self.workspace.tabs.items.len > 1) try self.closeTab() else return .passed,
            .focus_tab => {
                const Args = struct { to: std.json.Value = .{ .string = "next" } };
                var arena_state: std.heap.ArenaAllocator = .init(self.gpa);
                defer arena_state.deinit();
                const json = if (args.len == 0) "{}" else args;
                const options: std.json.ParseOptions = .{ .ignore_unknown_fields = true };
                const parsed = std.json.parseFromSliceLeaky(Args, arena_state.allocator(), json, options) catch null;
                const index = if (parsed) |value|
                    Workspace.tabIndex(value.to, self.workspace.tab, self.workspace.tabs.items.len)
                else
                    null;
                const to = index orelse {
                    try self.notify("focus_tab takes { to = \"next\", \"previous\" or a tab number }");
                    return .handled;
                };
                if (self.workspace.tabs.items.len == 1 or to >= self.workspace.tabs.items.len) return .passed;
                try self.showTab(to);
            },
            .focus_pane => {
                const Args = struct { to: FocusTarget = .next };
                var arena_state: std.heap.ArenaAllocator = .init(self.gpa);
                defer arena_state.deinit();
                const json = if (args.len == 0) "{}" else args;
                const options: std.json.ParseOptions = .{ .ignore_unknown_fields = true };
                const parsed = std.json.parseFromSliceLeaky(Args, arena_state.allocator(), json, options) catch {
                    try self.notify("focus_pane takes { to = \"left\", \"right\", \"up\", \"down\" or \"next\" }");
                    return .handled;
                };
                if (self.currentTab().layout.count() == 1) return .passed;
                try self.focusToward(parsed.to);
            },
            .zoom_pane => {
                const tab = self.currentTab();
                if (tab.layout.count() == 1) return .passed;
                tab.zoomed = !tab.zoomed;
                self.clearSplitState();
                self.dirty = true;
            },
            .restart => {
                const id = self.next_id;
                const mode: protocol.RestartRequest.Mode = if (self.restart_state != .none) .force else .auto;
                try self.tryRequest(.{ .restart = .{ .mode = mode } });
                if (self.next_id != id) self.restart_id = id;
            },
            .cancel_restart => {
                if (!self.canCancelRestart()) return .passed;
                try self.tryRequest(.{ .restart = .{ .mode = .cancel } });
            },
            .@"suspend" => return .@"suspend",
            .open_editor => try self.openEditor(args),
            .paste_image => try self.pasteImage(),
            .page_up => {
                self.noteScroll();
                self.pane.view.pageUp();
            },
            .page_down => {
                self.noteScroll();
                self.pane.view.pageDown();
            },
            .scroll_bottom => {
                self.noteScroll();
                if (self.hasActiveMode("transcript")) self.popModeNamed("transcript");
                self.pane.view.toBottom();
            },
            .prev_prompt => {
                if (self.pane.feed.transcript.document) return .passed;
                self.noteScroll();
                self.pane.view.prevPrompt(&self.pane.feed.transcript);
            },
            .next_prompt => {
                if (self.pane.view.follow or self.pane.feed.transcript.document) return .passed;
                self.noteScroll();
                self.pane.view.nextPrompt(&self.pane.feed.transcript);
                if (self.pane.view.follow and self.hasActiveMode("transcript")) self.popModeNamed("transcript");
            },
            .copy_to_prompt => {
                if (self.pane.view.selection == null) return .passed;
                const how = copyOf(self.gpa, args) catch |err| {
                    if (err == error.OutOfMemory) return error.OutOfMemory;
                    const usage = "tui.copy_to_prompt takes { as = \"source\" } or { as = \"rendered\" }";
                    try self.note(self.pane.feed, .err, usage);
                    return .handled;
                };
                const text = try self.pane.view.selectedText(how) orelse return .passed;
                try self.quote(text);
            },
            .enter_mode => try self.enterMode(args),
            .exit_mode => {
                const was_transcript = self.hasActiveMode("transcript");
                if (!self.keymap.popMode()) return .passed;
                self.syncTranscriptFocus(was_transcript);
            },
            .exit_all_modes => {
                const was_transcript = self.hasActiveMode("transcript");
                if (!self.keymap.clearModes()) return .passed;
                self.syncTranscriptFocus(was_transcript);
            },
            .show_keys => self.keymap.toggleHints(),
            .focus_next => _ = try self.pane.view.focusMove(&self.pane.feed.transcript, .next),
            .focus_prev => {
                _ = try self.pane.view.focusMove(&self.pane.feed.transcript, .prev);
            },
            .focus_first => {
                _ = try self.pane.view.focusMove(&self.pane.feed.transcript, .first);
            },
            .focus_last => _ = try self.pane.view.focusMove(&self.pane.feed.transcript, .last),
            .toggle_focused => {
                if (!self.pane.view.toggleFocused(&self.pane.feed.transcript)) return .passed;
            },
            .open_agent => if (!try self.openAgentAction(args)) return .passed,
            .copy_focused => {
                const how = copyOf(self.gpa, args) catch {
                    try self.notify("copy_focused: as must be \"source\" or \"rendered\"");
                    return .handled;
                };
                const pane = self.pane;
                const text = try pane.view.focusedText(&pane.feed.transcript, self.width, how) orelse return .passed;
                try self.quote(text);
            },
            .scroll_focused_down => {
                const lines = scrollLines(self.gpa, args);
                if (!self.pane.view.scrollFocused(&self.pane.feed.transcript, lines)) return .passed;
            },
            .scroll_focused_up => {
                const lines = scrollLines(self.gpa, args);
                if (!self.pane.view.scrollFocused(&self.pane.feed.transcript, -lines)) return .passed;
            },
            .job_next => {
                const count = self.feedJobsCount(self.pane.feed);
                if (count == 0) return .passed;
                if (self.jobs_selected + 1 < count) self.jobs_selected += 1;
            },
            .job_prev => {
                if (self.feedJobsCount(self.pane.feed) == 0) return .passed;
                self.jobs_selected -|= 1;
            },
            .job_open => try self.jobOpen(),
            .job_stop => try self.jobStop(),
        }
        return .handled;
    }

    fn scrollLines(gpa: std.mem.Allocator, args: []const u8) i32 {
        if (args.len == 0) return 1;
        const parsed = std.json.parseFromSlice(struct { lines: u16 = 1 }, gpa, args, .{
            .ignore_unknown_fields = true,
        }) catch return 1;
        defer parsed.deinit();
        return @intCast(@max(parsed.value.lines, 1));
    }

    /// Parses `{ as = "source" | "rendered" }`. Defaults to `.source`.
    fn copyOf(gpa: std.mem.Allocator, args: []const u8) !selections.Copy {
        if (args.len == 0) return .source;
        const parsed = try std.json.parseFromSlice(struct { as: selections.Copy = .source }, gpa, args, .{});
        defer parsed.deinit();
        return parsed.value.as;
    }

    /// Inserts `text` at the cursor as a Markdown blockquote on its own lines,
    /// followed by a blank line.
    fn quote(self: *Tui, text: []const u8) !void {
        if (!try self.focusPrompt()) return;
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(self.gpa);
        const before = self.pane.editor.slice()[0..self.pane.editor.cursor];
        if (before.len > 0 and before[before.len - 1] != '\n') try out.append(self.gpa, '\n');
        var lines = std.mem.splitScalar(u8, std.mem.trimEnd(u8, text, "\r\n"), '\n');
        while (lines.next()) |raw| {
            const line = std.mem.trimEnd(u8, raw, "\r");
            try out.appendSlice(self.gpa, if (line.len == 0) ">" else "> ");
            for (line) |byte| {
                if (byte == '\t') try out.appendSlice(self.gpa, "    ") else try out.append(self.gpa, byte);
            }
            try out.append(self.gpa, '\n');
        }
        try out.append(self.gpa, '\n');
        try self.pane.editor.insert(out.items);
    }

    /// Whether typed and pasted text goes to the search field.
    fn searchHasFocus(self: *const Tui) bool {
        return self.search.open and self.dialogs.isEmpty() and !self.info.isOpen();
    }

    fn applyPaste(self: *Tui, text: []const u8) !void {
        if (self.searchHasFocus()) {
            var lines = std.mem.tokenizeAny(u8, text, "\r\n\t");
            while (lines.next()) |line| try self.search.editor.insert(line);
            return self.runSearch(false);
        }
        self.done = false;
        if (!self.dialogs.hasModal() and self.info.isOpen()) return;
        if (!self.dialogs.isEmpty()) return self.dialogs.paste(text);
        if (self.pane.feed.transcript.hasFocusedPartInput()) {
            const pi = &(self.pane.feed.transcript.part_input orelse return);
            var normalized: std.ArrayList(u8) = try .initCapacity(self.gpa, text.len);
            defer normalized.deinit(self.gpa);
            var i: usize = 0;
            while (i < text.len) : (i += 1) {
                if (text[i] == '\r') {
                    normalized.appendAssumeCapacity('\n');
                    if (i + 1 < text.len and text[i + 1] == '\n') i += 1;
                } else {
                    normalized.appendAssumeCapacity(text[i]);
                }
            }
            try pi.editor.insert(normalized.items);
            self.pane.feed.transcript.clearPartInputFeedback();
            self.pane.feed.transcript.bumpItemRevision(pi.index);
            self.dirty = true;
            return;
        }
        if (self.pane.feed.surface != null) return;
        self.pane.completion.dismiss();
        self.pane.completion_menu.reset();
        const image = try clipboard.imageAtPath(self.gpa, self.io, text) orelse
            return self.pane.editor.insertPaste(text);
        defer self.gpa.free(image.media_type);
        defer self.gpa.free(image.data);
        try self.pane.editor.insertImage(image.media_type, image.data);
    }

    const paste_text_mimes = [_][]const u8{ "text/markdown", "text/plain" };

    /// Lower ranks are preferred: Markdown before plain text, and a bare type
    /// before the same type with parameters.
    fn pasteTextRank(mime: []const u8) ?usize {
        for (paste_text_mimes, 0..) |text_mime, rank| {
            if (!std.mem.startsWith(u8, mime, text_mime)) continue;
            const rest = mime[text_mime.len..];
            if (rest.len == 0) return rank * 2;
            if (rest[0] == ';') return rank * 2 + 1;
        }
        return null;
    }

    fn selectClipboardMime(types: vaxis.clipboard.Types, allow_image: bool) ?[]const u8 {
        var text_mime: ?[]const u8 = null;
        var text_rank: usize = std.math.maxInt(usize);
        var image_mime: ?[]const u8 = null;
        var iter = types.iterator();
        while (iter.next()) |mime| {
            if (pasteTextRank(mime)) |rank| {
                if (rank < text_rank) {
                    text_mime = mime;
                    text_rank = rank;
                }
                continue;
            }
            if (!allow_image) continue;
            if (std.mem.eql(u8, mime, "image/png")) {
                image_mime = mime;
            } else if (image_mime == null and content.isSupportedImageType(mime)) {
                image_mime = mime;
            }
        }
        return text_mime orelse image_mime;
    }

    fn writeClipboardRequest(
        self: *Tui,
        writer: *std.Io.Writer,
        types: vaxis.clipboard.Types,
    ) !void {
        if (!self.dialogs.hasModal() and self.info.isOpen()) return;
        const focused_part_input = self.pane.feed.transcript.hasFocusedPartInput();
        const search_focused = self.searchHasFocus();
        const allow_image = self.dialogs.isEmpty() and !focused_part_input and !search_focused;
        if (self.dialogs.isEmpty() and self.pane.feed.surface != null and
            !focused_part_input and !search_focused) return;
        const mime = selectClipboardMime(types, allow_image) orelse return;
        try self.vx.requestSystemClipboard(writer, .{ .mime = .{
            .types = mime,
            .location = types.location,
            .password = types.password,
        } });
    }

    fn handleClipboardTypes(self: *Tui, types: vaxis.clipboard.Types) !void {
        if (!self.opened) return;
        try self.writeClipboardRequest(self.tty.writer(), types);
    }

    fn applyClipboard(self: *Tui, contents: vaxis.clipboard.Contents) !void {
        for (contents.items) |item| {
            if (pasteTextRank(item.mime) != null) return self.applyPaste(item.data);
        }
        if ((!self.dialogs.hasModal() and self.info.isOpen()) or
            !self.dialogs.isEmpty() or
            self.pane.feed.surface != null or
            self.pane.feed.transcript.hasFocusedPartInput() or
            self.searchHasFocus())
        {
            return;
        }
        for (contents.items) |item| {
            if (!content.isSupportedImageType(item.mime)) continue;
            if (item.data.len > content.max_image_bytes) {
                try self.showToast(.warning, "Pasted image is larger than 5 MB", .{});
                return;
            }
            const image = try clipboard.encode(self.gpa, item.data) orelse {
                try self.showToast(.warning, "The clipboard holds no supported image", .{});
                return;
            };
            defer self.gpa.free(image.media_type);
            defer self.gpa.free(image.data);
            self.pane.completion.dismiss();
            self.pane.completion_menu.reset();
            try self.pane.editor.insertImage(image.media_type, image.data);
            self.done = false;
            self.dirty = true;
            return;
        }
    }

    fn handleClipboardError(self: *Tui, err: vaxis.clipboard.Error) !void {
        if (self.pane.feed.surface != null and !self.pane.feed.transcript.hasFocusedPartInput()) return;
        const message = switch (err.status) {
            .unavailable => "Clipboard content is unavailable",
            .denied => "Clipboard read was denied by the terminal",
            .busy => "Clipboard is busy",
            .too_large => "Pasted clipboard content is too large",
            .unknown => "Could not read the clipboard",
        };
        try self.showToast(.warning, "{s}", .{message});
    }

    fn focusedPaneWidth(self: *const Tui) u16 {
        if (self.pane.view.lastSurface()) |surface| return surface.size.width;
        if (self.currentTab().layout.count() < 2 or self.currentTab().zoomed) return self.width;
        const placed = self.placement(self.gpa) catch return self.width;
        defer self.gpa.free(placed);
        for (placed) |entry| if (entry.leaf == self.pane) return entry.rect.width;
        return self.width;
    }

    pub fn draw(self: *Tui, win: vaxis.Window) !void {
        if (self.formColors()) |colors| if (self.conversions.setColors(colors)) self.relayout();
        self.dirty = false;
        const border = self.modeBorder();
        for (self.workspace.panes.items) |pane| pane.view.border_style = if (pane == self.pane) border else null;
        try self.drawSearched(win);
        try self.requestConversions();
        if (self.screen.nextRedraw()) |delay_ms| {
            try self.timers.arm(vxfw.Tick.in(self.io, delay_ms, self.screen.redrawTimer()).tick);
        }
        // Drawing an open call can highlight it, which can leave a notice.
        // The notice joins the transcript after the items are unlocked.
        if (self.drainSyntaxNotices()) self.dirty = true;
        for (self.workspace.panes.items) |pane| {
            const feed = pane.feed;
            if (!feed.transcript.document) try feed.transcript.noteSeen(pane.view.nearItems());
            if (self.shows(pane)) try self.loadShown(pane);
        }
    }

    /// The theme's border style for the active mode, or null when it sets none.
    fn modeBorder(self: *const Tui) ?vaxis.Style {
        const style = self.options.theme.modes.get(self.keymap.topModeName()) orelse return null;
        return style.toVaxis();
    }

    fn openSearch(self: *Tui) !void {
        if (self.pane.feed.surface != null or self.session == null) return;
        self.pane.completion.dismiss();
        self.pane.completion_menu.reset();
        if (!self.keymap.pushMode(.{ .name = "search", .exclusive = true, .once = false })) return;
        _ = self.pane.feed.transcript.blurPartInput();
        self.search.open = true;
        self.search.wide = false;
        self.search.accepted = false;
        try self.search.setOrigin(self.agentOf(self.pane.feed), self.pane.view.placeOf());
        try self.runSearch(false);
    }

    fn closeSearch(self: *Tui) !void {
        if (self.search.wide and !self.search.accepted) try self.showOrigin();
        self.search.open = false;
        self.search.target = null;
        self.clearSearchMarks();
        self.cancelPendingKeys();
        self.screen.dropFrame();
    }

    /// Shows the agent and the place that the pane showed when the search opened.
    fn showOrigin(self: *Tui) !void {
        const origin = self.search.origin orelse return;
        self.search.target = null;
        if (!std.mem.eql(u8, origin.agent, self.agentOf(self.pane.feed))) {
            try self.showAgent(self.pane, origin.agent);
        }
        self.search.returning = true;
    }

    /// Requests the hits of the search, or the next page of them with `more`.
    fn runSearch(self: *Tui, more: bool) !void {
        const state = &self.search;
        if (state.request != null) {
            if (!more) state.stale = true;
            return;
        }
        if (more and state.cursor == null) return;
        if (!more) state.stale = false;
        const text = state.editor.slice();
        if (text.len == 0 and !state.listed()) return state.clearHits();
        if (!self.attached) return;
        if (!self.canRequest()) {
            if (!more) state.stale = true;
            return;
        }
        const recent = text.len == 0 and state.filter == 0;
        const filter = searching.filters[if (recent) 1 else state.filter];
        var kinds: [std.enums.values(protocol.SearchRequest.Kind).len]protocol.SearchRequest.Kind = undefined;
        var count: usize = 0;
        for (filter.kinds) |kind| {
            if (kind == .thinking and self.pane.feed.transcript.thinking == .hidden) continue;
            kinds[count] = kind;
            count += 1;
        }
        const id = self.next_id;
        const query = try owned.dupe(self.gpa, protocol.SearchRequest{
            .agent = if (state.wide) null else self.agentOf(self.pane.feed),
            .kinds = kinds[0..count],
            .text = text[0..content.cut(text, protocol.SearchRequest.max_text_bytes)],
            .limit = 200,
            .before = if (more) state.cursor else null,
        });
        if (!self.request(.{ .search = query }, null)) return owned.deinit(self.gpa, query);
        state.request = id;
        state.paging = more;
        state.failed = false;
    }

    fn takeSearch(self: *Tui, page: protocol.SearchResult) !void {
        const state = &self.search;
        state.request = null;
        if (state.stale) return self.runSearch(false);
        const first = !state.paging;
        try state.take(page);
        if (first) state.chosen = false;
        if (first and state.open and !state.wide and !state.editor.isEmpty()) try self.goToHit(0);
    }

    fn selectHit(self: *Tui, index: usize) !void {
        const state = &self.search;
        if (state.hits.items.len == 0) return;
        state.selected = @min(index, state.hits.items.len - 1);
        state.pane.reveal = true;
        if (state.nearOldest()) try self.runSearch(true);
    }

    /// Goes to the next match down the transcript, or up.
    fn moveHit(self: *Tui, down: bool) !void {
        try self.goToHit(self.search.neighbor(down) orelse self.search.selected);
    }

    /// Runs the click that the search pane or scrollbar search marks received.
    fn takeSearchClick(self: *Tui) !void {
        const state = &self.search;
        if (self.pane.view.takeClickedSearchHit()) |index| {
            try self.goToHit(index);
            self.dirty = true;
            self.urgent_frame = true;
            return;
        }
        const clicked = state.pane.clicked orelse return;
        state.pane.clicked = null;
        switch (clicked) {
            .hit => |index| try self.goToHit(index),
            .agent => |index| if (index < state.hits.items.len) try state.toggleAgent(index),
            .grouped => |grouped| try state.setGrouped(grouped),
        }
        self.dirty = true;
        self.urgent_frame = true;
    }

    fn goToHit(self: *Tui, index: usize) !void {
        const state = &self.search;
        if (state.hits.items.len == 0) return;
        try self.selectHit(index);
        state.chosen = true;
        const agent = state.hits.items[state.selected].agent;
        if (std.mem.eql(u8, agent, self.agentOf(self.pane.feed))) {
            self.pane.view.follow = false;
        } else try self.showAgent(self.pane, agent);
        state.target = state.selected;
    }

    /// Runs the binding of `key` in the search mode, or edits the text of the search.
    fn searchKey(self: *Tui, key: vaxis.Key) !KeyResult {
        const state = &self.search;
        if (self.keymap.runsGlobally(key, "tui.show_keys")) {
            self.keymap.toggleHints();
            return .handled;
        }
        var result: KeyResult = .handled;
        const helped = self.keymap.hints_visible;
        if (key.matches(vaxis.Key.backspace, .{}) and state.editor.isEmpty()) {
            state.filter = 0;
            try self.runSearch(false);
        } else switch (try self.matchInScope(key, "search", false)) {
            .prefix => |step| {
                self.keymap.pushPending(step);
                try self.armKeyHints();
                return .handled;
            },
            .blocked => {},
            .done => |done| result = done,
            .none => {
                self.cancelPendingKeys();
                const before = try self.gpa.dupe(u8, state.editor.slice());
                defer self.gpa.free(before);
                _ = try state.editor.handleKey(key, std.math.maxInt(u16));
                if (!std.mem.eql(u8, before, state.editor.slice())) try self.runSearch(false);
            },
        }
        if (!self.hasActiveMode("search")) {
            try self.closeSearch();
        } else if (state.editor.isEmpty()) {
            if (helped) self.keymap.hints_visible = true else try self.armKeyHints();
        }
        return result;
    }

    fn cycleFilter(self: *Tui, args: []const u8) !void {
        const Args = struct { to: enum { next, previous } = .next };
        const parsed = std.json.parseFromSlice(Args, self.gpa, if (args.len == 0) "{}" else args, .{
            .ignore_unknown_fields = true,
        }) catch return self.note(self.pane.feed, .err, "search_filter takes { to = \"next\" | \"previous\" }");
        defer parsed.deinit();
        const count = searching.filters.len;
        const step = switch (parsed.value.to) {
            .next => 1,
            .previous => count - 1,
        };
        self.search.filter = (self.search.filter + step) % count;
        try self.runSearch(false);
    }

    /// Scrolls to the place that the pane showed when the search opened, once it loads.
    fn returnToOrigin(self: *Tui) !void {
        const state = &self.search;
        const origin = state.origin orelse return;
        const feed = self.pane.feed;
        if (!std.mem.eql(u8, origin.agent, self.agentOf(feed))) {
            state.returning = false;
            return;
        }
        if (feed.replaying) return;
        const view = &self.pane.view;
        const id = origin.place.id orelse {
            state.returning = false;
            view.follow = true;
            return;
        };
        for (feed.transcript.items.items, 0..) |item, index| {
            if (item == .gap and !item.gap.failed and item.gap.from <= id and id <= item.gap.to) {
                view.scrollToItem(index);
                return self.loadEntries(feed, .{ .from = id, .to = item.gap.to });
            }
            if ((item.entryId() orelse continue) < id) continue;
            state.returning = false;
            view.scrollToItem(index);
            view.bars.scroll_view.scroll.vertical_offset = origin.place.offset;
            return;
        }
        if (feed.transcript.items.items.len > 0) state.returning = false;
    }

    /// Scrolls to the entry of the target hit. Returns its item, or null while it loads.
    fn revealTarget(self: *Tui) !?usize {
        const state = &self.search;
        const target = state.target orelse return null;
        if (target >= state.hits.items.len) {
            state.target = null;
            return null;
        }
        const hit = state.hits.items[target];
        const feed = self.pane.feed;
        const view = &self.pane.view;
        const transcript = &feed.transcript;
        if (feed.replaying or !std.mem.eql(u8, hit.agent, self.agentOf(feed))) return null;
        const loaded = for (transcript.items.items) |item| {
            if (item == .gap or item.entryId() != null) break true;
        } else false;
        if (!loaded) return null;
        if (transcript.openCall(hit.call_id)) |index| {
            var parent = transcript.items.items[index].tool.parent;
            while (parent) |id| {
                const above = transcript.openCall(id) orelse break;
                parent = transcript.items.items[above].tool.parent;
            }
            if (transcript.openCall(hit.call_id)) |found| {
                const full = transcript.items.items[found].tool.full;
                if (!state.editor.isEmpty() and !full) _ = transcript.toggleFull(found);
                return self.revealed(found);
            }
        }
        for (transcript.items.items, 0..) |*item, index| {
            if (item.entryId() != hit.id or item.* == .tool) continue;
            const same = switch (hit.kind) {
                .user_message => item.* == .user,
                .reply => item.* == .assistant,
                .thinking => item.* == .thinking,
                .compaction => item.* == .compaction,
                else => true,
            };
            if (!same) continue;
            const closed = switch (item.*) {
                .thinking => |thinking| !thinking.open,
                .user => |user| user.from.len > 0 and !user.open,
                .aside => |aside| !aside.open and aside.expandable(),
                else => false,
            };
            if (closed) transcript.toggleItem(index);
            return self.revealed(index);
        }
        for (transcript.items.items, 0..) |item, index| {
            if (item != .gap or item.gap.failed or item.gap.from > hit.id or item.gap.to < hit.id) continue;
            view.scrollToItem(index);
            view.bars.scroll_view.scroll.pending_lines = @intCast(@min(item.gap.rowOf(hit.id), std.math.maxInt(i16)));
            try self.loadEntries(feed, .{ .from = hit.id, .to = item.gap.to });
            return null;
        }
        state.target = null;
        return null;
    }

    fn revealed(self: *Tui, index: usize) usize {
        self.search.target = null;
        self.pane.view.clearFocus();
        self.pane.view.unselect();
        return index;
    }

    /// The part of the screen that shows the focused pane's transcript.
    fn transcriptArea(self: *Tui) !layout.Rect {
        const placed = try self.placement(self.gpa);
        defer self.gpa.free(placed);
        for (placed) |entry| {
            if (entry.leaf != self.pane) continue;
            const bar = if (placed.len > 1 or self.currentTab().zoomed) self.screen.barRows() else 0;
            return .{
                .x = entry.rect.x,
                .y = entry.rect.y + bar,
                .width = entry.rect.width -| 1,
                .height = @min(self.pane.view.viewport, entry.rect.height -| bar),
            };
        }
        return .{ .x = 0, .y = 0, .width = 0, .height = 0 };
    }

    fn clearSearchMarks(self: *Tui) void {
        for (self.workspace.panes.items) |pane| pane.view.clearSearchMarks();
    }

    fn hitItemIndex(transcript: *const transcripts.Transcript, hit: searching.Hit) ?usize {
        if (transcript.callIndex(hit.call_id)) |index| return index;
        for (transcript.items.items, 0..) |*item, index| {
            if (item.entryId() != hit.id or item.* == .tool) continue;
            const same = switch (hit.kind) {
                .user_message => item.* == .user,
                .reply => item.* == .assistant,
                .thinking => item.* == .thinking,
                .compaction => item.* == .compaction,
                else => true,
            };
            if (same) return index;
        }
        for (transcript.items.items, 0..) |item, index| {
            if (item == .gap and item.gap.from <= hit.id and hit.id <= item.gap.to) return index;
        }
        return null;
    }

    fn updateSearchMarks(self: *Tui) !void {
        const state = &self.search;
        for (self.workspace.panes.items) |pane| {
            if (pane != self.pane) pane.view.clearSearchMarks();
        }
        const view = &self.pane.view;
        view.beginSearchMarks();
        const agent = self.agentOf(self.pane.feed);
        const transcript = &self.pane.feed.transcript;
        for (state.hits.items, 0..) |hit, index| {
            if (index == state.selected) continue;
            if (!std.mem.eql(u8, hit.agent, agent)) continue;
            const item_index = hitItemIndex(transcript, hit) orelse continue;
            try view.addSearchMark(item_index, index, false);
        }
        if (state.selected < state.hits.items.len) {
            const hit = state.hits.items[state.selected];
            if (std.mem.eql(u8, hit.agent, agent)) {
                if (hitItemIndex(transcript, hit)) |item_index| {
                    try view.addSearchMark(item_index, state.selected, true);
                }
            }
        }
    }

    /// Draws a frame with the search over it, after it scrolls to the target hit.
    fn drawSearched(self: *Tui, win: vaxis.Window) !void {
        const state = &self.search;
        const view = &self.pane.view;
        self.width = state.pane.place(state, win.width);
        self.screen.side = null;
        self.screen.main_width = null;
        if (state.returning) try self.returnToOrigin();
        if (!state.open) {
            self.clearSearchMarks();
            return self.render(win);
        }
        _ = state.frame_arena.reset(.retain_capacity);
        const arena = state.frame_arena.allocator();
        const drawn_borders = view.borders;
        view.borders = try state.borders(arena, drawn_borders[1]);
        defer view.borders = drawn_borders;

        const pane = &state.pane;
        if (self.width < win.width) {
            pane.theme = &self.screen.theme;
            pane.palette = self.screen.palette;
            pane.icons = self.screen.icons;
            pane.agents = self.agents.items;
            try pane.prepare(arena, state);
            self.screen.side = pane.split.widget();
            self.screen.main_width = self.width;
        }
        const target = try self.revealTarget();
        try self.updateSearchMarks();
        try self.render(win);
        const area = try self.transcriptArea();
        if (target) |index| if (!try self.showsMatch(win, area, index)) {
            view.scrollToItem(index);
            try self.render(win);
            if (try self.matchRow(win, index)) |row| {
                view.scrollToItem(index);
                view.bars.scroll_view.scroll.pending_lines = @intCast(@as(i32, row) - area.height / 3);
                try self.render(win);
            }
        };
        try self.paintMatches(win, arena, area);
        if (pane.needsMore() and !state.failed) try self.runSearch(true);
    }

    /// Marks each match on the screen, and the selected one in another style.
    fn paintMatches(self: *Tui, win: vaxis.Window, arena: std.mem.Allocator, area: layout.Rect) !void {
        const state = &self.search;
        const items = self.pane.feed.transcript.items.items;
        const theme = &self.screen.theme;
        const text = state.matched.items;
        for (self.pane.view.item_rows) |shown| {
            if (shown.index >= items.len or !state.covers(items[shown.index])) continue;
            const rows = searching.rowsOf(area, shown.row, shown.height);
            try searching.paintAll(win, arena, rows, text, theme.search_match);
        }
        if (!state.chosen or state.selected >= state.hits.items.len) return;
        const hit = state.hits.items[state.selected];
        if (!std.mem.eql(u8, hit.agent, self.agentOf(self.pane.feed))) return;
        for (self.pane.view.item_rows) |shown| {
            if (shown.index >= items.len or !searching.shows(items[shown.index], hit)) continue;
            for (try self.matchSpots(win, shown)) |spot| {
                const row = @as(i32, shown.row) + spot.row;
                const col = @as(i32, shown.col) + spot.col;
                if (row < 0 or row >= area.height or col < 0 or col >= area.width) continue;
                searching.paint(win, .{
                    .row = area.y + @as(u16, @intCast(row)),
                    .col = area.x + @as(u16, @intCast(col)),
                    .width = 1,
                }, theme.search_current);
            }
            return;
        }
    }

    /// The first row of the selected match within the item at `index`, which the last frame shows.
    fn matchRow(self: *Tui, win: vaxis.Window, index: usize) !?u16 {
        for (self.pane.view.item_rows) |shown| if (shown.index == index) {
            const spots = try self.matchSpots(win, shown);
            return if (spots.len > 0) spots[0].row else null;
        };
        return null;
    }

    /// Whether the last frame shows the selected match, which is in the item at `index`.
    fn showsMatch(self: *Tui, win: vaxis.Window, area: layout.Rect, index: usize) !bool {
        const row = try self.matchRow(win, index) orelse return false;
        for (self.pane.view.item_rows) |shown| if (shown.index == index) {
            const at = @as(i32, shown.row) + row;
            return at >= 1 and at + 3 < area.height;
        };
        return false;
    }

    /// The cells of the selected match in the item that `shown` places.
    fn matchSpots(self: *Tui, win: vaxis.Window, shown: View.ItemRows) ![]const searching.Spot {
        const state = &self.search;
        if (state.matched.items.len == 0) return &.{};
        if (state.found) |found| {
            const same = found.size.width == shown.width and found.size.height == shown.height;
            if (found.hit == state.selected and same) return found.cells;
        }
        const screen = win.screen;
        const surface = try self.pane.view.drawItem(state.frame_arena.allocator(), shown.index, shown.width, .{
            .width = if (screen.width == 0) 0 else screen.width_pix / screen.width,
            .height = if (screen.height == 0) 0 else screen.height_pix / screen.height,
        }) orelse return &.{};
        return state.locate(surface);
    }

    fn render(self: *Tui, win: vaxis.Window) !void {
        std.debug.assert(self.pane == self.workspace.pane);
        for (self.workspace.feeds.items) |feed| {
            feed.queued.lockPointers();
            feed.transcript.items.lockPointers();
        }
        defer for (self.workspace.feeds.items) |feed| {
            feed.queued.unlockPointers();
            feed.transcript.items.unlockPointers();
        };
        self.dialogs.open.lockPointers();
        defer self.dialogs.open.unlockPointers();
        self.screen.dialogs = &self.dialogs;
        self.screen.info = &self.info;
        self.screen.toast = self.toast;
        self.syncGraphicsCaps();
        var stack_buf: [2048]u8 = undefined;
        var fba: std.heap.BufferFirstAllocator = .init(&stack_buf, self.gpa);
        var arena_state: std.heap.ArenaAllocator = .init(fba.allocator());
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const placed = try self.placementIn(arena, self.width, win.height);
        const panes = try arena.alloc(Screen.Pane, placed.len);
        for (placed, panes) |entry, *out| {
            const pane = entry.leaf;
            pane.view.queued = pane.feed.queued.items;
            out.* = .{
                .view = &pane.view,
                .transcript = &pane.feed.transcript,
                .editor = if (pane == self.pane and self.search.open) &self.search.editor else &pane.editor,
                .rect = entry.rect,
                .bar = if (placed.len > 1 or pane.feed.surface != null or self.currentTab().zoomed)
                    pane.bar
                else
                    null,
                .bar_state = self.paneBarState(pane.feed),
                .hide_editor = pane.feed.surface != null,
                .focused = pane == self.pane,
                .can_split = pane.feed.surface == null,
                .can_info = pane.feed.surface == null and self.session != null,
                .can_switch_surface = pane.feed.surface != null and self.surfaces.items.len > 1,
                .can_remove_surface = pane.feed.surface != null,
                .can_zoom = self.currentTab().layout.count() > 1,
                .zoomed = self.currentTab().zoomed,
                .can_close = self.workspace.panes.items.len > 1,
                .completion_session = if (pane == self.pane and !self.search.open and pane.feed.surface == null)
                    if (pane.completion.session) |*sess| sess else null
                else
                    null,
                .completion_menu = if (pane == self.pane and !self.search.open and pane.feed.surface == null)
                    &pane.completion_menu
                else
                    null,
            };
        }
        const tab = self.currentTab();
        for (try tab.layout.splits(arena)) |split| {
            split.style = self.screen.theme.border;
            split.active_style = self.screen.theme.scrollbar_drag;
        }
        self.screen.splits = if (tab.layout.count() > 1) .{
            .widget = tab.layout.widget(),
            .rect = self.workspace.paneArea(self.screen.area(self.width, win.height)),
        } else null;
        defer self.screen.splits = null;
        const icon_gen_before = self.icons.generation;
        self.screen.tabs = if (self.workspace.tabs.items.len > 1) try self.tabBar(arena) else &.{};
        defer self.screen.tabs = &.{};
        try self.screen.render(win, panes);
        try self.syncSurfaceViews(arena, placed, self.width, win.height);
        if (self.icons.generation != icon_gen_before) {
            self.dirty = true;
            self.urgent_frame = true;
        }
    }
};

/// Reports whether two timers target the same widget and event handler.
/// A widget can arm one timer per handler.
fn sameTimer(a: vxfw.Widget, b: vxfw.Widget) bool {
    return a.eql(b) and a.eventHandler == b.eventHandler;
}

const Timers = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    queue: *Queue = undefined,
    armed: Locked(std.ArrayList(vxfw.Tick)) = .init(.empty),
    task: ?std.Io.Future(std.Io.Cancelable!void) = null,

    fn init(gpa: std.mem.Allocator, io: std.Io) Timers {
        return .{ .gpa = gpa, .io = io };
    }

    fn deinit(self: *Timers) void {
        self.stop();
        self.armed.inner.deinit(self.gpa);
        self.* = undefined;
    }

    /// Starts posting ticks to `queue`.
    fn start(self: *Timers, queue: *Queue) !void {
        self.queue = queue;
        self.task = try self.io.concurrent(taskMain, .{self});
    }

    fn stop(self: *Timers) void {
        if (self.task) |*task| {
            // ziglint-ignore: Z026
            task.cancel(self.io) catch {};
        }
        self.task = null;
    }

    fn arm(self: *Timers, tick: vxfw.Tick) !void {
        const guard = self.armed.lock(self.io);
        defer guard.unlock(self.io);
        for (guard.value.items) |*armed| {
            if (sameTimer(armed.widget, tick.widget)) {
                armed.deadline = tick.deadline;
                break;
            }
        } else try guard.value.append(self.gpa, tick);
        guard.signal(self.io);
    }

    fn cancel(self: *Timers, widget: vxfw.Widget) void {
        const guard = self.armed.lock(self.io);
        defer guard.unlock(self.io);
        var index = guard.value.items.len;
        while (index > 0) {
            index -= 1;
            if (guard.value.items[index].widget.eql(widget)) _ = guard.value.swapRemove(index);
        }
    }

    fn taskMain(self: *Timers) std.Io.Cancelable!void {
        while (true) {
            const due = next: {
                const guard = try self.armed.lockCancelable(self.io);
                defer guard.unlock(self.io);
                while (true) {
                    if (guard.value.items.len == 0) {
                        try guard.wait(self.io);
                        continue;
                    }
                    var first: usize = 0;
                    for (guard.value.items, 0..) |armed, index| {
                        if (armed.deadline.nanoseconds < guard.value.items[first].deadline.nanoseconds) {
                            first = index;
                        }
                    }
                    const candidate = guard.value.items[first];
                    if (std.Io.Timestamp.now(self.io, .awake).durationTo(candidate.deadline).nanoseconds > 0) {
                        guard.waitTimeout(
                            self.io,
                            .{ .deadline = .{ .raw = candidate.deadline, .clock = .awake } },
                        ) catch |err| switch (err) {
                            error.Canceled => return error.Canceled,
                            error.Timeout => {},
                        };
                        continue;
                    }
                    break :next guard.value.swapRemove(first);
                }
            };
            self.queue.push(.{ .tick = due.widget }) catch |err| switch (err) {
                error.Canceled => return error.Canceled,
                else => return,
            };
        }
    }
};

/// Feeds terminal bytes through the vaxis parser into the TUI. Incomplete
/// sequences wait for more input across reads.
fn readTerminal(tui: *Tui, reads: []const []const u8) !void {
    var parser: vaxis.Parser = .{};
    defer parser.deinit();
    var pending: std.ArrayList(u8) = .empty;
    defer pending.deinit(testing.allocator);
    for (reads) |read| {
        try pending.appendSlice(testing.allocator, read);
        var start: usize = 0;
        while (start < pending.items.len) {
            const result = try parser.parse(pending.items[start..], testing.allocator);
            if (result.n == 0) break;
            start += result.n;
            const event: Event = switch (result.event orelse continue) {
                .key_press => |key| .{ .key_press = key },
                .paste => |text| .{ .paste = text },
                .clipboard => |contents| .{ .clipboard = contents },
                .clipboard_types => |types| .{ .clipboard_types = types },
                .clipboard_error => |err| .{ .clipboard_error = err },
                else => continue,
            };
            try testing.expect(try tui.handle(event));
        }
        pending.replaceRangeAssumeCapacity(0, start, &.{});
    }
}

test "a bracketed paste inserts once and never submits" {
    var harness: Harness = undefined;
    try harness.init(testing.io);
    defer harness.deinit();
    const tui = harness.tui;

    try readTerminal(tui, &.{"\x1b[200~a\rb\tc\x1b[201~"});
    try testing.expectEqualStrings("a\nb    c", tui.pane.editor.slice());
    try harness.expectSubmitted(&.{});
}

test "a paste of more than ten lines becomes one marker that expands for the agent" {
    var harness: Harness = undefined;
    try harness.init(testing.io);
    defer harness.deinit();
    const tui = harness.tui;

    try readTerminal(tui, &.{"\x1b[200~a\rb\rc\rd\re\rf\rg\rh\ri\rj\rk\rl\x1b[201~"});
    try testing.expectEqualStrings("[paste #1 +12 lines]", tui.pane.editor.slice());
}

test "a paste ends when a read splits its end marker" {
    var harness: Harness = undefined;
    try harness.init(testing.io);
    defer harness.deinit();
    const tui = harness.tui;

    try readTerminal(tui, &.{ "\x1b[200~one\rtwo", "\x1b", "[201~", "!" });
    try testing.expectEqualStrings("one\ntwo!", tui.pane.editor.slice());

    try readTerminal(tui, &.{ "\x1b[200~ three\x1b[20", "1~", "?" });
    try testing.expectEqualStrings("one\ntwo! three?", tui.pane.editor.slice());

    try readTerminal(tui, &.{ "\x1b[200~ four", "\x1b", "[201~\u{301}" });
    try testing.expectEqualStrings("one\ntwo! three? four\u{301}", tui.pane.editor.slice());
    try harness.expectSubmitted(&.{});
}

test "unread paste events queued on shutdown are freed" {
    var harness: Harness = undefined;
    try harness.init(testing.io);
    defer harness.deinit();
    try harness.tui.loop.postEvent(.{ .paste = try testing.allocator.dupe(u8, "queued") });
    try harness.tui.loop.postEvent(.{ .clipboard_types = .{
        .password = try testing.allocator.dupe(u8, "pw"),
        .list = try testing.allocator.dupe(u8, "text/plain"),
    } });
    const items = try testing.allocator.alloc(vaxis.clipboard.Item, 1);
    items[0] = .{
        .mime = try testing.allocator.dupe(u8, "text/plain"),
        .data = try testing.allocator.dupe(u8, "body"),
    };
    try harness.tui.loop.postEvent(.{ .clipboard = .{ .items = items } });
}

test "a clipboard paste goes to the open search field" {
    var search: SearchHarness = undefined;
    try search.init(testing.io);
    defer search.deinit();
    const tui = search.harness.tui;
    try search.openKey();
    for ([_][2][]const u8{ .{ "text/plain", "entry" }, .{ "image/png", "png" } }) |item| {
        const items = try testing.allocator.alloc(vaxis.clipboard.Item, 1);
        items[0] = .{
            .mime = try testing.allocator.dupe(u8, item[0]),
            .data = try testing.allocator.dupe(u8, item[1]),
        };
        try testing.expect(try tui.handle(.{ .clipboard = .{ .items = items } }));
    }
    try testing.expectEqualStrings("entry", search.sent().text);
    try testing.expect(tui.pane.editor.isEmpty());
    try testing.expectEqual(null, tui.toast);
}

test "a clipboard paste reads text before an image jig can send" {
    var harness: Harness = undefined;
    try harness.init(testing.io);
    defer harness.deinit();
    const tui = harness.tui;
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    var env_map: std.process.Environ.Map = .init(testing.allocator);
    defer env_map.deinit();
    tui.vx = try vaxis.init(testing.io, testing.allocator, &env_map, .{});
    defer tui.vx.deinit(testing.allocator, &out.writer);
    tui.vx.setPasteAllocator(testing.allocator);
    tui.vx.caps.clipboard = true;

    try tui.writeClipboardRequest(&out.writer, .{
        .password = "secret",
        .list = "image/png text/plain text/html",
    });
    try testing.expectEqualStrings(
        "\x1b]5522;type=read:pw=c2VjcmV0:name=UGFzdGUgZXZlbnQ=;dGV4dC9wbGFpbg==\x1b\\",
        out.written(),
    );

    out.clearRetainingCapacity();
    try tui.writeClipboardRequest(&out.writer, .{
        .password = "secret",
        .list = "text/html image/tiff image/jpeg image/png",
    });
    try testing.expectEqualStrings(
        "\x1b]5522;type=read:pw=c2VjcmV0:name=UGFzdGUgZXZlbnQ=;aW1hZ2UvcG5n\x1b\\",
        out.written(),
    );

    out.clearRetainingCapacity();
    try tui.writeClipboardRequest(&out.writer, .{
        .password = "secret",
        .list = "text/plain text/html text/markdown",
    });
    try testing.expectEqualStrings(
        "\x1b]5522;type=read:pw=c2VjcmV0:name=UGFzdGUgZXZlbnQ=;dGV4dC9tYXJrZG93bg==\x1b\\",
        out.written(),
    );

    out.clearRetainingCapacity();
    try tui.writeClipboardRequest(&out.writer, .{
        .location = .primary,
        .list = "text/html image/webp",
    });
    try testing.expectEqualStrings(
        "\x1b]5522;type=read:loc=primary;aW1hZ2Uvd2VicA==\x1b\\",
        out.written(),
    );

    out.clearRetainingCapacity();
    try tui.writeClipboardRequest(&out.writer, .{
        .list = "text/html image/tiff",
    });
    try testing.expectEqualStrings("", out.written());

    try testing.expectEqualStrings(
        "text/plain;charset=utf-8",
        Tui.selectClipboardMime(.{ .list = "image/png text/plain;charset=utf-8" }, true).?,
    );
    try testing.expectEqualStrings(
        "text/markdown;charset=utf-8",
        Tui.selectClipboardMime(.{ .list = "text/plain text/markdown;charset=utf-8" }, true).?,
    );
    try testing.expectEqual(
        @as(?[]const u8, null),
        Tui.selectClipboardMime(.{ .list = "image/png" }, false),
    );
    try testing.expectEqual(
        @as(?[]const u8, null),
        Tui.selectClipboardMime(.{ .list = "text/markdownx text/plain-foo" }, false),
    );
}

test "a copy shows a toast until its timer ends" {
    var harness: Harness = undefined;
    try harness.init(testing.io);
    defer harness.deinit();
    const tui = harness.tui;
    var ctx: vxfw.EventContext = .{ .io = testing.io, .alloc = testing.allocator, .cmds = .empty };
    defer ctx.cmds.deinit(testing.allocator);

    try tui.ctx.copyToClipboard("text");
    try tui.runCommands();
    try testing.expectEqualStrings("Copied to clipboard", (tui.toast orelse return error.TestUnexpectedResult).text);
    try endToastWait(tui, &ctx);
    try testing.expectEqual(null, tui.toast);

    try tui.copyText("value", "session id");
    try testing.expectEqualStrings("Copied session id", (tui.toast orelse return error.TestUnexpectedResult).text);
    const long: [200]u8 = @splat('x');
    try tui.showToast(.info, "{s}", .{&long});
    try testing.expectEqualStrings("Copied session id", (tui.toast orelse return error.TestUnexpectedResult).text);
    try tui.showToast(.info, "Copied {s}", .{"ID"});
    try testing.expectEqualStrings("Copied ID", (tui.toast orelse return error.TestUnexpectedResult).text);
}

fn endToastWait(tui: *Tui, ctx: *vxfw.EventContext) !void {
    tui.toast_due = .{ .nanoseconds = 0 };
    try tui.onToastTick(ctx);
    try endToastFade(tui, ctx);
}

fn endToastFade(tui: *Tui, ctx: *vxfw.EventContext) !void {
    const fade = if (tui.toast_fade.current) |*fade| fade else return error.TestUnexpectedResult;
    fade.started = .zero;
    for (0..2) |_| try tui.toast_fade.widget().handleEvent(ctx, .tick);
}

test "a timer that fires for a replaced toast leaves the new toast alone" {
    var harness: Harness = undefined;
    try harness.init(testing.io);
    defer harness.deinit();
    const tui = harness.tui;
    var ctx: vxfw.EventContext = .{ .io = testing.io, .alloc = testing.allocator, .cmds = .empty };
    defer ctx.cmds.deinit(testing.allocator);

    try tui.showToast(.err, "one", .{});
    try tui.showToast(.err, "two", .{});
    try tui.onToastTick(&ctx);
    try endToastFade(tui, &ctx);
    try testing.expectEqualStrings("two", (tui.toast orelse return error.TestUnexpectedResult).text);
    try testing.expect(tui.toast_fade.isShown());
}

test "a toast fades out before it goes, and a new toast fades it back in" {
    var harness: Harness = undefined;
    try harness.init(testing.io);
    defer harness.deinit();
    const tui = harness.tui;
    var ctx: vxfw.EventContext = .{ .io = testing.io, .alloc = testing.allocator, .cmds = .empty };
    defer ctx.cmds.deinit(testing.allocator);

    try tui.showToast(.info, "one", .{});
    try testing.expect(tui.toast_fade.isShown());
    try endToastFade(tui, &ctx);

    tui.toast_due = .{ .nanoseconds = 0 };
    try tui.onToastTick(&ctx);
    try testing.expect(!tui.toast_fade.isShown());
    try testing.expectEqualStrings("one", (tui.toast orelse return error.TestUnexpectedResult).text);

    try tui.showToast(.info, "two", .{});
    try testing.expect(tui.toast_fade.isShown());
    try endToastWait(tui, &ctx);
    try testing.expectEqual(null, tui.toast);
}

test "a warning or error toast shows longer than an info toast" {
    var harness: Harness = undefined;
    try harness.init(testing.io);
    defer harness.deinit();
    const tui = harness.tui;

    for ([_]struct { protocol.Notice.Kind, i64 }{ .{ .err, 4000 }, .{ .info, 1500 }, .{ .warning, 4000 } }) |case| {
        const kind, const wait_ms = case;
        const before: std.Io.Timestamp = .now(testing.io, .awake);
        try tui.showToast(kind, "Text", .{});
        const after: std.Io.Timestamp = .now(testing.io, .awake);
        const widget = tui.timerWidget(Tui.onToastTick);
        const guard = tui.timers.armed.lock(testing.io);
        defer guard.unlock(testing.io);
        const deadline = for (guard.value.items) |armed| {
            if (sameTimer(armed.widget, widget)) break armed.deadline;
        } else return error.TestUnexpectedResult;
        try testing.expect(deadline.nanoseconds >= before.addDuration(.fromMilliseconds(wait_ms)).nanoseconds);
        try testing.expect(deadline.nanoseconds <= after.addDuration(.fromMilliseconds(wait_ms)).nanoseconds);
    }
}

test "a copy that the terminal reports on shows a toast only after it succeeds" {
    var harness: Harness = undefined;
    try harness.init(testing.io);
    defer harness.deinit();
    const tui = harness.tui;
    tui.vx.caps.clipboard = true;
    const items = [_]vaxis.clipboard.Item{.{ .mime = "text/plain", .data = "text" }};

    try tui.ctx.copyItems(&items);
    try tui.runCommands();
    try testing.expectEqual(null, tui.toast);
    try testing.expect(try tui.handle(.{ .clipboard_write = .denied }));
    try testing.expectEqual(null, tui.toast);

    try tui.ctx.copyItems(&items);
    try tui.runCommands();
    try testing.expect(try tui.handle(.{ .clipboard_write = .done }));
    try testing.expectEqualStrings("Copied to clipboard", (tui.toast orelse return error.TestUnexpectedResult).text);
}

test "a clipboard reply pastes its text, or else its image" {
    var harness: Harness = undefined;
    try harness.init(testing.io);
    defer harness.deinit();
    const tui = harness.tui;

    try readTerminal(tui, &.{
        "\x1b]5522;type=read:status=OK\x1b\\" ++
            "\x1b]5522;type=read:status=DATA:mime=dGV4dC9wbGFpbg==;aGVsbG8gd29ybGQ=\x1b\\" ++
            "\x1b]5522;type=read:status=DONE\x1b\\",
    });
    try testing.expectEqualStrings("hello world", tui.pane.editor.slice());

    try readTerminal(tui, &.{
        "\x1b]5522;type=read:status=OK\x1b\\" ++
            "\x1b]5522;type=read:status=DATA:mime=dGV4dC9tYXJrZG93bg==;KipoaSoq\x1b\\" ++
            "\x1b]5522;type=read:status=DONE\x1b\\",
    });
    try testing.expectEqualStrings("hello world**hi**", tui.pane.editor.slice());

    try readTerminal(tui, &.{
        "\x1b]5522;type=read:status=OK\x1b\\" ++
            "\x1b]5522;type=read:status=DATA:mime=aW1hZ2UvcG5n;iVBORw0KGgo=\x1b\\" ++
            "\x1b]5522;type=read:status=DONE\x1b\\",
    });
    try testing.expectEqual(@as(usize, 1), tui.pane.editor.pastes.items.len);
    try testing.expectEqualStrings("image/png", tui.pane.editor.pastes.items[0].media_type);
    try testing.expectEqualStrings("iVBORw0KGgo=", tui.pane.editor.pastes.items[0].content);

    try readTerminal(tui, &.{"\x1b]5522;type=read:status=EPERM\x1b\\"});
    try harness.expectToast(.warning, "Clipboard read was denied by the terminal");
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

fn tickIn(io: std.Io, ms: u32, widget: vxfw.Widget) vxfw.Tick {
    const deadline = std.Io.Timestamp.now(io, .awake).addDuration(.fromMilliseconds(ms));
    return .{ .deadline = deadline, .widget = widget };
}
const Watchdog = helpers.Watchdog(Queue);

/// Started timers that post into their own queue. Do not move it after `init`.
const TimerTest = struct {
    queue: Queue,
    timers: Timers,
    watchdog: Watchdog,

    fn init(self: *TimerTest, io: std.Io) !void {
        self.queue = .init(io);
        self.timers = .init(testing.allocator, io);
        try self.timers.start(&self.queue);
        self.watchdog = try .start(io, &self.queue);
    }

    fn deinit(self: *TimerTest) void {
        self.watchdog.stop();
        self.queue.close(error.Closed);
        self.timers.deinit();
        self.* = undefined;
    }

    fn expectTick(self: *TimerTest, widget: vxfw.Widget) !void {
        const event = try self.queue.pop();
        try testing.expect(event == .tick and sameTimer(event.tick, widget));
    }
};

test "a timer posts a tick for its widget when its deadline passes" {
    var widget: RearmingWidget = .{};
    var timers: TimerTest = undefined;
    try timers.init(testing.io);
    defer timers.deinit();

    try timers.timers.arm(tickIn(testing.io, 10, widget.widget()));
    try timers.expectTick(widget.widget());
}

test "a cancelled timer does not fire" {
    var first: RearmingWidget = .{};
    var second: RearmingWidget = .{};
    var timers: TimerTest = undefined;
    try timers.init(testing.io);
    defer timers.deinit();

    try timers.timers.arm(tickIn(testing.io, 20, first.widget()));
    timers.timers.cancel(first.widget());
    try timers.timers.arm(tickIn(testing.io, 40, second.widget()));
    try timers.expectTick(second.widget());
}

test "a fired timer does not fire again" {
    var first: RearmingWidget = .{};
    var second: RearmingWidget = .{};
    var timers: TimerTest = undefined;
    try timers.init(testing.io);
    defer timers.deinit();

    try timers.timers.arm(tickIn(testing.io, 0, first.widget()));
    try timers.expectTick(first.widget());
    try timers.timers.arm(tickIn(testing.io, 20, second.widget()));
    try timers.expectTick(second.widget());
}

test "timers fire in deadline order" {
    var late: RearmingWidget = .{};
    var early: RearmingWidget = .{};
    var timers: TimerTest = undefined;
    try timers.init(testing.io);
    defer timers.deinit();

    try timers.timers.arm(tickIn(testing.io, 40, late.widget()));
    try timers.timers.arm(tickIn(testing.io, 0, early.widget()));
    try timers.expectTick(early.widget());
    try timers.expectTick(late.widget());
}

test "arming a widget again replaces its deadline" {
    var moved: RearmingWidget = .{};
    var other: RearmingWidget = .{};
    var timers: TimerTest = undefined;
    try timers.init(testing.io);
    defer timers.deinit();

    try timers.timers.arm(tickIn(testing.io, 80, moved.widget()));
    try timers.timers.arm(tickIn(testing.io, 60_000, moved.widget()));
    try timers.timers.arm(tickIn(testing.io, 160, other.widget()));
    try timers.expectTick(other.widget());
}

test "two timers of one widget with different handlers both fire" {
    var shared: RearmingWidget = .{};
    const first = shared.widget();
    var second = first;
    second.eventHandler = struct {
        fn handle(_: *anyopaque, _: *vxfw.EventContext, _: vxfw.Event) anyerror!void {}
    }.handle;
    var timers: TimerTest = undefined;
    try timers.init(testing.io);
    defer timers.deinit();

    try timers.timers.arm(tickIn(testing.io, 0, first));
    try timers.timers.arm(tickIn(testing.io, 20, second));
    try timers.expectTick(first);
    try timers.expectTick(second);
}
/// Keeps the requests that a TUI sends.
const Sent = struct {
    requests: std.ArrayList(protocol.Request) = .empty,

    fn deinit(self: *Sent) void {
        for (self.requests.items) |request| request.deinit(testing.allocator);
        self.requests.deinit(testing.allocator);
        self.* = undefined;
    }

    fn sink(self: *Sent) protocol.Sink(protocol.Request, .blocking) {
        return .{ .ctx = self, .sendFn = send };
    }

    fn send(ctx: *anyopaque, request: protocol.Request) bool {
        const self: *Sent = @ptrCast(@alignCast(ctx));
        self.requests.append(testing.allocator, request) catch return false;
        return true;
    }

    fn count(self: *const Sent, tag: std.meta.Tag(protocol.Request.Method)) usize {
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
    graphics: Graphics = .none,

    const Graphics = enum { none, stills, animations };

    fn init(self: *Harness, io: std.Io) !void {
        self.sent = .{};
        self.answered = 0;
        self.graphics = .none;
        self.tui = try Tui.init(testing.allocator, io);
        self.tui.width = 80;
        self.tui.pane.feed.activity = .{ .timing = .{ .delay_ms = 0 } };
        self.tui.pane.feed.hints_timing = .{ .delay_ms = 0 };
        try self.tui.attach(self.sent.sink());
        try self.respond(.{ .attach = .{
            .snapshot = .{ .session = .{ .model = try dupe("fake"), .cwd = try dupe("/tmp") } },
        } });
        while (self.answered < self.sent.requests.items.len) try self.respond(.ok);
    }

    /// Draws a frame and returns when it changes without an event.
    fn redrawDelay(self: *Harness) !?u32 {
        var fixture: Fixture = undefined;
        try fixture.init(24, 80);
        defer fixture.deinit();
        fixture.screen.width_pix = 800;
        fixture.screen.height_pix = 480;
        const tui = self.tui;
        const was_opened = tui.opened;
        defer tui.opened = was_opened;
        if (self.graphics != .none) {
            tui.opened = true;
            tui.vx.caps.kitty_graphics = true;
            tui.vx.caps.kitty_graphics_features = .{ .animation = self.graphics == .animations };
            tui.vx.caps.kitty_graphics_features_guessed = false;
        }
        tui.screen.palette = &tui.palette;
        try tui.draw(fixture.win);
        const delay = self.tui.screen.nextRedraw();
        self.tui.screen.dropFrame();
        return delay;
    }

    /// The delay to the next step of an animation that changes every `interval_ms`.
    fn untilStep(self: *Harness, interval_ms: u16) ?u32 {
        return ui_spinner.untilStep(interval_ms, std.Io.Clock.real.now(self.tui.io).toMilliseconds());
    }

    fn expectToast(self: *const Harness, kind: protocol.Notice.Kind, text: []const u8) !void {
        const toast = self.tui.toast orelse return error.TestUnexpectedResult;
        try testing.expectEqualStrings(text, toast.text);
        try testing.expectEqual(kind, toast.kind);
        for (self.tui.pane.feed.transcript.items.items) |item| try testing.expect(item != .notice);
    }

    fn setSession(self: *Harness, id: []const u8, cwd: []const u8) !void {
        const session = if (self.tui.session) |*value| value else return error.TestUnexpectedResult;
        const copy = try dupe(id);
        testing.allocator.free(session.id);
        session.id = copy;
        try self.apply(.{ .session_updated = .{ .cwd = try dupe(cwd) } });
        try testing.expectEqualStrings(id, session.id);
    }

    fn startRun(self: *Harness) !void {
        try self.runAgent(self.tui.rootId(), test_started_ms, "");
    }

    fn endTurn(self: *Harness) !void {
        try self.idleAgent(self.tui.rootId());
    }

    /// Reports that the agent `agent` runs since `started_ms`, with the
    /// activity `activity` when it is not empty.
    fn runAgent(self: *Harness, agent: []const u8, started_ms: i64, activity: []const u8) !void {
        var state: protocol.AgentState = .{ .started_ms = started_ms, .calls = self.tui.turnOf(agent).calls };
        if (activity.len > 0) state.activity = .{ .text = activity };
        try self.updateAgent(agent, state);
    }

    fn setActivity(self: *Harness, agent: []const u8, text: []const u8) !void {
        const agent_turn = self.tui.turnOf(agent);
        try self.updateAgent(agent, .{
            .started_ms = agent_turn.started_ms,
            .activity = if (text.len > 0) .{ .text = text } else null,
            .calls = agent_turn.calls,
        });
    }

    fn idleAgent(self: *Harness, agent: []const u8) !void {
        try self.updateAgent(agent, .{
            .ended = .{ .reason = .completed, .time = test_started_ms + 1 },
            .calls = self.tui.turnOf(agent).calls,
        });
    }

    /// Applies an `agent_updated` with the agent's current metadata and
    /// the turn state `state`.
    fn updateAgent(self: *Harness, id: []const u8, state: protocol.AgentState) !void {
        var agent: protocol.Agent = .{
            .id = id,
            .parent = "",
            .call_id = "",
            .name = "default",
            .title = "",
            .cwd = "",
        };
        if (self.tui.session) |session| agent.model = session.model;
        for (self.tui.agents.items) |known| {
            if (std.mem.eql(u8, known.id, id)) agent = known;
        }
        const snapshot = try owned.dupe(testing.allocator, protocol.AgentSnapshot{ .agent = agent, .state = state });
        try self.apply(.{ .agent_updated = snapshot });
    }

    fn allow(self: *Harness, names: []const []const u8) !void {
        const list = try testing.allocator.alloc(protocol.Available, names.len);
        for (names, list) |name, *action| action.* = .{ .name = try dupe(name), .label = try dupe(name) };
        try self.apply(.{ .actions = list });
    }

    /// The actions that the TUI asked the core to run, in order.
    fn ran(self: *Harness, arena: std.mem.Allocator) ![]const []const u8 {
        var names: std.ArrayList([]const u8) = .empty;
        for (self.sent.requests.items) |request| switch (request.method) {
            .action_run => |action| try names.append(arena, action.name),
            else => {},
        };
        return names.items;
    }

    fn deinit(self: *Harness) void {
        self.tui.deinit();
        self.sent.deinit();
        self.* = undefined;
    }

    fn apply(self: *Harness, message: protocol.Message) !void {
        try testing.expect(try self.tui.handle(.{ .core = .{ .message = message } }));
    }

    /// Shows the calls that wait for the show delay as if it had passed.
    fn showTools(self: *Harness) !void {
        for (self.tui.workspace.feeds.items) |feed| {
            for (feed.transcript.presented_tools.items) |tool| {
                if (tool.seen_ms) |seen| tool.seen_ms = seen - transcripts.ToolResult.show_delay_ms;
            }
        }
        try self.tui.armReveals();
    }

    /// Applies `message` as part of the subscription to `agent`.
    fn applyFor(self: *Harness, agent: []const u8, message: protocol.Message) !void {
        const owned_agent = dupe(agent) catch |err| {
            message.deinit(testing.allocator);
            return err;
        };
        try testing.expect(try self.tui.handle(.{ .core = .{ .agent = owned_agent, .message = message } }));
    }

    fn setKeys(self: *Harness, list: []const tui_options.KeyBinding) !void {
        const json = try std.json.Stringify.valueAlloc(testing.allocator, .{ .keys = list }, .{});
        defer testing.allocator.free(json);
        try self.tui.useOptions(json);
    }

    fn withKey(self: *Harness, oldest: bool, key_text: []const u8, action: ?[]const u8, args: []const u8) !void {
        const defaults = tui_options.default_keys;
        var list: [defaults.len + 1]tui_options.KeyBinding = undefined;
        const extra: tui_options.KeyBinding = .{ .key = key_text, .action = action, .args = args };
        if (oldest) {
            list[0] = extra;
            @memcpy(list[1..], &defaults);
        } else {
            @memcpy(list[0..defaults.len], &defaults);
            list[defaults.len] = extra;
        }
        try self.setKeys(&list);
    }

    fn setOptions(self: *Harness, json: []const u8) !void {
        try self.tui.useOptions(json);
        try self.tui.showChrome();
    }

    /// Answers the oldest request without a response.
    const Reply = union(enum) {
        /// The method of the request was done.
        ok,
        attach: protocol.Attached,
        action_options: actions.OptionsResult,
        err: protocol.Response.Error.Code,
    };

    /// Answers the oldest request without a response.
    fn respond(self: *Harness, reply: Reply) !void {
        const sent = self.sent.requests.items[self.answered];
        self.answered += 1;
        const outcome: protocol.Response.Outcome = switch (reply) {
            .ok => .{
                .result = if (sent.method == .action_run)
                    .{ .action_run = .{} }
                else
                    .done(sent.method),
            },
            .attach => |attached| .{ .result = .{ .attach = attached } },
            .action_options => |opts| .{ .result = .{ .action_options = opts } },
            .err => |code| .{ .err = .{ .code = code } },
        };
        try self.apply(.{ .response = .{ .id = sent.id, .outcome = outcome } });
    }

    fn key(self: *Harness, codepoint: u21) !void {
        try testing.expect(try self.tui.handle(.{ .key_press = .{ .codepoint = codepoint } }));
    }

    /// Checks the prompts submitted so far.
    fn expectSubmitted(self: *Harness, prompts: []const []const u8) !void {
        try testing.expectEqual(prompts.len, self.sent.count(.prompt_send));
        var index: usize = 0;
        for (self.sent.requests.items) |request| switch (request.method) {
            .prompt_send => |submit| {
                try testing.expectEqualStrings(prompts[index], submit.text);
                index += 1;
            },
            else => {},
        };
    }

    /// Applies queued events up to and including a tick.
    fn applyUntilTick(self: *Harness) !void {
        var watchdog: Watchdog = try .start(self.tui.io, &self.tui.loop.queue);
        defer watchdog.stop();
        while (true) {
            const event = try self.tui.loop.nextEvent();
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

fn ctrl(codepoint: u21) Event {
    return .{ .key_press = .{ .codepoint = codepoint, .mods = .{ .ctrl = true } } };
}

test "ctrl c interrupts a turn, else clears the prompt, else quits" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    var harness: Harness = undefined;
    try harness.init(testing.io);
    defer harness.deinit();
    const tui = harness.tui;

    try harness.startRun();
    try harness.allow(&.{"interrupt"});
    try tui.pane.editor.insert("draft");
    try testing.expect(try tui.handle(ctrl('c')));
    try testing.expectEqualDeep(@as([]const []const u8, &.{"interrupt"}), try harness.ran(arena_state.allocator()));
    try harness.respond(.ok);
    try testing.expectEqualStrings("draft", tui.pane.editor.slice());

    try harness.allow(&.{});
    try testing.expect(try tui.handle(ctrl('c')));
    try testing.expect(tui.pane.editor.isEmpty());
    try testing.expect(!try tui.handle(ctrl('c')));
    try testing.expectEqual(Tui.Outcome.quit, tui.outcome);
}

test "detach closes the TUI during a turn without a request to the core" {
    var harness: Harness = undefined;
    try harness.init(testing.io);
    defer harness.deinit();
    const tui = harness.tui;

    try harness.startRun();
    try harness.allow(&.{"interrupt"});
    try tui.pane.editor.insert("draft");
    const sent = harness.sent.requests.items.len;
    try testing.expect(try tui.handle(ctrl('s')));
    try testing.expect(!try tui.handle(.{ .key_press = .{ .codepoint = 'd' } }));
    try testing.expectEqual(Tui.Outcome.quit, tui.outcome);
    try testing.expectEqual(sent, harness.sent.requests.items.len);
}

test "esc interrupts active turn and otherwise goes to editor" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    var harness: Harness = undefined;
    try harness.init(testing.io);
    defer harness.deinit();

    try harness.key(vaxis.Key.escape);
    try testing.expectEqual(@as(usize, 0), harness.sent.count(.action_run));
    try harness.allow(&.{"interrupt"});
    try harness.key(vaxis.Key.escape);
    try testing.expectEqualDeep(@as([]const []const u8, &.{"interrupt"}), try harness.ran(arena_state.allocator()));
}

test "esc clears a selection before it interrupts" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    var harness: Harness = undefined;
    try harness.init(testing.io);
    defer harness.deinit();
    try harness.allow(&.{"interrupt"});
    harness.tui.pane.view.selection = .{
        .anchor = .{ .item = 0, .row = 0, .col = 0 },
        .head = .{ .item = 0, .row = 0, .col = 1 },
    };

    try harness.key(vaxis.Key.escape);
    try testing.expect(harness.tui.pane.view.selection == null);
    try testing.expectEqual(@as(usize, 0), harness.sent.count(.action_run));
    try harness.key(vaxis.Key.escape);
    try testing.expectEqualDeep(@as([]const []const u8, &.{"interrupt"}), try harness.ran(arena_state.allocator()));
}

test "enter submits, modified enter inserts newline and page/ctrl+o reach view" {
    var harness: Harness = undefined;
    try harness.init(testing.io);
    defer harness.deinit();
    const tui = harness.tui;

    try tui.pane.editor.insert("a");
    try testing.expect(try tui.handle(.{ .key_press = .{ .codepoint = vaxis.Key.enter, .mods = .{ .shift = true } } }));
    try testing.expect(try tui.handle(ctrl('j')));
    try tui.pane.editor.insert("b");
    try testing.expectEqualStrings("a\n\nb", tui.pane.editor.slice());
    try harness.key(vaxis.Key.enter);
    try harness.expectSubmitted(&.{"a\n\nb"});
    try testing.expect(!lastMethod(&harness).prompt_send.interrupt);
}

test "subscriptions beyond the limit of pending requests wait for a free slot" {
    var harness: Harness = undefined;
    try splitHarness(testing.io, &harness);
    defer harness.deinit();
    const tui = harness.tui;
    const capacity = pending_max;
    const subscribed = harness.sent.count(.subscribe);
    const replayed = harness.sent.count(.replay);
    var ids: [capacity][8]u8 = undefined;
    for (&ids, 0..) |*buffer, index| {
        try tui.openPane(try std.mem.print(buffer, "s/{d}", .{index + 10}), .tab);
        try testing.expect(tui.pending.items.len < capacity);
    }

    while (harness.answered < harness.sent.requests.items.len) try harness.respond(.ok);
    try testing.expectEqual(subscribed + capacity, harness.sent.count(.subscribe));
    try testing.expectEqual(replayed + capacity, harness.sent.count(.replay));
    try testing.expectEqual(0, tui.pending.items.len);
}

test "a pane on the root's /0 id shows the root's feed" {
    var harness: Harness = undefined;
    try harness.init(testing.io);
    defer harness.deinit();
    const tui = harness.tui;
    try harness.setSession("s", "/tmp");
    const root = tui.pane;
    const sent = harness.sent.requests.items.len;

    try tui.openPane("s/0", .vertical);
    try testing.expectEqual(root.feed, tui.pane.feed);
    try testing.expectEqual(1, tui.workspace.feeds.items.len);
    try testing.expectEqual(sent, harness.sent.requests.items.len);
}

test "messages for two agents go to their own panes" {
    var harness: Harness = undefined;
    try harness.init(testing.io);
    defer harness.deinit();
    const tui = harness.tui;
    try harness.setSession("s", "/tmp");
    const root = tui.pane;

    try tui.openPane("s/1", .vertical);
    const child = tui.pane;
    try testing.expect(child != root);
    const requests = harness.sent.requests.items;
    try testing.expectEqualStrings("s/1", requests[requests.len - 2].method.subscribe.agent.?);
    try testing.expectEqualStrings("s/1", requests[requests.len - 1].method.replay.agent);

    try harness.applyFor("s", .{ .user_message = .{ .text = try dupe("to the root"), .time = 0 } });
    try harness.applyFor("s/1", .{ .user_message = .{ .text = try dupe("to the child"), .time = 0 } });
    try testing.expectEqualStrings("to the root", root.feed.transcript.items.items[0].user.text);
    try testing.expectEqual(@as(usize, 1), root.feed.transcript.items.items.len);
    try testing.expectEqualStrings("to the child", child.feed.transcript.items.items[0].user.text);
    try testing.expectEqual(@as(usize, 1), child.feed.transcript.items.items.len);
}

test "an agent message label toggles the body and its arrow opens the sender" {
    var harness: Harness = undefined;
    try harness.init(testing.io);
    defer harness.deinit();
    const tui = harness.tui;
    try harness.setSession("s", "/tmp");
    try tui.showAgent(tui.pane, "s/1");
    try harness.applyFor("s/1", .{ .post = .{
        .text = try dupe("again"),
        .origin = .agent,
        .from_agent = try dupe("s"),
        .time = 0,
    } });
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var screen: Fixture = undefined;
    try screen.init(12, 40);
    defer screen.deinit();
    try tui.draw(screen.win);
    try testing.expect(std.mem.find(u8, try screen.row(0, arena), "From agent 0 ▸ ↗") != null);
    try testing.expect(std.mem.find(u8, try screen.row(1, arena), "again") == null);
    try testing.expect(std.mem.find(u8, try screen.row(2, arena), "again") == null);

    _ = try tui.handle(.{ .mouse = .{ .row = 0, .col = 30, .button = .none, .mods = .{}, .type = .motion } });
    try testing.expect(tui.mouse_shape != .pointer);
    try click(tui, 0, 30);
    try testing.expectEqualStrings("s/1", tui.agentOf(tui.pane.feed));

    _ = try tui.handle(.{ .mouse = .{ .row = 0, .col = 4, .button = .none, .mods = .{}, .type = .motion } });
    try testing.expectEqual(vaxis.Mouse.Shape.pointer, tui.mouse_shape);
    try click(tui, 0, 4);
    try testing.expectEqualStrings("s/1", tui.agentOf(tui.pane.feed));
    try tui.draw(screen.win);
    try testing.expect(std.mem.find(u8, try screen.row(0, arena), "From agent 0 ▾ ↗") != null);
    try testing.expect(std.mem.find(u8, try screen.row(2, arena), "again") != null);

    try testing.expectEqualStrings("↗", screen.win.readCell(17, 0).?.char.grapheme);
    _ = try tui.handle(.{ .mouse = .{ .row = 0, .col = 17, .button = .none, .mods = .{}, .type = .motion } });
    try testing.expectEqual(vaxis.Mouse.Shape.pointer, tui.mouse_shape);
    for ([_]vaxis.Mouse.Type{ .press, .release }) |kind| {
        const mouse: vaxis.Mouse = .{
            .row = 0,
            .col = 17,
            .button = .left,
            .mods = .{ .ctrl = true },
            .type = kind,
        };
        try testing.expect(try tui.handle(.{ .mouse = mouse }));
    }
    try testing.expectEqualStrings("s", tui.agentOf(tui.pane.feed));
}

/// Starts a call that runs the agent `s/1`, with the activity `activity`
/// while the agent runs when it is not empty.
fn startAgentCall(harness: *Harness, activity: []const u8, calls: u32) !void {
    const gpa = testing.allocator;
    try harness.setSession("s", "/tmp");
    try harness.apply(.{ .tool_call = .{
        .call_id = try dupe("c1"),
        .name = try dupe("agent"),
        .summary = try .init(gpa, &.{.{ .text = "look" }}),
    } });
    try harness.apply(.{ .agent_started = .{
        .agent = .{
            .id = try dupe("s/1"),
            .parent = try dupe("s"),
            .call_id = try dupe("c1"),
            .name = try dupe("default"),
            .title = try dupe("look"),
            .cwd = try dupe("/tmp"),
        },
        .state = .{ .calls = calls },
    } });
    if (activity.len > 0) try harness.runAgent("s/1", test_started_ms, activity);
}

/// The row and column of the first cell of `wanted` on the screen.
fn screenFind(screen: *Fixture, arena: std.mem.Allocator, wanted: []const u8) !?struct { row: u16, col: u16 } {
    for (0..screen.win.height) |row| {
        if (try screenFindIn(screen, arena, @intCast(row), wanted)) |col| return .{ .row = @intCast(row), .col = col };
    }
    return null;
}

/// The column of the first cell of `wanted` in screen row `row`.
fn screenFindIn(screen: *Fixture, arena: std.mem.Allocator, row: u16, wanted: []const u8) !?u16 {
    const text = try screen.row(row, arena);
    const at = std.mem.find(u8, text, wanted) orelse return null;
    return @intCast(try std.unicode.utf8CountCodepoints(text[0..at]));
}

fn screenHas(screen: *Fixture, arena: std.mem.Allocator, wanted: []const u8) !bool {
    for (0..screen.win.height) |row| {
        if (std.mem.find(u8, try screen.row(@intCast(row), arena), wanted) != null) return true;
    }
    return false;
}

test "an agent call row shows its agent's state, activity and calls as they change" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var harness: Harness = undefined;
    try harness.init(testing.io);
    defer harness.deinit();
    const tui = harness.tui;
    var screen: Fixture = undefined;
    try screen.init(12, 60);
    defer screen.deinit();

    try startAgentCall(&harness, "Reading src", 1);
    try harness.showTools();
    try tui.draw(screen.win);
    try testing.expect(try screenHas(&screen, arena, "Reading src \u{b7} 1 call"));

    try harness.apply(.{ .agent_updated = .{
        .agent = .{
            .id = try dupe("s/1"),
            .parent = try dupe("s"),
            .call_id = try dupe("c1"),
            .name = try dupe("default"),
            .title = try dupe("look"),
            .cwd = try dupe("/tmp"),
        },
        .state = .{ .calls = 3 },
    } });
    try harness.idleAgent("s/1");
    try tui.draw(screen.win);
    try testing.expect(try screenHas(&screen, arena, "idle \u{b7} 3 calls"));
    try testing.expect(!try screenHas(&screen, arena, "Reading src"));
}

test "o in transcript mode opens a pane on the agent of the focused agent call" {
    var harness: Harness = undefined;
    try harness.init(testing.io);
    defer harness.deinit();
    const tui = harness.tui;
    var screen: Fixture = undefined;
    try screen.init(12, 60);
    defer screen.deinit();

    try startAgentCall(&harness, "", 2);
    try harness.apply(.{ .tool_result = .{
        .call_id = try dupe("c1"),
        .is_error = false,
        .summary = try .init(testing.allocator, &.{}),
        .time = 0,
    } });
    try tui.draw(screen.win);

    try testing.expect(try tui.handle(ctrl('s')));
    try harness.key('t');
    try harness.key('o');
    try testing.expectEqual(2, tui.workspace.panes.items.len);
    try testing.expectEqualStrings("s/1", tui.agentOf(tui.pane.feed));
}

test "a prompt from a child agent's pane is submitted to that agent" {
    var harness: Harness = undefined;
    try harness.init(testing.io);
    defer harness.deinit();
    const tui = harness.tui;
    try harness.setSession("s", "/tmp");

    try tui.openPane("s/1", .vertical);
    try tui.pane.editor.insert("hi");
    try harness.key(vaxis.Key.enter);
    try harness.expectSubmitted(&.{"hi"});
    try testing.expectEqualStrings("s/1", lastMethod(&harness).prompt_send.agent);
}

test "a queued prompt moves into the transcript when it arrives again without queued" {
    var harness: Harness = undefined;
    try harness.init(testing.io);
    defer harness.deinit();
    const tui = harness.tui;

    try harness.apply(.{ .user_message = .{ .queue_ref = 1, .queued = true, .text = try dupe("first") } });
    try harness.apply(.{ .user_message = .{ .queue_ref = 2, .queued = true, .text = try dupe("second") } });
    try harness.apply(.{ .user_message = .{ .id = 2, .queue_ref = 2, .time = 0 } });

    try testing.expectEqual(1, tui.pane.feed.queued.items.len);
    try testing.expectEqualStrings("first", tui.pane.feed.queued.items[0].message.prompt.text);
    const items = tui.pane.feed.transcript.items.items;
    try testing.expectEqualStrings("second", items[items.len - 1].user.text);
}

test "the prompts in the transcript and the queue keep their images" {
    var harness: Harness = undefined;
    try harness.init(testing.io);
    defer harness.deinit();
    const tui = harness.tui;

    const old_att = try attachments.fromImages(testing.allocator, &.{
        .{ .media_type = "image/png", .data = "aGk=" },
    });
    try harness.apply(.{ .user_message = .{
        .text = try dupe("old"),
        .occurrences = old_att.occurrences,
        .payloads = old_att.payloads,
        .time = 0,
    } });
    const new_att = try attachments.fromImages(testing.allocator, &.{
        .{ .media_type = "image/png", .data = "aGk=" },
    });
    try harness.apply(.{ .user_message = .{
        .queue_ref = 1,
        .queued = true,
        .text = try dupe("new"),
        .occurrences = new_att.occurrences,
        .payloads = new_att.payloads,
    } });
    try testing.expectEqual(@as(usize, 1), tui.pane.feed.queued.items[0].message.prompt.imageCount());
    try harness.apply(.{ .user_message = .{ .id = 1, .queue_ref = 1, .time = 0 } });
    const items = tui.pane.feed.transcript.items.items;
    try testing.expectEqual(@as(usize, 1), items[items.len - 1].user.image_count);
    try testing.expectEqual(@as(usize, 0), items[items.len - 1].user.pictures.len);
}

test "a pasted image path becomes a marker and its image goes with the prompt" {
    var harness: Harness = undefined;
    try harness.init(testing.io);
    defer harness.deinit();
    const tui = harness.tui;
    try harness.setSession("s", "/tmp");
    var tmp: helpers.TempDir = try .init(testing.io);
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "shot.png", .data = "\x89PNG\r\n\x1a\n" });

    var buffer: [256]u8 = undefined;
    const pasted = try std.mem.print(&buffer, "\x1b[200~{s}/shot.png\x1b[201~", .{tmp.path()});
    try tui.pane.editor.insert("see ");
    try readTerminal(tui, &.{pasted});
    try testing.expectEqualStrings("see [image #1 png 1 KB]", tui.pane.editor.slice());

    try harness.key(vaxis.Key.enter);
    try harness.expectSubmitted(&.{"see [image #1 png 1 KB]"});
    const sent = lastMethod(&harness).prompt_send;
    try testing.expectEqual(@as(usize, 1), sent.attachments.len);
    try testing.expectEqualStrings("image/png", sent.attachments[0].kind.image.media_type);
    try testing.expectEqualStrings("iVBORw0KGgo=", sent.attachments[0].kind.image.data);
}

test "a draft stays in its pane when the focus moves" {
    var harness: Harness = undefined;
    try harness.init(testing.io);
    defer harness.deinit();
    const tui = harness.tui;
    try harness.setSession("s", "/tmp");
    const root = tui.pane;

    try root.editor.insert("root draft");
    try tui.openPane("s/1", .vertical);
    const child = tui.pane;
    try child.editor.insert("draft");
    try tui.focusPane(root);
    try testing.expectEqualStrings("root draft", tui.pane.editor.slice());
    try tui.focusPane(child);
    try testing.expectEqualStrings("draft", tui.pane.editor.slice());
    try harness.key(vaxis.Key.enter);
    try testing.expectEqualStrings("s/1", lastMethod(&harness).prompt_send.agent);
    try testing.expectEqualStrings("", child.editor.slice());
    try tui.closePane(child);
    try testing.expectEqual(root, tui.pane);
    try testing.expectEqualStrings("root draft", root.editor.slice());
    try harness.key(vaxis.Key.enter);
    try testing.expectEqualStrings("s", lastMethod(&harness).prompt_send.agent);
    try harness.expectSubmitted(&.{ "draft", "root draft" });
}

test "alt+enter submits with interrupt when editor has text, and triggers send_now when empty" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    var harness: Harness = undefined;
    try harness.init(testing.io);
    defer harness.deinit();
    const tui = harness.tui;

    // Non-empty editor submits with interrupt=true.
    try tui.pane.editor.insert("urgent");
    try testing.expect(try tui.handle(.{ .key_press = .{ .codepoint = vaxis.Key.enter, .mods = .{ .alt = true } } }));
    try harness.expectSubmitted(&.{"urgent"});
    try testing.expect(lastMethod(&harness).prompt_send.interrupt);

    // Empty editor falls through to the queued `send_now` action when available.
    try harness.allow(&.{"send_now"});
    try testing.expect(try tui.handle(.{ .key_press = .{ .codepoint = vaxis.Key.enter, .mods = .{ .alt = true } } }));
    try testing.expectEqualDeep(
        @as([]const []const u8, &.{"send_now"}),
        try harness.ran(arena_state.allocator()),
    );
}

test "core bindings replace prior ones and the newest that can run sends its action" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var harness: Harness = undefined;
    try harness.init(testing.io);
    defer harness.deinit();
    const tui = harness.tui;

    try harness.setKeys(&.{
        .{ .key = "ctrl+g", .action = "tui.pick_model" },
        .{ .key = "ctrl+g", .action = "mine.go" },
        .{ .key = "f5", .action = "mine.go", .args = "{\"n\":1}" },
        .{ .key = "ctrl+k", .action = "mine.go" },
    });

    // ctrl+c is bound no more, so it goes to the editor.
    try tui.pane.editor.insert("x");
    try testing.expect(try tui.handle(ctrl('c')));
    try testing.expectEqualStrings("x", tui.pane.editor.slice());

    try testing.expect(try tui.handle(ctrl('g')));
    try harness.allow(&.{"mine.go"});
    try testing.expect(try tui.handle(ctrl('g')));
    try testing.expect(try tui.handle(.{ .key_press = .{ .codepoint = vaxis.Key.f5 } }));
    try testing.expectEqualDeep(@as([]const []const u8, &.{ "mine.go", "mine.go" }), try harness.ran(arena));
    try testing.expectEqualStrings("{\"n\":1}", lastMethod(&harness).action_run.args.text);
}

fn dialogOpen(dialog: dialogs_ui.Dialog) !protocol.Message {
    return .{ .dialog_opened = try dialog.dupe(testing.allocator) };
}

/// A question that the user answers with text.
fn textQuestion(comptime value: []const u8) []const dialogs_ui.Question {
    return &.{.{ .options = &.{.{ .label = "", .input = .{ .value = value } }} }};
}

fn lastMethod(harness: *Harness) protocol.Request.Method {
    return harness.sent.requests.items[harness.sent.requests.items.len - 1].method;
}

test "an open dialog takes keys, replies to the core and closes itself" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    var harness: Harness = undefined;
    try harness.init(testing.io);
    defer harness.deinit();
    const tui = harness.tui;
    try tui.pane.editor.insert("draft");

    try harness.apply(try dialogOpen(.{ .id = 5, .questions = &.{.{
        .header = "Pick",
        .options = &.{ .{ .label = "one" }, .{ .label = "two" }, .{ .label = "three" }, .{ .label = "four" } },
    }} }));
    try testing.expect(try tui.handle(.{ .key_press = .{ .codepoint = 't', .text = "t" } }));

    // A key that the dialog has no use for still reaches the bindings.
    try testing.expect(try tui.handle(ctrl('o')));
    try testing.expectEqual(.collapsed, tui.pane.feed.transcript.tools);

    var screen: Fixture = undefined;
    try screen.init(16, 40);
    defer screen.deinit();
    try tui.draw(screen.win);
    var found = false;
    for (0..16) |row| {
        const text = try screen.row(@intCast(row), arena_state.allocator());
        found = found or std.mem.find(u8, text, "\u{2500} ? Pick ") != null;
    }
    try testing.expect(found);

    try harness.key(vaxis.Key.enter);
    const replied = lastMethod(&harness).dialog_reply;
    try testing.expectEqual(@as(u32, 5), replied.id);
    try testing.expectEqual(@as(u32, 1), replied.answer.first().?.index);
    try harness.respond(.ok);
    try testing.expect(tui.dialogs.isEmpty());
    try testing.expectEqualStrings("draft", tui.pane.editor.slice());

    try harness.apply(try dialogOpen(.{ .id = 6, .questions = textQuestion("") }));
    try harness.key(vaxis.Key.escape);
    try testing.expectEqual(dialogs_ui.Answer.cancel, lastMethod(&harness).dialog_reply.answer);
    try harness.respond(.ok);
    try testing.expect(tui.dialogs.isEmpty());
    try testing.expect(try tui.handle(.{ .key_press = .{ .codepoint = '!', .text = "!" } }));
    try testing.expectEqualStrings("draft!", tui.pane.editor.slice());
}

test "docked core dialogs keep transcript mouse active while modal pickers block it" {
    var harness: Harness = undefined;
    try harness.init(testing.io);
    defer harness.deinit();
    const tui = harness.tui;
    try tui.pane.editor.insert("draft");
    for (0..20) |_| try appendTool(tui);

    try harness.apply(try dialogOpen(.{ .id = 5, .questions = textQuestion("x") }));
    try readTerminal(tui, &.{"\x1b[200~one\rtwo\x1b[201~"});
    try testing.expectEqualStrings("xone", tui.dialogs.open.items[0].asked[0].texts[0].slice());
    try testing.expectEqualStrings("draft", tui.pane.editor.slice());

    try testing.expect(try tui.handle(.{ .key_press = .{ .codepoint = vaxis.Key.enter, .mods = .{ .shift = true } } }));
    try testing.expectEqualStrings("draft", tui.pane.editor.slice());
    try harness.expectSubmitted(&.{});

    var screen: Fixture = undefined;
    try screen.init(20, 50);
    defer screen.deinit();
    try tui.draw(screen.win);
    try testing.expect(
        try tui.handle(.{ .mouse = .{ .col = 2, .row = 0, .button = .wheel_up, .mods = .{}, .type = .press } }),
    );
    try testing.expect(!tui.pane.view.follow);

    try tui.dialogs.show(try (dialog_view.Dialog{
        .id = 9,
        .questions = &.{.{ .header = "Model", .options = &.{.{ .label = "a" }} }},
    }).dupe(testing.allocator), .action_param);
    try tui.draw(screen.win);
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const option = try screenFind(&screen, arena, "\u{203a} a") orelse return error.TestUnexpectedResult;
    _ = try tui.handle(.{ .mouse = .{
        .col = @intCast(option.col + 2),
        .row = @intCast(option.row),
        .button = .none,
        .mods = .{},
        .type = .motion,
    } });
    try testing.expectEqual(vaxis.Mouse.Shape.pointer, tui.mouse_shape);
    const modal_scroll = tui.pane.view.bars.scroll_view.scroll;
    try testing.expect(
        try tui.handle(.{ .mouse = .{ .col = 2, .row = 0, .button = .wheel_down, .mods = .{}, .type = .press } }),
    );
    try testing.expectEqualDeep(modal_scroll, tui.pane.view.bars.scroll_view.scroll);
    try testing.expect(
        try tui.handle(.{ .mouse = .{ .col = 2, .row = 0, .button = .left, .mods = .{}, .type = .press } }),
    );
    try testing.expect(!tui.pane.feed.transcript.items.items[0].tool.open);
}

test "open modal dialogs block global bindings except allowlisted TUI actions" {
    var harness: Harness = undefined;
    try harness.init(testing.io);
    defer harness.deinit();
    const tui = harness.tui;
    try appendTool(tui);

    try harness.withKey(false, "ctrl+g", "mine.go", "");
    try harness.apply(try dialogOpen(.{ .id = 5, .questions = textQuestion("x") }));

    // Global Lua binding and restart are blocked while the dialog is open.
    try testing.expect(try tui.handle(ctrl('g')));
    try testing.expectEqual(0, harness.sent.count(.action_run));
    try testing.expect(try tui.handle(restart_key));
    try testing.expectEqual(0, harness.sent.count(.restart));

    // Quit on an unbound-by-dialog key is also blocked while a dialog is open.
    try harness.withKey(false, "ctrl+q", "tui.quit", "");
    try testing.expect(try tui.handle(ctrl('q')));

    // Allowlisted view inspection and suspend actions still work.
    try testing.expect(!tui.pane.feed.transcript.items.items[0].tool.open);
    try testing.expect(try tui.handle(ctrl('o')));
    try testing.expect(try tui.handle(ctrl('o')));
    try testing.expect(tui.pane.feed.transcript.items.items[0].tool.open);
    try testing.expectEqual(KeyResult.@"suspend", try tui.pressKey(.{ .codepoint = 'z', .mods = .{ .ctrl = true } }));
}

test "a paste routes to the open dialog and keeps only the first line" {
    var harness: Harness = undefined;
    try harness.init(testing.io);
    defer harness.deinit();
    const tui = harness.tui;
    try tui.pane.editor.insert("draft");

    try harness.apply(try dialogOpen(.{ .id = 5, .questions = textQuestion("") }));
    try readTerminal(tui, &.{"\x1b[200~one\rtwo\x1b[201~"});
    try testing.expectEqualStrings("one", tui.dialogs.open.items[0].asked[0].texts[0].slice());
    try testing.expectEqualStrings("draft", tui.pane.editor.slice());
    try harness.apply(.{ .dialog_closed = 5 });

    try harness.apply(try dialogOpen(.{
        .id = 6,
        .questions = &.{.{ .options = &.{ .{ .label = "a" }, .{ .label = "b" } }, .selected = &.{1} }},
    }));
    try readTerminal(tui, &.{"\x1b[200~\rb\x1b[201~"});
    const list = tui.dialogs.open.items[0].asked[0];
    try testing.expectEqual(@as(u32, 1), list.selected);
    try testing.expectEqualStrings("", list.filter.slice());
    try harness.apply(.{ .dialog_closed = 6 });
    try testing.expect(tui.dialogs.isEmpty());
}

test "ctrl+l opens the model picker, which sets the model it picks" {
    var harness: Harness = undefined;
    try harness.init(testing.io);
    defer harness.deinit();
    const tui = harness.tui;
    const gpa = testing.allocator;
    const choices = try gpa.alloc(protocol.Session.Choice, 2);
    choices[0] = .{ .name = try dupe("fake/a") };
    choices[1] = .{ .name = try dupe("fake/b") };
    tui.session.?.models = choices;
    try harness.apply(.{ .selection = .{ .agent = try dupe(""), .model = try dupe("fake/a"), .level = null } });

    const sent = harness.sent.requests.items.len;
    try testing.expect(try tui.handle(ctrl('l')));
    try testing.expectEqual(sent, harness.sent.requests.items.len);
    try testing.expectEqual(@as(u32, 0), tui.dialogs.open.items[0].asked[0].selected);
    try harness.key(vaxis.Key.down);
    try harness.key(vaxis.Key.enter);
    try testing.expectEqualStrings("fake/b", lastMethod(&harness).agent_update.model.?);
    try harness.respond(.ok);
    try testing.expect(tui.dialogs.isEmpty());

    // A second ctrl+l does not stack a duplicate picker, and a models update closes it.
    try testing.expect(try tui.handle(ctrl('l')));
    try testing.expect(try tui.handle(ctrl('l')));
    try testing.expectEqual(@as(usize, 1), tui.dialogs.open.items.len);
    const updated = try gpa.alloc(protocol.Session.Choice, 1);
    updated[0] = .{ .name = try dupe("fake/c") };
    try harness.apply(.{ .models = updated });
    try testing.expect(tui.dialogs.isEmpty());

    // A core dialog on top of the picker closes by its id.
    try testing.expect(try tui.handle(ctrl('l')));
    try harness.apply(try dialogOpen(.{ .id = 9, .questions = textQuestion("") }));
    try harness.apply(.{ .dialog_closed = 9 });
    try testing.expectEqual(dialog_view.Source.action_param, tui.dialogs.focused().?.source);
    try harness.key(vaxis.Key.escape);
    try testing.expect(tui.dialogs.isEmpty());
    try testing.expectEqual(sent + 1, harness.sent.requests.items.len);
}

fn typeFilter(tui: *Tui, text: []const u8) !void {
    for (text) |ch| {
        const buf = [_]u8{ch};
        try testing.expect(try tui.handle(.{ .key_press = .{ .codepoint = ch, .text = &buf } }));
    }
}

const palette_key: Event = .{ .key_press = .{ .codepoint = 'p', .mods = .{ .ctrl = true, .shift = true } } };

test "an agent call row shows the agent's own dialog while it is open" {
    var harness: Harness = undefined;
    try harness.init(testing.io);
    defer harness.deinit();
    const tui = harness.tui;
    try startAgentCall(&harness, "Reading", 0);
    const call = tui.pane.feed.transcript.items.items[0].tool;
    try testing.expectEqualStrings("Reading", call.agent_line);

    try harness.apply(try dialogOpen(.{ .id = 1, .agent = "s/1", .activity = "Approve plan", .questions = &.{} }));
    try testing.expectEqualStrings("Approve plan", call.agent_line);
    try harness.apply(.{ .dialog_closed = 1 });
    try testing.expectEqualStrings("Reading", call.agent_line);
}

test "a dialog without an agent marks no agent as waiting" {
    var harness: Harness = undefined;
    try harness.init(testing.io);
    defer harness.deinit();
    const tui = harness.tui;
    try startAgentCall(&harness, "Reading", 0);

    try harness.apply(try dialogOpen(.{ .id = 1, .activity = "Pick one", .questions = &.{} }));
    try testing.expectEqualStrings("Reading", tui.pane.feed.transcript.items.items[0].tool.agent_line);
    try testing.expectEqual(null, tui.waitingOn("s"));
    try testing.expectEqual(null, tui.waitingOn("s/1"));
}

test "Switch agent lists agents and switches the focused pane's feed" {
    var harness: Harness = undefined;
    try harness.init(testing.io);
    defer harness.deinit();
    const tui = harness.tui;
    try harness.setSession("s", "/tmp");
    const root = tui.pane;

    // Splitting works even before any child agents exist, sharing the current agent's feed.
    try testing.expect(try tui.handle(ctrl('s')));
    try harness.key('v');
    try testing.expectEqual(2, tui.workspace.panes.items.len);
    try testing.expectEqual(root.feed, tui.pane.feed);
    try testing.expect(try tui.handle(ctrl('s')));
    try harness.key('q');
    try testing.expectEqual(1, tui.workspace.panes.items.len);

    try testing.expect(try tui.handle(palette_key));
    for (tui.dialogs.top().?.dialog.questions[0].options) |item| {
        try testing.expect(!std.mem.eql(u8, item.label, "Switch agent"));
    }
    try harness.key(vaxis.Key.escape);
    try harness.apply(.{ .agent_started = .{
        .agent = .{
            .id = try dupe("s"),
            .call_id = try dupe(""),
            .parent = try dupe(""),
            .name = try dupe("default"),
            .title = try dupe("main"),
            .cwd = try dupe(""),
        },
        .state = .{ .active_ms = 1_000 },
    } });
    try harness.apply(.{ .agent_started = .{
        .agent = .{
            .id = try dupe("s/1"),
            .call_id = try dupe("x"),
            .parent = try dupe("s"),
            .name = try dupe("default"),
            .title = try dupe("look"),
            .cwd = try dupe("/work"),
        },
        .state = .{ .active_ms = 5_000 },
    } });
    try harness.apply(.{ .agent_started = .{
        .agent = .{
            .id = try dupe("s/2"),
            .call_id = try dupe("s/1/y"),
            .parent = try dupe("s/1"),
            .name = try dupe("reviewer"),
            .title = try dupe("check the diff"),
            .cwd = try dupe("/work"),
        },
        .state = .{ .active_ms = 2_000 },
    } });
    try harness.runAgent("s/2", 2_000, "Reading src");

    // Open a split pane (on root), then switch that pane to "check the diff".
    try testing.expect(try tui.handle(ctrl('s')));
    try harness.key('v');
    try testing.expectEqual(2, tui.workspace.panes.items.len);
    try testing.expect(try tui.handle(palette_key));
    try typeFilter(tui, "switch agent");
    try harness.key(vaxis.Key.enter);
    try testing.expectEqual(dialog_view.Source.agent_picker, tui.dialogs.focused().?.source);
    const items = tui.dialogs.top().?.dialog.questions[0].options;
    try testing.expectEqual(3, items.len);
    try testing.expectEqualStrings("check the diff", items[0].label);
    try testing.expectEqualStrings("#2 \u{00b7} reviewer \u{00b7} Reading src", items[0].detail);
    try testing.expectEqualStrings("running", items[0].hint);
    try testing.expectEqualStrings("main", items[1].label);
    try testing.expectStringStartsWith(items[1].detail, "root \u{00b7} default \u{00b7} ");
    try testing.expectEqualStrings("current", items[1].hint);
    try testing.expectEqualStrings("look", items[2].label);
    try testing.expectStringStartsWith(items[2].detail, "#1 \u{00b7} default \u{00b7} ");
    try testing.expectEqualStrings("idle", items[2].hint);
    try typeFilter(tui, "diff");
    try harness.key(vaxis.Key.enter);
    try testing.expect(tui.dialogs.isEmpty());
    try testing.expectEqual(2, tui.workspace.panes.items.len);
    try testing.expectEqualStrings("s/2", tui.agentOf(tui.pane.feed));
    try testing.expectEqualStrings("s/2", lastMethod(&harness).replay.agent);

    // Switching back to "main" unsubscribes from "s/2" and reuses root's feed.
    try testing.expect(try tui.handle(ctrl('s')));
    try harness.key('a');
    try typeFilter(tui, "main");
    try harness.key(vaxis.Key.enter);
    try testing.expect(tui.pane != root);
    try testing.expectEqual(root.feed, tui.pane.feed);
    try testing.expectEqual(2, tui.workspace.panes.items.len);
    try testing.expectEqualStrings("s/2", lastMethod(&harness).unsubscribe.?);
}

test "two panes on one agent show the same messages and keep their own draft and scroll" {
    var harness: Harness = undefined;
    try harness.init(testing.io);
    defer harness.deinit();
    const tui = harness.tui;
    try harness.setSession("s", "/tmp");
    try tui.openPane("s/1", .vertical);
    const first = tui.pane;
    const sent = harness.sent.requests.items.len;
    try tui.openPane("s/1", .vertical);
    const second = tui.pane;
    try testing.expectEqual(sent, harness.sent.requests.items.len);

    try harness.applyFor("s/1", .{ .user_message = .{ .text = try dupe("both"), .time = 0 } });
    try testing.expectEqual(first.feed, second.feed);
    try testing.expectEqualStrings("both", second.feed.transcript.items.items[0].user.text);

    try second.editor.insert("draft");
    second.view.scrollUp(3);
    try testing.expectEqualStrings("", first.editor.slice());
    try testing.expect(first.view.follow);
    try testing.expect(!second.view.follow);

    try testing.expect(try tui.handle(palette_key));
    try typeFilter(tui, "close pane");
    try harness.key(vaxis.Key.enter);
    try testing.expectEqual(sent, harness.sent.requests.items.len);
    try testing.expectEqual(first, tui.pane);
    try testing.expect(try tui.handle(palette_key));
    try typeFilter(tui, "close pane");
    try harness.key(vaxis.Key.enter);
    try testing.expectEqualStrings("s/1", lastMethod(&harness).unsubscribe.?);
}

test "Close pane unsubscribes from its agent and the last pane stays open" {
    var harness: Harness = undefined;
    try harness.init(testing.io);
    defer harness.deinit();
    const tui = harness.tui;
    try harness.setSession("s", "/tmp");
    const root = tui.pane;

    try testing.expect(try tui.handle(palette_key));
    for (tui.dialogs.top().?.dialog.questions[0].options) |item| {
        try testing.expect(!std.mem.eql(u8, item.label, "Close pane"));
    }
    try harness.key(vaxis.Key.escape);

    try tui.openPane("s/1", .vertical);
    try testing.expect(try tui.handle(palette_key));
    try typeFilter(tui, "close pane");
    try harness.key(vaxis.Key.enter);
    try testing.expectEqualStrings("s/1", lastMethod(&harness).unsubscribe.?);
    try testing.expectEqual(root, tui.pane);
    try testing.expectEqual(1, tui.workspace.panes.items.len);

    try harness.applyFor("s/1", .{ .user_message = .{ .text = try dupe("late"), .time = 0 } });
    try testing.expectEqual(0, root.feed.transcript.items.items.len);
}

test "a pane's bar names its agent by its id once the core ends" {
    var harness: Harness = undefined;
    try splitHarness(testing.io, &harness);
    defer harness.deinit();
    const tui = harness.tui;

    try tui.openPane("s/1", .vertical);
    const one = tui.pane;
    try tui.openPane("s/2", .vertical);
    const two = tui.pane;
    try testing.expectEqualStrings("one", one.bar[0][0].text);
    try testing.expectEqualStrings("two", two.bar[0][0].text);

    try testing.expect(!try tui.handle(.{ .core_ended = try dupe("") }));
    try testing.expectEqualStrings("s/1", one.bar[0][0].text);
    try testing.expectEqualStrings("s/2", two.bar[0][0].text);
}

test "a pane's bar shows the agent name and elapsed time while running, and paneBarState tracks jobs" {
    var harness: Harness = undefined;
    try splitHarness(testing.io, &harness);
    defer harness.deinit();
    const tui = harness.tui;

    try tui.openPane("s/1", .vertical);
    const one = tui.pane;
    try harness.apply(.{ .job_started = try makeAgentJob(testing.allocator, "s/1", "s/7", "c1", "bash", "work", 10) });
    try testing.expectEqual(Screen.PaneBarState.jobs, tui.paneBarState(one.feed));
    try testing.expectEqualStrings("default", one.bar[1][0].text);

    try harness.apply(.{ .job_ended = .{ .id = try dupe("s/7"), .status = .completed, .ended_ms = 20 } });
    try testing.expectEqual(Screen.PaneBarState.idle, tui.paneBarState(one.feed));
}

/// A harness with session "s", a 24 by 80 terminal and child agents "s/1"
/// and "s/2".
fn splitHarness(io: std.Io, harness: *Harness) !void {
    try harness.init(io);
    errdefer harness.deinit();
    harness.tui.height = 24;
    try harness.setSession("s", "/tmp");
    for ([_][]const u8{ "s/1", "s/2" }, [_][]const u8{ "one", "two" }) |id, title| {
        try harness.apply(.{ .agent_started = .{
            .agent = .{
                .id = try dupe(id),
                .call_id = try dupe(""),
                .parent = try dupe("s"),
                .name = try dupe("default"),
                .title = try dupe(title),
                .cwd = try dupe(""),
            },
        } });
    }
}

/// Opens a pane with `ctrl+s` then `key`, then switches it to the agent titled `title`.
fn splitWith(harness: *Harness, key: u21, title: []const u8) !void {
    try testing.expect(try harness.tui.handle(ctrl('s')));
    try harness.key(key);
    try testing.expect(try harness.tui.handle(ctrl('s')));
    try harness.key('a');
    try testing.expectEqual(dialog_view.Source.agent_picker, harness.tui.dialogs.focused().?.source);
    try typeFilter(harness.tui, title);
    try harness.key(vaxis.Key.enter);
}

fn rectOf(tui: *Tui, pane: *const Pane) !layout.Rect {
    const placed = try tui.placement(testing.allocator);
    defer testing.allocator.free(placed);
    for (placed) |entry| if (entry.leaf == pane) return entry.rect;
    return error.TestUnexpectedResult;
}

test "ctrl+s v opens an agent beside the focused pane and ctrl+s s below it" {
    var harness: Harness = undefined;
    try splitHarness(testing.io, &harness);
    defer harness.deinit();
    const tui = harness.tui;
    const root = tui.pane;

    try splitWith(&harness, 'v', "one");
    const one = tui.pane;
    try testing.expectEqualStrings("s/1", tui.agentOf(one.feed));
    try testing.expectEqual(layout.Rect{ .x = 0, .y = 0, .width = 40, .height = 24 }, try rectOf(tui, root));
    try testing.expectEqual(layout.Rect{ .x = 41, .y = 0, .width = 39, .height = 24 }, try rectOf(tui, one));

    try splitWith(&harness, 's', "two");
    const two = tui.pane;
    try testing.expectEqual(layout.Rect{ .x = 41, .y = 0, .width = 39, .height = 12 }, try rectOf(tui, one));
    try testing.expectEqual(layout.Rect{ .x = 41, .y = 12, .width = 39, .height = 12 }, try rectOf(tui, two));
}

test "ctrl+s with a direction or w moves the focus between panes" {
    var harness: Harness = undefined;
    try splitHarness(testing.io, &harness);
    defer harness.deinit();
    const tui = harness.tui;
    const root = tui.pane;
    try splitWith(&harness, 'v', "one");
    const one = tui.pane;
    try splitWith(&harness, 's', "two");
    const two = tui.pane;

    try testing.expect(try tui.handle(ctrl('s')));
    try harness.key('k');
    try testing.expectEqual(one, tui.pane);
    try testing.expect(try tui.handle(ctrl('s')));
    try harness.key('h');
    try testing.expectEqual(root, tui.pane);
    try testing.expect(try tui.handle(ctrl('s')));
    try harness.key(vaxis.Key.right);
    try testing.expectEqual(one, tui.pane);
    try testing.expect(try tui.handle(ctrl('s')));
    try harness.key('w');
    try testing.expectEqual(two, tui.pane);
    try testing.expect(try tui.handle(ctrl('s')));
    try harness.key('w');
    try testing.expectEqual(root, tui.pane);

    try testing.expect(try tui.handle(ctrl('s')));
    try testing.expect(try tui.handle(.{ .key_press = .{ .codepoint = '?', .text = "?" } }));
    var labels: std.StringHashMapUnmanaged([]const u8) = .empty;
    defer labels.deinit(testing.allocator);
    for (tui.screen.key_hints) |hint| try labels.put(testing.allocator, hint.key, hint.label);
    try testing.expectEqualStrings("Focus left", labels.get("h").?);
    try testing.expectEqualStrings("Focus next", labels.get("w").?);
    try testing.expectEqualStrings("Split right", labels.get("v").?);
    try testing.expectEqualStrings("Split below", labels.get("s").?);
}

test "ctrl+s q closes the focused pane and ctrl+s o closes the others" {
    var harness: Harness = undefined;
    try splitHarness(testing.io, &harness);
    defer harness.deinit();
    const tui = harness.tui;
    const root = tui.pane;
    try splitWith(&harness, 'v', "one");
    try splitWith(&harness, 's', "two");

    try testing.expect(try tui.handle(ctrl('s')));
    try harness.key('q');
    try testing.expectEqual(2, tui.workspace.panes.items.len);
    try testing.expectEqual(layout.Rect{ .x = 41, .y = 0, .width = 39, .height = 24 }, try rectOf(tui, tui.pane));

    try testing.expect(try tui.handle(ctrl('s')));
    try harness.key('h');
    try testing.expect(try tui.handle(ctrl('s')));
    try harness.key('o');
    try testing.expectEqual(1, tui.workspace.panes.items.len);
    try testing.expectEqual(root, tui.pane);
    try testing.expectEqual(layout.Rect{ .x = 0, .y = 0, .width = 80, .height = 24 }, try rectOf(tui, root));
}

test "ctrl+s z shows the focused pane alone until pressed again" {
    var harness: Harness = undefined;
    try splitHarness(testing.io, &harness);
    defer harness.deinit();
    const tui = harness.tui;
    try splitWith(&harness, 'v', "one");
    const one = tui.pane;

    try testing.expect(try tui.handle(ctrl('s')));
    try harness.key('z');
    const zoomed = try tui.placement(testing.allocator);
    defer testing.allocator.free(zoomed);
    try testing.expectEqual(1, zoomed.len);
    try testing.expectEqual(one, zoomed[0].leaf);
    try testing.expectEqual(layout.Rect{ .x = 0, .y = 0, .width = 80, .height = 24 }, zoomed[0].rect);

    try testing.expect(try tui.handle(ctrl('s')));
    try harness.key('z');
    const shown = try tui.placement(testing.allocator);
    defer testing.allocator.free(shown);
    try testing.expectEqual(2, shown.len);
}

test "clicking pane-bar zoom and close buttons toggles zoom and closes the clicked pane" {
    var harness: Harness = undefined;
    try splitHarness(testing.io, &harness);
    defer harness.deinit();
    const tui = harness.tui;
    const root = tui.pane;
    try splitWith(&harness, 'v', "one");
    const one = tui.pane;
    try testing.expectEqual(one, tui.pane);

    var screen: Fixture = undefined;
    try screen.init(24, 80);
    defer screen.deinit();
    try tui.draw(screen.win);

    var one_info: ?Screen.PaneButton = null;
    for (tui.screen.pane_buttons) |btn| {
        if (btn.pane_index == 1 and btn.action == .info) one_info = btn;
    }
    const info_btn = one_info.?;
    const sent_before = harness.sent.requests.items.len;
    try testing.expect(try tui.handle(.{ .mouse = .{
        .col = @intCast(info_btn.col),
        .row = @intCast(info_btn.row),
        .button = .left,
        .type = .press,
        .mods = .{},
    } }));
    try testing.expectEqual(sent_before + 1, harness.sent.requests.items.len);
    const info_req = harness.sent.requests.items[sent_before].method.status;
    try testing.expect(info_req.details);
    try testing.expect(info_req.usage);
    try testing.expectEqualStrings(tui.agentOf(one.feed), info_req.agent.?);

    var root_zoom: ?Screen.PaneButton = null;
    for (tui.screen.pane_buttons) |btn| {
        if (btn.pane_index == 0 and btn.action == .zoom) root_zoom = btn;
    }
    const zoom_btn = root_zoom.?;
    try testing.expect(try tui.handle(.{ .mouse = .{
        .col = @intCast(zoom_btn.col),
        .row = @intCast(zoom_btn.row),
        .button = .left,
        .type = .press,
        .mods = .{},
    } }));
    try testing.expectEqual(root, tui.pane);
    try testing.expect(tui.currentTab().zoomed);

    try tui.draw(screen.win);
    var unzoom_btn: ?Screen.PaneButton = null;
    for (tui.screen.pane_buttons) |btn| {
        if (btn.action == .zoom) unzoom_btn = btn;
    }
    const uz = unzoom_btn.?;
    try testing.expect(try tui.handle(.{ .mouse = .{
        .col = @intCast(uz.col),
        .row = @intCast(uz.row),
        .button = .left,
        .type = .press,
        .mods = .{},
    } }));
    try testing.expect(!tui.currentTab().zoomed);

    try tui.draw(screen.win);
    var close_one: ?Screen.PaneButton = null;
    for (tui.screen.pane_buttons) |btn| {
        if (btn.pane_index == 1 and btn.action == .close) close_one = btn;
    }
    const close_btn = close_one.?;
    try testing.expect(try tui.handle(.{ .mouse = .{
        .col = @intCast(close_btn.col),
        .row = @intCast(close_btn.row),
        .button = .left,
        .type = .press,
        .mods = .{},
    } }));
    try testing.expectEqual(@as(usize, 1), tui.workspace.panes.items.len);
    try testing.expectEqual(root, tui.pane);
}

test "a click focuses the pane under the pointer and the wheel scrolls it in place" {
    var harness: Harness = undefined;
    try splitHarness(testing.io, &harness);
    defer harness.deinit();
    const tui = harness.tui;
    const root = tui.pane;
    try splitWith(&harness, 'v', "one");
    const one = tui.pane;
    for (0..60) |index| {
        const text = try testing.allocator.print("line {d}", .{index});
        defer testing.allocator.free(text);
        try tui.note(root.feed, .info, text);
    }
    var screen: Fixture = undefined;
    try screen.init(24, 80);
    defer screen.deinit();
    try tui.draw(screen.win);

    const wheel: vaxis.Mouse = .{ .col = 5, .row = 5, .button = .wheel_up, .mods = .{}, .type = .press };
    try testing.expect(try tui.handle(.{ .mouse = wheel }));
    try testing.expectEqual(one, tui.pane);
    try testing.expect(!root.view.follow);
    try testing.expect(one.view.follow);

    try click(tui, 5, 5);
    try testing.expectEqual(root, tui.pane);
}

test "a split that leaves a pane too small is refused with a toast" {
    var harness: Harness = undefined;
    try splitHarness(testing.io, &harness);
    defer harness.deinit();
    const tui = harness.tui;
    tui.width = 30;
    const root = tui.pane;

    try testing.expect(try tui.handle(ctrl('s')));
    try harness.key('v');
    try testing.expectEqual(1, tui.workspace.panes.items.len);
    try testing.expectEqual(root, tui.pane);
    try harness.expectToast(.err, "The screen has no room for another pane there");
}

test "opening a pane leaves every pane open or freed once after an error" {
    var harness: Harness = undefined;
    try splitHarness(testing.io, &harness);
    defer harness.deinit();
    const tui = harness.tui;

    for ([_]Tui.Split{ .vertical, .tab }) |split| {
        defer Workspace.place_tw.reset();
        Workspace.place_tw.errorAlways(.fits, error.OutOfMemory);
        try testing.expectError(error.OutOfMemory, tui.openPane("s/1", split));
        try Workspace.place_tw.end(.reset);
        try testing.expectEqual(1, tui.workspace.panes.items.len);
        try testing.expectEqual(1, tui.workspace.feeds.items.len);
        try testing.expectEqual(1, tui.workspace.tabs.items.len);
        try testing.expectEqual(1, tui.currentTab().layout.count());
    }
    {
        defer Tui.open_pane_tw.reset();
        Tui.open_pane_tw.errorAlways(.focus, error.OutOfMemory);
        try testing.expectError(error.OutOfMemory, tui.openPane("s/1", .vertical));
        try Tui.open_pane_tw.end(.reset);
        try testing.expectEqual(2, tui.workspace.panes.items.len);
        try testing.expectEqual(2, tui.currentTab().layout.count());
    }
    {
        tui.width = 30;
        defer Tui.open_pane_tw.reset();
        Tui.open_pane_tw.errorAlways(.notify_refused, error.OutOfMemory);
        try testing.expectError(error.OutOfMemory, tui.openPane("s/2", .vertical));
        try Tui.open_pane_tw.end(.reset);
        try testing.expectEqual(2, tui.workspace.panes.items.len);
        try testing.expectEqual(2, tui.workspace.feeds.items.len);
    }
}

/// Presses `ctrl+s` then `key`.
fn prefixed(harness: *Harness, key: u21) !void {
    try testing.expect(try harness.tui.handle(ctrl('s')));
    try harness.key(key);
}

test "ctrl+s c opens an agent in a new tab after the current one" {
    var harness: Harness = undefined;
    try splitHarness(testing.io, &harness);
    defer harness.deinit();
    const tui = harness.tui;
    const root = tui.pane;

    try splitWith(&harness, 'c', "one");
    try testing.expectEqual(2, tui.workspace.tabs.items.len);
    try testing.expectEqual(1, tui.workspace.tab);
    try testing.expectEqualStrings("s/1", tui.agentOf(tui.pane.feed));
    try testing.expectEqual(
        layout.Rect{ .x = 0, .y = Screen.tab_bar_rows, .width = 80, .height = 24 - Screen.tab_bar_rows },
        try rectOf(tui, tui.pane),
    );

    try prefixed(&harness, 'p');
    try splitWith(&harness, 'c', "two");
    try testing.expectEqual(3, tui.workspace.tabs.items.len);
    try testing.expectEqual(1, tui.workspace.tab);
    try testing.expectEqualStrings("s/2", tui.agentOf(tui.pane.feed));
    try testing.expectEqual(root, tui.workspace.tabs.items[0].pane);
}

test "switching tabs keeps each tab's splits and focus" {
    var harness: Harness = undefined;
    try splitHarness(testing.io, &harness);
    defer harness.deinit();
    const tui = harness.tui;
    const root = tui.pane;
    try splitWith(&harness, 'v', "one");
    try prefixed(&harness, 'h');
    try splitWith(&harness, 'c', "two");
    const two = tui.pane;

    try prefixed(&harness, 'n');
    try testing.expectEqual(0, tui.workspace.tab);
    try testing.expectEqual(root, tui.pane);
    const placed = try tui.placement(testing.allocator);
    defer testing.allocator.free(placed);
    try testing.expectEqual(2, placed.len);

    try prefixed(&harness, 'p');
    try testing.expectEqual(two, tui.pane);
    try prefixed(&harness, '1');
    try testing.expectEqual(root, tui.pane);
    try prefixed(&harness, '2');
    try testing.expectEqual(two, tui.pane);
    try prefixed(&harness, '9');
    try testing.expectEqual(two, tui.pane);
}

test "the same agent in two tabs shares one feed" {
    var harness: Harness = undefined;
    try splitHarness(testing.io, &harness);
    defer harness.deinit();
    const tui = harness.tui;
    try splitWith(&harness, 'v', "one");
    const first = tui.pane;
    const sent = harness.sent.requests.items.len;
    try splitWith(&harness, 'c', "one");
    try testing.expectEqual(sent, harness.sent.requests.items.len);
    try testing.expectEqual(first.feed, tui.pane.feed);
    try testing.expect(first != tui.pane);
}

test "closing a tab's last pane closes the tab and the last pane of the last tab stays" {
    var harness: Harness = undefined;
    try splitHarness(testing.io, &harness);
    defer harness.deinit();
    const tui = harness.tui;
    const root = tui.pane;
    try splitWith(&harness, 'c', "one");

    try prefixed(&harness, 'q');
    try testing.expectEqual(1, tui.workspace.tabs.items.len);
    try testing.expectEqual(0, tui.workspace.tab);
    try testing.expectEqual(root, tui.pane);
    try testing.expectEqualStrings("s/1", lastMethod(&harness).unsubscribe.?);
    try testing.expectEqual(layout.Rect{ .x = 0, .y = 0, .width = 80, .height = 24 }, try rectOf(tui, root));

    try prefixed(&harness, 'q');
    try prefixed(&harness, 'x');
    try testing.expectEqual(1, tui.workspace.panes.items.len);
    try testing.expectEqual(root, tui.pane);
}

test "ctrl+s x closes the tab and stops only the agents that no other pane shows" {
    var harness: Harness = undefined;
    try splitHarness(testing.io, &harness);
    defer harness.deinit();
    const tui = harness.tui;
    try splitWith(&harness, 'v', "one");
    try splitWith(&harness, 'c', "one");
    try splitWith(&harness, 's', "two");
    const sent = harness.sent.requests.items.len;

    try prefixed(&harness, 'x');
    try testing.expectEqual(1, tui.workspace.tabs.items.len);
    try testing.expectEqual(2, tui.workspace.panes.items.len);
    try testing.expectEqual(sent + 1, harness.sent.requests.items.len);
    try testing.expectEqualStrings("s/2", lastMethod(&harness).unsubscribe.?);
    try testing.expectEqualStrings("s/1", tui.agentOf(tui.pane.feed));
}

test "the tab bar shows each tab's program status, activity, and unread reply state" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var harness: Harness = undefined;
    try splitHarness(testing.io, &harness);
    defer harness.deinit();
    const tui = harness.tui;
    try testing.expectEqual(1, (try tui.tabBar(arena)).len);
    try splitWith(&harness, 'v', "one");
    try splitWith(&harness, 'c', "two");

    try harness.runAgent("s/1", test_started_ms, "Reading tests");
    const tabs = try tui.tabBar(arena);
    try testing.expectEqual(2, tabs.len);
    try testing.expectEqualStrings("one", tabs[0].label);
    try testing.expect(tabs[0].states.working);
    try testing.expect(!tabs[0].states.done);
    try testing.expect(!tabs[0].current);
    try testing.expectEqualStrings("two", tabs[1].label);
    try testing.expect(!tabs[1].states.any());
    try testing.expect(tabs[1].current);

    try harness.idleAgent("s/1");
    try testing.expectEqual(ProgramStatus.State.done, tui.programStatus().state);
    try harness.runAgent("s", test_started_ms, "Checking diff");
    const bubbled = try tui.tabBar(arena);
    try testing.expect(bubbled[0].states.working);
    try testing.expect(bubbled[0].states.done);

    try harness.idleAgent("s");
    try testing.expectEqual(ProgramStatus.State.done, tui.programStatus().state);
    try harness.apply(.{ .job_started = try makeAgentJob(testing.allocator, "s", "s/9", "c9", "bash", "build", 10) });
    const with_job = try tui.tabBar(arena);
    try testing.expect(with_job[0].states.done);
    try testing.expect(with_job[0].states.jobs);

    try tui.showTab(0);
    try testing.expectEqual(ProgramStatus.State.idle, tui.programStatus().state);
    const after_focus = try tui.tabBar(arena);
    try testing.expect(!after_focus[0].states.done);
    try testing.expect(after_focus[0].states.jobs);

    try harness.apply(.{ .dialog_opened = .{
        .id = 1,
        .agent = try dupe("s/2"),
        .activity = try dupe("Approve plan"),
        .questions = &.{},
    } });
    const blocked = try tui.tabBar(arena);
    try testing.expect(blocked[1].states.blocked);
    try testing.expectEqual(Screen.TabState.blocked, blocked[1].states.primary());
    try harness.apply(.{ .dialog_closed = 1 });
}

test "the tab bar handles hover cursor, click switch, drag reorder, close button, middle click, and + picker" {
    var harness: Harness = undefined;
    try splitHarness(testing.io, &harness);
    defer harness.deinit();
    const tui = harness.tui;
    const root = tui.pane;
    try splitWith(&harness, 'c', "one");
    var screen: Fixture = undefined;
    try screen.init(24, 80);
    defer screen.deinit();
    try tui.draw(screen.win);

    const r0 = tui.screen.tab_layout.rects[0];
    const r1 = tui.screen.tab_layout.rects[1];
    try testing.expectEqual(vaxis.Style.Underline.single, screen.style(r1.col + 1, 0).ul_style);
    try testing.expectEqual(tui.screen.theme.tab_accent.fg, screen.style(r1.col + 1, 0).ul);
    try testing.expect(!screen.style(r1.col + 1, 0).reverse);

    _ = try tui.handle(.{ .mouse = .{
        .col = @intCast(r0.col + 2),
        .row = 0,
        .button = .none,
        .mods = .{},
        .type = .motion,
    } });
    try testing.expectEqual(vaxis.Mouse.Shape.pointer, tui.mouse_shape);

    try click(tui, 0, @intCast(r0.col + 2));
    try testing.expectEqual(@as(u16, 0), tui.workspace.tab);
    try testing.expectEqual(root, tui.pane);

    try tui.draw(screen.win);
    const drag_start = tui.screen.tab_layout.rects[0];
    const drag_over = tui.screen.tab_layout.rects[1];
    _ = try tui.handle(.{ .mouse = .{
        .col = @intCast(drag_start.col + 2),
        .row = 0,
        .button = .left,
        .mods = .{},
        .type = .press,
    } });
    _ = try tui.handle(.{ .mouse = .{
        .col = @intCast(drag_over.col + drag_over.width - 2),
        .row = 0,
        .button = .left,
        .mods = .{},
        .type = .drag,
    } });
    try testing.expectEqual(vaxis.Mouse.Shape.grabbing, tui.mouse_shape);
    _ = try tui.handle(.{ .mouse = .{
        .col = @intCast(drag_over.col + drag_over.width - 2),
        .row = 0,
        .button = .left,
        .mods = .{},
        .type = .release,
    } });
    try testing.expectEqual(@as(u16, 1), tui.workspace.tab);
    try testing.expectEqual(root, tui.workspace.tabs.items[1].pane);

    try tui.draw(screen.win);
    for ([_]vaxis.Mouse.Type{ .motion, .drag }) |after| {
        const first = tui.workspace.tabs.items[0].pane;
        _ = try tui.handle(.{ .mouse = .{
            .col = @intCast(tui.screen.tab_layout.rects[0].col + 2),
            .row = 0,
            .button = .left,
            .mods = .{},
            .type = .press,
        } });
        if (after == .drag) _ = try tui.handle(.focus_out);
        const over = tui.screen.tab_layout.rects[1];
        _ = try tui.handle(.{ .mouse = .{
            .col = @intCast(over.col + over.width - 2),
            .row = 0,
            .button = if (after == .drag) .left else .none,
            .mods = .{},
            .type = after,
        } });
        try testing.expectEqual(null, tui.tab_drag);
        try testing.expectEqual(first, tui.workspace.tabs.items[0].pane);
    }

    try tui.draw(screen.win);
    const plus_col = tui.screen.tab_layout.new_btn_col.?;
    try click(tui, 0, @intCast(plus_col + 1));
    try testing.expectEqual(dialog_view.Source.agent_picker, tui.dialogs.focused().?.source);
    try harness.key(vaxis.Key.enter);
    try testing.expectEqual(@as(usize, 3), tui.workspace.tabs.items.len);

    try tui.draw(screen.win);
    const close_col = tui.screen.tab_layout.rects[0].close_col;
    try click(tui, 0, @intCast(close_col));
    try testing.expectEqual(@as(usize, 2), tui.workspace.tabs.items.len);

    try tui.draw(screen.win);
    _ = try tui.handle(.{ .mouse = .{
        .col = @intCast(tui.screen.tab_layout.rects[1].col + 2),
        .row = 0,
        .button = .middle,
        .mods = .{},
        .type = .press,
    } });
    try testing.expectEqual(@as(usize, 1), tui.workspace.tabs.items.len);
}

test "alt+tab, alt+1..9, and alt+h/j/k/l switch tabs and splits" {
    var harness: Harness = undefined;
    try splitHarness(testing.io, &harness);
    defer harness.deinit();
    const tui = harness.tui;
    const root = tui.pane;

    try tui.openPane("", .vertical);
    const right = tui.pane;
    try testing.expect(right != root);

    _ = try tui.handle(.{ .key_press = .{ .codepoint = 'h', .mods = .{ .alt = true } } });
    try testing.expectEqual(root, tui.pane);
    _ = try tui.handle(.{ .key_press = .{ .codepoint = 'l', .mods = .{ .alt = true } } });
    try testing.expectEqual(right, tui.pane);

    try tui.openPane("", .horizontal);
    const bottom = tui.pane;
    try testing.expect(bottom != right);
    _ = try tui.handle(.{ .key_press = .{ .codepoint = 'k', .mods = .{ .alt = true } } });
    try testing.expectEqual(right, tui.pane);
    _ = try tui.handle(.{ .key_press = .{ .codepoint = 'j', .mods = .{ .alt = true } } });
    try testing.expectEqual(bottom, tui.pane);

    try tui.openPane("", .tab);
    try testing.expectEqual(@as(u16, 1), tui.workspace.tab);
    _ = try tui.handle(.{ .key_press = .{ .codepoint = '1', .mods = .{ .alt = true } } });
    try testing.expectEqual(@as(u16, 0), tui.workspace.tab);
    _ = try tui.handle(.{ .key_press = .{ .codepoint = vaxis.Key.tab, .mods = .{ .alt = true } } });
    try testing.expectEqual(@as(u16, 1), tui.workspace.tab);
    _ = try tui.handle(.{ .key_press = .{ .codepoint = '2', .mods = .{ .alt = true } } });
    try testing.expectEqual(@as(u16, 1), tui.workspace.tab);
}

test "command palette filters and runs TUI, compact, thinking and extension actions" {
    var harness: Harness = undefined;
    try harness.init(testing.io);
    defer harness.deinit();
    const tui = harness.tui;
    const gpa = testing.allocator;

    const levels = try gpa.dupe(protocol.Level, &.{ .low, .medium, .high });
    const choices = try gpa.alloc(protocol.Session.Choice, 1);
    choices[0] = .{ .name = try dupe("fake/a"), .levels = levels };
    tui.session.?.models = choices;
    try harness.apply(.{ .selection = .{ .agent = try dupe(""), .model = try dupe("fake/a"), .level = .medium } });
    try startCall(&harness, "c1", "bash", "sleep 10", &.{"tool_background"});
    try harness.apply(.{ .actions = try owned.dupe(gpa, @as([]const actions.Available, &.{
        actions.compact,
        .{ .name = "git.status", .label = "Git status", .description = "Show changed files" },
        .{ .name = "hidden.act", .label = "Hidden action", .source = .extension, .hidden = true },
    })) });

    try testing.expect(try tui.handle(palette_key));
    try testing.expectEqual(dialog_view.Source.command_palette, tui.dialogs.focused().?.source);
    const palette_opts = tui.dialogs.top().?.dialog.questions[0].options;
    var saw_compact = false;
    var saw_bg = false;
    var saw_hidden = false;
    for (palette_opts, 0..) |item, i| {
        if (i > 0) {
            try testing.expect(std.ascii.orderIgnoreCase(palette_opts[i - 1].label, item.label) != .gt);
        }
        if (std.mem.eql(u8, item.label, "Compact")) saw_compact = true;
        if (std.mem.eql(u8, item.label, "tool_background \u{b7} bash sleep 10")) saw_bg = true;
        if (std.mem.eql(u8, item.label, "Hidden action")) saw_hidden = true;
    }
    try testing.expect(saw_compact);
    try testing.expect(saw_bg);
    try testing.expect(!saw_hidden);
    try typeFilter(tui, "changed files");
    try harness.key(vaxis.Key.enter);
    const custom_req = lastMethod(&harness).action_run;
    try testing.expectEqualStrings("git.status", custom_req.name);
    try testing.expectEqualStrings("", custom_req.args.text);
    try harness.respond(.ok);

    try testing.expect(try tui.handle(palette_key));
    try typeFilter(tui, "bash sleep");
    try harness.key(vaxis.Key.enter);
    try testing.expectEqualStrings("c1", lastMethod(&harness).action_run.call_id);
    try harness.respond(.ok);

    // Compact with empty instructions sends compact with empty args.
    try testing.expect(try tui.handle(palette_key));
    try typeFilter(tui, "compact");
    try harness.key(vaxis.Key.enter);
    try testing.expectEqual(dialog_view.Source.action_param, tui.dialogs.focused().?.source);
    try harness.key(vaxis.Key.enter);
    const compact_empty = lastMethod(&harness).action_run;
    try testing.expectEqualStrings("compact", compact_empty.name);
    try testing.expectEqualStrings("", compact_empty.args.text);
    try harness.respond(.ok);

    try testing.expect(try tui.handle(palette_key));
    try typeFilter(tui, "compact");
    try harness.key(vaxis.Key.enter);
    try typeFilter(tui, "keep tests");
    try harness.key(vaxis.Key.enter);
    const compact_custom = lastMethod(&harness).action_run;
    try testing.expectEqualStrings("compact", compact_custom.name);
    try testing.expectEqualStrings("{\"instructions\":\"keep tests\"}", compact_custom.args.text);
    try harness.respond(.ok);

    try testing.expect(try tui.handle(palette_key));
    try typeFilter(tui, "thinking level");
    try harness.key(vaxis.Key.enter);
    try testing.expectEqual(dialog_view.Source.action_param, tui.dialogs.focused().?.source);
    try testing.expectEqual(@as(u32, 1), tui.dialogs.top().?.asked[0].selected);
    try harness.key(vaxis.Key.down);
    try harness.key(vaxis.Key.enter);
    try testing.expectEqual(protocol.Level.high, lastMethod(&harness).agent_update.level.?);
    try harness.respond(.ok);

    // New session returns the new_session outcome so the launcher spawns a fresh core.
    try testing.expect(try tui.handle(palette_key));
    try typeFilter(tui, "new session");
    try testing.expect(!try tui.handle(.{ .key_press = .{ .codepoint = vaxis.Key.enter } }));
    try testing.expectEqual(Tui.Outcome.new_session, tui.outcome);
    try testing.expect(try tui.handle(palette_key));
    for (tui.dialogs.top().?.dialog.questions[0].options) |item| {
        try testing.expect(!std.mem.eql(u8, item.label, "Stop"));
    }
    try harness.key(vaxis.Key.escape);

    try harness.apply(.{ .actions = try owned.dupe(gpa, @as([]const actions.Available, &.{actions.stop})) });
    try testing.expect(try tui.handle(palette_key));
    try typeFilter(tui, "stop");
    try harness.key(vaxis.Key.enter);
    try testing.expectEqualStrings("stop", lastMethod(&harness).action_run.name);
}

test "parameterized actions step through static, skip_single, and dynamic options" {
    var harness: Harness = undefined;
    try harness.init(testing.io);
    defer harness.deinit();
    const tui = harness.tui;
    const gpa = testing.allocator;

    const only_opt = [_]actions.ParamOption{.{ .label = "Only", .value = .{ .text = "\"one\"" } }};
    const params = [_]actions.Param{
        .{
            .name = "space",
            .label = "Space",
            .kind = .choice,
            .options = &only_opt,
            .skip_single = true,
        },
        .{
            .name = "thread",
            .label = "Thread",
            .kind = .choice,
            .dynamic = true,
        },
        .{
            .name = "note",
            .label = "Note",
            .kind = .text,
            .required = true,
        },
    };
    try harness.apply(.{ .actions = try owned.dupe(gpa, @as([]const actions.Available, &.{.{
        .name = "chat.reply",
        .label = "Reply in chat",
        .source = .extension,
        .params = &params,
    }})) });

    try testing.expect(try tui.handle(palette_key));
    try typeFilter(tui, "reply in chat");
    try harness.key(vaxis.Key.enter);

    const opt_req = lastMethod(&harness).action_options;
    try testing.expectEqualStrings("chat.reply", opt_req.name);
    try testing.expectEqualStrings("thread", opt_req.param);
    try testing.expectEqualStrings("{\"space\":\"one\"}", opt_req.args.text);

    try harness.respond(.{ .action_options = .{
        .options = try owned.dupe(gpa, @as([]const actions.ParamOption, &.{
            .{ .label = "Alpha", .value = .{ .text = "\"t-1\"" } },
            .{ .label = "Beta", .value = .{ .text = "\"t-2\"" } },
        })),
        .selected = try gpa.dupe(u32, &.{1}),
    } });

    try testing.expectEqual(dialog_view.Source.action_param, tui.dialogs.focused().?.source);
    try testing.expectEqual(@as(u32, 1), tui.dialogs.top().?.asked[0].selected);
    try harness.key(vaxis.Key.enter);

    try testing.expectEqual(dialog_view.Source.action_param, tui.dialogs.focused().?.source);
    try typeFilter(tui, "hello");
    try harness.key(vaxis.Key.enter);

    const run_req = lastMethod(&harness).action_run;
    try testing.expectEqualStrings("chat.reply", run_req.name);
    try testing.expectEqualStrings("{\"space\":\"one\",\"thread\":\"t-2\",\"note\":\"hello\"}", run_req.args.text);
    try harness.respond(.ok);

    try harness.apply(.{ .models = try owned.dupe(gpa, @as([]const protocol.Session.Choice, &.{
        .{ .name = "fake/a" },
        .{ .name = "fake/b" },
    })) });
    try testing.expectEqual(.handled, try tui.runUiAction("pick_model", "{\"model\":\"fake/b\"}"));
    try testing.expectEqualStrings("fake/b", lastMethod(&harness).agent_update.model.?);
    try harness.respond(.ok);
}

test "resume session picker shows live status, rejects older-core locks, and switches cores" {
    var harness: Harness = undefined;
    try harness.init(testing.io);
    defer harness.deinit();
    const tui = harness.tui;

    const FakeSessions = struct {
        const Self = @This();
        io: std.Io,
        saw_all: std.ArrayList(bool) = .empty,

        fn list(
            ctx: *anyopaque,
            gpa: std.mem.Allocator,
            all: bool,
            _: []const u8,
        ) anyerror![]session_list.Entry {
            const self: *Self = @ptrCast(@alignCast(ctx));
            try self.saw_all.append(gpa, all);
            const now = std.Io.Clock.real.now(self.io).toMilliseconds();
            if (!all) {
                const items = try gpa.alloc(session_list.Entry, 2);
                items[0] = .{
                    .id = try gpa.dupe(u8, "sess-live"),
                    .cwd = try gpa.dupe(u8, "/work/repo"),
                    .mtime_ms = now,
                    .title = try gpa.dupe(u8, "Fix login flow"),
                    .preview = try gpa.dupe(u8, "live task"),
                    .locked = true,
                    .socket = try gpa.dupe(u8, "/tmp/live/sock"),
                    .live = .running,
                };
                items[1] = .{
                    .id = try gpa.dupe(u8, "sess-older"),
                    .cwd = try gpa.dupe(u8, "/work/repo"),
                    .mtime_ms = now - 60_000,
                    .preview = try gpa.dupe(u8, "older task"),
                    .locked = true,
                    .live = null,
                };
                return items;
            }
            const items = try gpa.alloc(session_list.Entry, 2);
            items[0] = .{
                .id = try gpa.dupe(u8, "sess-other"),
                .cwd = try gpa.dupe(u8, "/work/other-app"),
                .mtime_ms = now - 120_000,
                .preview = try gpa.dupe(u8, "deploy worker"),
                .locked = false,
                .live = .blocked,
            };
            items[1] = .{
                .id = try gpa.dupe(u8, "sess-older"),
                .cwd = try gpa.dupe(u8, "/work/repo"),
                .mtime_ms = now - 3_600_000,
                .preview = try gpa.dupe(u8, "older task"),
                .locked = true,
                .live = null,
            };
            return items;
        }
    };

    var fake: FakeSessions = .{ .io = testing.io };
    defer fake.saw_all.deinit(testing.allocator);
    tui.sessions = .{ .ctx = &fake, .list = FakeSessions.list };

    // Trigger Resume session from the command palette.
    try testing.expect(try tui.handle(palette_key));
    try typeFilter(tui, "resume");
    try harness.key(vaxis.Key.enter);
    try testing.expectEqual(@as(usize, 1), fake.saw_all.items.len);
    try testing.expectEqual(false, fake.saw_all.items[0]);
    try testing.expectEqual(dialog_view.Source.session_picker, tui.dialogs.focused().?.source);
    try testing.expect(std.mem.find(u8, tui.dialogs.top().?.dialog.questions[0].header, "cwd") != null);

    // First entry shows title over preview and live "running"; second falls back to preview.
    const cwd_items = tui.dialogs.top().?.dialog.questions[0].options;
    try testing.expectEqualStrings("Fix login flow", cwd_items[0].label);
    try testing.expectEqualStrings("older task", cwd_items[1].label);
    try testing.expect(std.mem.find(u8, cwd_items[0].detail, "running") != null);
    try testing.expect(std.mem.find(u8, cwd_items[1].detail, "held by an older core") != null);

    // Selecting the older-core session shows an error notice and does not switch.
    try harness.key(vaxis.Key.down);
    try testing.expect(try tui.handle(.{ .key_press = .{ .codepoint = vaxis.Key.enter } }));
    const notices = tui.pane.feed.transcript.items.items;
    try testing.expect(std.mem.find(u8, notices[notices.len - 1].notice.text(), "older jig") != null);

    // Re-open picker and toggle alt+a to all directories.
    try testing.expect(try tui.handle(palette_key));
    try typeFilter(tui, "resume");
    try harness.key(vaxis.Key.enter);
    try testing.expect(try tui.handle(.{ .key_press = .{ .codepoint = 'a', .mods = .{ .alt = true } } }));
    try testing.expectEqual(true, fake.saw_all.items[fake.saw_all.items.len - 1]);
    const items = tui.dialogs.top().?.dialog.questions[0].options;
    try testing.expect(std.mem.find(u8, items[0].detail, "other-app") != null);
    try testing.expect(std.mem.find(u8, items[0].detail, "waiting on a dialog") != null);

    // Filter by directory name in detail and press Enter to switch cores.
    try typeFilter(tui, "other-app");
    try testing.expect(!try tui.handle(.{ .key_press = .{ .codepoint = vaxis.Key.enter } }));
    try testing.expectEqual(Tui.Outcome.switch_session, tui.outcome);
    const sw = tui.takeSwitchTarget().?;
    defer sw.deinit(testing.allocator);
    try testing.expectEqualStrings("sess-other", sw.id);
    try testing.expectEqualStrings("/work/other-app", sw.cwd);
    try testing.expect(tui.dialogs.isEmpty());
}

test "a core dialog stays open when the core is busy so the user can retry" {
    var harness: Harness = undefined;
    try harness.init(testing.io);
    defer harness.deinit();
    const tui = harness.tui;
    try harness.apply(try dialogOpen(.{ .id = 5, .questions = textQuestion("ok") }));

    tui.core = refusing;
    try harness.key(vaxis.Key.enter);
    try testing.expect(!tui.dialogs.isEmpty());
    try harness.expectToast(.err, Tui.busy);

    tui.core = harness.sent.sink();
    try harness.key(vaxis.Key.enter);
    try testing.expect(tui.dialogs.isEmpty());
    try testing.expectEqualStrings("ok", lastMethod(&harness).dialog_reply.answer.first().?.text.?);
    try harness.respond(.ok);
}

test "before the core sent its bindings, ctrl c quits" {
    const tui = try Tui.init(testing.allocator, testing.io);
    defer tui.deinit();
    try testing.expect(!try tui.handle(ctrl('c')));
    try testing.expectEqual(Tui.Outcome.quit, tui.outcome);
}

fn refuse(_: *anyopaque, _: protocol.Request) bool {
    return false;
}

const refusing: protocol.Sink(protocol.Request, .blocking) = .{ .ctx = undefined, .sendFn = refuse };

test "a tick runs its widget and arms the timer the widget asks for" {
    var harness: Harness = undefined;
    try harness.init(testing.io);
    defer harness.deinit();
    try harness.tui.timers.start(&harness.tui.loop.queue);

    var widget: RearmingWidget = .{};
    try testing.expect(try harness.tui.handle(.{ .tick = widget.widget() }));
    try testing.expectEqual(@as(usize, 1), widget.calls);
    try harness.applyUntilTick();
    try testing.expectEqual(@as(usize, 2), widget.calls);
}

test "pausing Tui.loop keeps the queue open for core and timer events and resumes cleanly" {
    var harness: Harness = undefined;
    try harness.init(testing.io);
    defer harness.deinit();
    const tui = harness.tui;
    try tui.timers.start(&tui.loop.queue);
    try tui.loop.start();
    defer tui.loop.stop();

    tui.loop.pause();
    try testing.expect(tui.deliveries().send(.{ .message = .{ .text_delta = try dupe("while paused") } }));
    var widget: RearmingWidget = .{};
    try tui.timers.arm(vxfw.Tick.in(testing.io, 1, widget.widget()).tick);

    var watchdog: Watchdog = try .start(testing.io, &tui.loop.queue);
    defer watchdog.stop();
    var saw_core = false;
    var saw_tick = false;
    while (!saw_core or !saw_tick) {
        const event = try tui.loop.nextEvent();
        switch (event) {
            .core => |delivery| {
                defer delivery.deinit(testing.allocator);
                try testing.expectEqualStrings("while paused", delivery.message.text_delta);
                saw_core = true;
            },
            .tick => saw_tick = true,
            else => tui.deinitEvent(event),
        }
    }

    try tui.loop.start();
    try testing.expect(tui.deliveries().send(.{ .message = .{ .text_delta = try dupe("after resume") } }));
    const resumed = try tui.loop.nextEvent();
    defer tui.deinitEvent(resumed);
    try testing.expectEqualStrings("after resume", resumed.core.message.text_delta);
}

test "blocked core send fails on queue close and deinit frees events" {
    var harness: Harness = undefined;
    try harness.init(testing.io);
    defer harness.deinit();
    const queue = &harness.tui.loop.queue;
    var blocking: std.Io.Event = .unset;
    var flood = try testing.io.concurrent(
        sendUntilRefused,
        .{ testing.io, harness.tui.deliveries(), queue.buf.len, &blocking },
    );
    defer flood.await(testing.io);
    defer queue.close(error.Closed);
    try blocking.wait(testing.io);
}

fn sendUntilRefused(
    io: std.Io,
    sink: protocol.Sink(protocol.Delivery, .blocking),
    capacity: usize,
    blocking: *std.Io.Event,
) void {
    var sent: usize = 0;
    while (true) {
        if (sent == capacity) blocking.set(io);
        const text = dupe("x") catch return;
        if (!sink.send(.{ .message = .{ .text_delta = text } })) {
            return testing.allocator.free(text);
        }
        sent += 1;
    }
}

test "draining a full event queue wakes all blocked producers" {
    var harness: Harness = undefined;
    try harness.init(testing.io);
    defer harness.deinit();
    const queue = &harness.tui.loop.queue;
    const capacity = queue.buf.len;

    for (0..capacity) |_| {
        try queue.push(.syntax_ready);
    }

    const Producer = struct {
        const Self = @This();
        io: std.Io,
        ready: std.Io.Event = .unset,
        done: std.Io.Event = .unset,
        queue: *Queue,
        event: Event,

        fn run(self: *Self) void {
            self.ready.set(self.io);
            self.queue.push(self.event) catch return;
            self.done.set(self.io);
        }
    };

    var first: Producer = .{
        .io = testing.io,
        .queue = queue,
        .event = .{ .key_press = .{ .codepoint = 'a' } },
    };
    var second: Producer = .{
        .io = testing.io,
        .queue = queue,
        .event = .{ .key_press = .{ .codepoint = 'b' } },
    };

    var t1 = try testing.io.concurrent(Producer.run, .{&first});
    defer t1.cancel(testing.io);
    var t2 = try testing.io.concurrent(Producer.run, .{&second});
    defer t2.cancel(testing.io);

    try first.ready.wait(testing.io);
    try second.ready.wait(testing.io);
    try testing.io.sleep(.fromMilliseconds(10), .awake);

    var watchdog: Watchdog = try .start(testing.io, queue);
    defer watchdog.stop();

    var drained_keys: usize = 0;
    for (0..capacity + 2) |_| {
        const event = try queue.pop();
        if (event == .key_press) drained_keys += 1;
    }

    t1.await(testing.io);
    t2.await(testing.io);
    try testing.expect(first.done.isSet());
    try testing.expect(second.done.isSet());
    try testing.expectEqual(@as(usize, 2), drained_keys);
}

test "the TUI takes each agent's turn state from the attach response" {
    var harness: Harness = undefined;
    harness.sent = .{};
    harness.answered = 0;
    harness.tui = try Tui.init(testing.allocator, testing.io);
    defer harness.deinit();
    try harness.tui.attach(harness.sent.sink());
    const agents = try testing.allocator.alloc(protocol.AgentSnapshot, 2);
    agents[0] = .{
        .agent = .{ .id = try dupe("s"), .parent = "", .call_id = "", .name = "", .title = "", .cwd = "" },
        .state = .{ .ended = .{ .reason = .failed, .time = 3, .@"error" = try dupe("boom\nmore") } },
    };
    agents[1] = .{
        .agent = .{ .id = try dupe("s/1"), .parent = try dupe("s"), .call_id = "", .name = "", .title = "", .cwd = "" },
        .state = .{
            .started_ms = 5,
            .activity = .{ .text = try dupe("Reading"), .progress = 40 },
            .retry = .{ .attempt = 1, .max_attempts = 3, .reason = try dupe("busy") },
        },
    };
    try harness.respond(.{ .attach = .{
        .snapshot = .{
            .session = .{ .id = try dupe("s"), .model = try dupe("fake"), .cwd = try dupe("/tmp") },
            .agents = agents,
        },
    } });

    const root = harness.tui.turnOf("s");
    try testing.expectEqual(null, root.started_ms);
    try testing.expectEqualStrings("boom", root.failure.?);
    const child = harness.tui.turnOf("s/1");
    try testing.expectEqual(5, child.started_ms.?);
    try testing.expectEqualStrings("Reading", child.activity.?.text);
    try testing.expectEqual(40, child.activity.?.progress.?);
    try testing.expectEqualStrings("busy", child.retry.?.reason);
}

test "an activity shows and hides at once" {
    var harness: Harness = undefined;
    try harness.init(testing.io);
    defer harness.deinit();
    harness.tui.pane.feed.activity = .{};

    try harness.runAgent(harness.tui.rootId(), test_started_ms, "Reading");
    try testing.expectEqualStrings("Reading", harness.tui.programStatus().msg.?);
    try testing.expect(try harness.redrawDelay() != null);
    try harness.setActivity(harness.tui.rootId(), "");
    try testing.expectEqual(null, harness.tui.programStatus().msg);
}

test "each pane's border shows its own agent's activity" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var harness: Harness = undefined;
    try harness.init(testing.io);
    defer harness.deinit();
    const tui = harness.tui;
    try harness.setSession("s", "/tmp");
    const root = tui.pane;
    try tui.openPane("s/1", .vertical);
    const child = tui.pane;

    try harness.runAgent("s/1", test_started_ms, "Reading");
    try testing.expect(std.mem.find(u8, try row_view.plain(arena, child.view.borders[0][0]), "Reading") != null);
    try testing.expectEqual(0, root.view.borders[0][0].len);
}

test "opening or switching a pane to a running child agent shows its activity and spinner immediately" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var harness: Harness = undefined;
    try harness.init(testing.io);
    defer harness.deinit();
    const tui = harness.tui;
    try harness.setSession("s", "/tmp");

    try harness.runAgent("s/1", test_started_ms, "Reading");
    try tui.openPane("s/1", .vertical);
    const child = tui.pane;
    try testing.expect(child.feed.transcript.running);
    try testing.expect(std.mem.find(u8, try row_view.plain(arena, child.view.borders[0][0]), "Reading") != null);
    try testing.expect(try harness.redrawDelay() != null);

    try harness.runAgent("s/2", test_started_ms, "Building");
    try tui.showAgent(child, "s/2");
    try testing.expect(child.feed.transcript.running);
    try testing.expect(std.mem.find(u8, try row_view.plain(arena, child.view.borders[0][0]), "Building") != null);
    try testing.expect(try harness.redrawDelay() != null);
}

test "the footer shows the focused pane's agent with its model, cwd and usage" {
    var harness: Harness = undefined;
    try harness.init(testing.io);
    defer harness.deinit();
    const tui = harness.tui;
    try harness.setOptions("{\"footer\":[[\"$title\",\"$model\",\"$thinking\",\"$cwd\",\"(↑$usage.input)\"]]}");
    try harness.setSession("s", "/tmp");
    try harness.apply(.{ .agent_started = .{
        .agent = .{
            .id = try dupe("s"),
            .call_id = try dupe(""),
            .parent = try dupe(""),
            .name = try dupe("default"),
            .title = try dupe("main"),
            .cwd = try dupe("/tmp"),
            .model = try dupe("fake/wide"),
            .level = .high,
        },
    } });
    try harness.apply(.{ .agent_started = .{
        .agent = .{
            .id = try dupe("s/1"),
            .call_id = try dupe("c"),
            .parent = try dupe("s"),
            .name = try dupe("default"),
            .title = try dupe("look"),
            .cwd = try dupe("/work"),
            .model = try dupe("fake/narrow"),
        },
    } });
    const root = tui.pane;
    try tui.openPane("s/1", .vertical);
    try harness.applyFor("s", .{ .usage = try usageOf("fake/wide", 1000) });
    try harness.applyFor("s/1", .{ .usage = try usageOf("fake/narrow", 2000) });

    try expectFooter(tui, &.{ "look", "fake/narrow", "/work", "↑2k" });
    try tui.focusPane(root);
    try expectFooter(tui, &.{ "main", "fake/wide", "high", "/tmp", "↑1k" });
}

fn usageOf(model: []const u8, input: u64) !protocol.UsageReport {
    var used: meter.Used = .{};
    try used.map.put(testing.allocator, try dupe(model), .{ .input = input });
    return .{
        .model = try dupe(model),
        .request = .{ .input = input },
        .session = used,
        .context_tokens = input,
        .context_window = 100_000,
    };
}

fn expectFooter(tui: *const Tui, want: []const []const u8) !void {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var shown: std.ArrayList([]const u8) = .empty;
    for (tui.screen.footer_rows[0]) |segment| {
        const text = try row_view.plain(arena, segment);
        if (text.len > 0) try shown.append(arena, text);
    }
    try testing.expectEqual(want.len, shown.items.len);
    for (want, shown.items) |text, got| try testing.expectEqualStrings(text, got);
}

test "action hints show inline on running tools, queued prompts, and background jobs without popping up key_hints" {
    var harness: Harness = undefined;
    try harness.init(testing.io);
    defer harness.deinit();
    try harness.tui.timers.start(&harness.tui.loop.queue);
    harness.tui.pane.feed.hints_timing = .{ .delay_ms = 20 };

    try harness.apply(.{ .tool_call = .{
        .call_id = try dupe("c1"),
        .name = try dupe("bash"),
        .summary = try .init(testing.allocator, &.{.{ .text = "sleep 10" }}),
    } });
    const tool_actions = try testing.allocator.alloc(protocol.Action, 2);
    tool_actions[0] = .{ .name = try dupe("tool_stop"), .label = try dupe("Stop") };
    tool_actions[1] = .{ .name = try dupe("tool_background"), .label = try dupe("Run in background") };
    try harness.apply(.{ .tool_started = .{
        .call_id = try dupe("c1"),
        .started_ms = 1000,
        .actions = tool_actions,
    } });

    try harness.allow(&.{"interrupt"});
    try testing.expectEqual(@as(usize, 0), harness.tui.screen.key_hints.len);
    const both_hints = harness.tui.pane.feed.transcript.items.items[0].tool.action_hints;
    try testing.expectEqual(@as(usize, 2), both_hints.len);
    try testing.expectEqualStrings("tool_stop", both_hints[0].name);
    try testing.expectEqualStrings("alt+x", both_hints[0].key);
    try testing.expectEqualStrings("tool_background", both_hints[1].name);
    try testing.expectEqualStrings("alt+b", both_hints[1].key);

    try harness.apply(.{ .tool_call = .{
        .call_id = try dupe("c2"),
        .name = try dupe("read"),
        .summary = try .init(testing.allocator, &.{.{ .text = "slow.txt" }}),
    } });
    const second_actions = try testing.allocator.alloc(protocol.Action, 1);
    second_actions[0] = .{ .name = try dupe("tool_stop"), .label = try dupe("Stop") };
    try harness.apply(.{ .tool_started = .{
        .call_id = try dupe("c2"),
        .started_ms = 1100,
        .actions = second_actions,
    } });
    const first = harness.tui.pane.feed.transcript.items.items[0].tool;
    const second = harness.tui.pane.feed.transcript.items.items[1].tool;
    try testing.expectEqual(@as(usize, 2), first.action_hints.len);
    try testing.expectEqualStrings("", first.action_hints[0].key);
    try testing.expectEqualStrings("alt+b", first.action_hints[1].key);
    try testing.expectEqual(@as(usize, 1), second.action_hints.len);
    try testing.expectEqualStrings("", second.action_hints[0].key);

    try harness.apply(.{ .tool_result = .{
        .call_id = try dupe("c2"),
        .summary = try .init(testing.allocator, &.{.{ .text = "ok" }}),
        .is_error = false,
        .time = 1500,
        .elapsed_ms = 400,
    } });
    try testing.expectEqual(@as(usize, 0), harness.tui.pane.feed.transcript.items.items[1].tool.action_hints.len);
    try testing.expectEqualStrings("alt+x", harness.tui.pane.feed.transcript.items.items[0].tool.action_hints[0].key);

    try harness.apply(.{ .user_message = .{ .queue_ref = 2, .queued = true, .text = try dupe("next task") } });
    try harness.allow(&.{ "recall", "send_now", "interrupt" });
    try testing.expectEqual(@as(usize, 0), harness.tui.screen.key_hints.len);
    try testing.expectEqual(@as(usize, 2), harness.tui.pane.view.queued_hints.len);
    try testing.expectEqualStrings("recall", harness.tui.pane.view.queued_hints[0].name);
    try testing.expectEqualStrings("alt+up", harness.tui.pane.view.queued_hints[0].key);
    try testing.expectEqualStrings("send_now", harness.tui.pane.view.queued_hints[1].name);
    try testing.expectEqualStrings("alt+enter", harness.tui.pane.view.queued_hints[1].key);

    try harness.apply(.{ .tool_result = .{
        .call_id = try dupe("c1"),
        .summary = try .init(testing.allocator, &.{.{ .text = "ok" }}),
        .is_error = false,
        .time = 2000,
        .elapsed_ms = 1000,
    } });
    try testing.expectEqual(@as(usize, 0), harness.tui.pane.feed.transcript.items.items[0].tool.action_hints.len);

    try harness.apply(.{ .job_started = .{
        .id = try dupe("s/1"),
        .agent = try dupe(harness.tui.agentOf(harness.tui.pane.feed)),
        .call_id = try dupe("c1"),
        .tool = try dupe("bash"),
        .summary = try dupe("sleep 10"),
        .started_ms = 1000,
    } });
    try testing.expectEqual(@as(usize, 1), harness.tui.pane.view.job_rows.len);
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const right = try row_view.plain(arena_state.allocator(), harness.tui.pane.view.job_rows[0].segments[1]);
    try testing.expect(std.mem.find(u8, right, "Jobs") == null);
    try testing.expect(harness.tui.pane.view.job_rows[0].kind == .job);
    try testing.expect(harness.tui.pane.view.job_rows[0].kind.job.openable);
    try testing.expect(harness.tui.pane.view.job_rows[0].kind.job.stoppable);
}

test "a running job's time counts up each second" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    var sim: helpers.Sim = undefined;
    try sim.init(.{});
    defer sim.deinit();
    const io = try sim.io(0);
    var harness: Harness = undefined;
    try harness.init(io);
    defer harness.deinit();
    const tui = harness.tui;
    try tui.timers.start(&tui.loop.queue);
    try harness.setSession("s1", "/tmp");
    tui.jobs_delay_ms = 0;

    const now = std.Io.Clock.real.now(io).toMilliseconds();
    try harness.apply(.{ .job_started = try makeJob(testing.allocator, "s1/1", "c1", "bash", "build", now - 800) });
    const arena = arena_state.allocator();
    const before = try row_view.plain(arena, tui.pane.view.job_rows[0].segments[1]);
    try testing.expect(std.mem.find(u8, before, "0s") != null);
    try harness.applyUntilTick();
    const after = try row_view.plain(arena, tui.pane.view.job_rows[0].segments[1]);
    try testing.expect(std.mem.find(u8, after, "1s") != null);
}

test "spinners redraw at the fastest active interval and stop when none show" {
    var sim: helpers.Sim = undefined;
    try sim.init(.{});
    defer sim.deinit();
    const io = try sim.io(0);
    var harness: Harness = undefined;
    try harness.init(io);
    defer harness.deinit();
    try harness.setSession("s1", "/tmp");
    try harness.tui.timers.start(&harness.tui.loop.queue);
    const gpa = testing.allocator;

    try harness.startRun();
    try testing.expectEqual(null, try harness.redrawDelay());
    try harness.setOptions("{\"editor\":{\"top\":[[\" \",[\"a\\nb\",{\"spinner\":0.05}]]]}}");
    try testing.expectEqual(harness.untilStep(50), try harness.redrawDelay());
    const before = std.Io.Clock.awake.now(io);
    try harness.applyUntilTick();
    try testing.expectEqual(50, before.untilNow(io, .awake).toMilliseconds());
    try harness.setOptions(
        "{\"marks\":{\"pending\":[\"\\u25cb\",{\"pulse\":1.4}],\"background\":[\"\\u25c9\",{\"pulse\":1.4}]}}",
    );
    try testing.expectEqual(null, try harness.redrawDelay());

    try harness.apply(
        .{
            .tool_call = .{
                .call_id = try dupe("call"),
                .name = try dupe("bash"),
                .summary = try .init(gpa, &.{.{ .text = "ls" }}),
            },
        },
    );
    try testing.expectEqual(null, try harness.redrawDelay());
    try harness.showTools();
    try testing.expectEqual(harness.untilStep(350), try harness.redrawDelay());
    try harness.apply(
        .{
            .tool_result = .{
                .call_id = try dupe("call"),
                .is_error = false,
                .summary = try .init(gpa, &.{}),
                .time = 0,
            },
        },
    );
    const call = harness.tui.pane.feed.transcript.items.items[0].tool;
    while (call.held == .running) try harness.applyUntilTick();
    try testing.expectEqual(null, try harness.redrawDelay());

    try harness.endTurn();
    try harness.apply(.{ .job_started = try makeJob(gpa, "s1/1", "call", "bash", "ls", 0) });
    harness.tui.pane.view.job_rows = &.{};
    try testing.expectEqual(harness.untilStep(350), try harness.redrawDelay());
    harness.graphics = .animations;
    try testing.expectEqual(null, try harness.redrawDelay());
    harness.graphics = .none;
    try testing.expectEqual(harness.untilStep(350), try harness.redrawDelay());
    harness.graphics = .stills;
    try harness.setOptions("{\"marks\":{\"background\":[\"\\u25cc\",{\"rotate\":2.4}]}}");
    harness.tui.pane.view.job_rows = &.{};
    try testing.expectEqual(harness.untilStep(ui_icons.rotateGapMs("dot-dashed", 2400)), try harness.redrawDelay());
    harness.graphics = .animations;
    try testing.expectEqual(null, try harness.redrawDelay());
    harness.graphics = .none;
    try testing.expectEqual(null, try harness.redrawDelay());
    try harness.setOptions("{\"marks\":{\"background\":[\"a\\nb\",{\"spinner\":0.25}]}}");
    harness.tui.pane.view.job_rows = &.{};
    try testing.expectEqual(harness.untilStep(250), try harness.redrawDelay());
    try harness.apply(.{ .job_ended = .{ .id = try dupe("s1/1"), .status = .completed, .ended_ms = 100 } });
    harness.tui.pane.view.job_rows = &.{};
    try testing.expectEqual(null, try harness.redrawDelay());
}

test "a running call shows after the show delay and keeps its running look for the minimum" {
    var sim: helpers.Sim = undefined;
    try sim.init(.{});
    defer sim.deinit();
    const io = try sim.io(0);
    var harness: Harness = undefined;
    try harness.init(io);
    defer harness.deinit();
    try harness.setSession("s1", "/tmp");
    harness.tui.pane.feed.transcript.setTools(.collapsed);
    try harness.tui.timers.start(&harness.tui.loop.queue);
    const gpa = testing.allocator;

    const start = std.Io.Clock.awake.now(io);
    try harness.apply(.{ .tool_call = .{
        .call_id = try dupe("call"),
        .name = try dupe("bash"),
        .summary = try .init(gpa, &.{.{ .text = "ls" }}),
    } });
    const tool = harness.tui.pane.feed.transcript.items.items[0].tool;
    try testing.expectEqual(transcripts.ToolResult.Held.hidden, tool.held);
    while (tool.held == .hidden) try harness.applyUntilTick();
    try testing.expectEqual(transcripts.ToolResult.show_delay_ms, start.untilNow(io, .awake).toMilliseconds());

    try harness.apply(.{ .tool_result = .{
        .call_id = try dupe("call"),
        .is_error = false,
        .summary = try .init(gpa, &.{}),
        .time = 0,
    } });
    try testing.expectEqual(transcripts.ToolResult.Held.running, tool.held);
    while (tool.held == .running) try harness.applyUntilTick();
    try testing.expectEqual(
        transcripts.ToolResult.show_delay_ms + transcripts.ToolResult.min_running_ms,
        start.untilNow(io, .awake).toMilliseconds(),
    );
    try testing.expectEqual(transcripts.ToolResult.VisualState.ok, tool.visualState());
}

test "nothing redraws while the only running call is hidden behind the show delay" {
    var sim: helpers.Sim = undefined;
    try sim.init(.{});
    defer sim.deinit();
    const io = try sim.io(0);
    var harness: Harness = undefined;
    try harness.init(io);
    defer harness.deinit();
    try harness.setSession("s1", "/tmp");
    try harness.tui.timers.start(&harness.tui.loop.queue);
    const gpa = testing.allocator;
    try harness.setOptions("{\"marks\":{\"pending\":[\"\\u25cb\",{\"pulse\":1.4}]}}");

    try harness.startRun();
    try harness.apply(.{ .tool_call = .{
        .call_id = try dupe("call"),
        .name = try dupe("bash"),
        .summary = try .init(gpa, &.{.{ .text = "ls" }}),
    } });
    const tool = harness.tui.pane.feed.transcript.items.items[0].tool;
    try testing.expectEqual(transcripts.ToolResult.Held.hidden, tool.held);
    try testing.expectEqual(null, try harness.redrawDelay());

    while (tool.held == .hidden) try harness.applyUntilTick();
    try testing.expect(try harness.redrawDelay() != null);
}

test "a running call from replay stays visible immediately after replay_ended" {
    var sim: helpers.Sim = undefined;
    try sim.init(.{});
    defer sim.deinit();
    const io = try sim.io(0);
    var harness: Harness = undefined;
    try harness.init(io);
    defer harness.deinit();
    try harness.setSession("s1", "/tmp");
    try harness.tui.timers.start(&harness.tui.loop.queue);
    const gpa = testing.allocator;

    try harness.apply(.{ .replay_started = .{ .from = 0, .to = 60, .last = 60 } });
    try harness.apply(.{ .tool_call = .{
        .call_id = try dupe("replayed"),
        .name = try dupe("bash"),
        .summary = try .init(gpa, &.{.{ .text = "sleep 5" }}),
    } });
    try harness.apply(.{ .replay_ended = .{} });

    const tool = harness.tui.pane.feed.transcript.items.items[0].tool;
    try testing.expectEqual(transcripts.ToolResult.Held.none, tool.held);

    try harness.apply(.{ .tool_result = .{
        .call_id = try dupe("replayed"),
        .is_error = false,
        .summary = try .init(gpa, &.{}),
        .time = 0,
    } });
    try testing.expectEqual(transcripts.ToolResult.Held.none, tool.held);
    try testing.expectEqual(transcripts.ToolResult.VisualState.ok, tool.visualState());
}

test "color reports enable smooth RGB pulsing" {
    var sim: helpers.Sim = undefined;
    try sim.init(.{});
    defer sim.deinit();
    const io = try sim.io(0);
    var harness: Harness = undefined;
    try harness.init(io);
    defer harness.deinit();
    try harness.tui.timers.start(&harness.tui.loop.queue);
    const gpa = testing.allocator;
    try harness.setOptions("{\"marks\":{\"running\":[\"\\u25cf\",{\"pulse\":1.4}]}}");

    const now = std.Io.Clock.real.now(io).toMilliseconds();
    try harness.runAgent(harness.tui.rootId(), now, "");
    try harness.apply(.{
        .tool_call = .{
            .call_id = try dupe("c1"),
            .name = try dupe("bash"),
            .summary = try .init(gpa, &.{.{ .text = "sleep 1" }}),
        },
    });
    try harness.apply(.{ .tool_started = .{ .call_id = try dupe("c1"), .started_ms = now, .actions = &.{} } });
    try harness.showTools();
    try testing.expectEqual(harness.untilStep(350), try harness.redrawDelay());

    try testing.expect(try harness.tui.handle(.{ .color_report = .{ .kind = .bg, .value = .{ 20, 24, 30 } } }));
    const blue: vaxis.Color.Report = .{ .kind = .{ .index = 4 }, .value = .{ 110, 175, 255 } };
    try testing.expect(try harness.tui.handle(.{ .color_report = blue }));
    try testing.expectEqual(harness.untilStep(ui_spinner.pulse_redraw_ms), try harness.redrawDelay());
}

test "native kitty animations suppress fast redraw ticks for border spinners, tools, and jobs" {
    var sim: helpers.Sim = undefined;
    try sim.init(.{});
    defer sim.deinit();
    const io = try sim.io(0);
    var harness: Harness = undefined;
    try harness.init(io);
    defer harness.deinit();
    try harness.setSession("s1", "/tmp");
    try harness.tui.timers.start(&harness.tui.loop.queue);
    const gpa = testing.allocator;

    const now = std.Io.Clock.real.now(io).toMilliseconds();
    harness.tui.palette.record(.{ .kind = .bg, .value = .{ 20, 24, 30 } });
    harness.tui.palette.record(.{ .kind = .{ .index = 4 }, .value = .{ 110, 175, 255 } });
    harness.graphics = .animations;

    try harness.runAgent(harness.tui.rootId(), now, "Thinking");
    try harness.tui.showChrome();
    try testing.expectEqual(null, try harness.redrawDelay());

    try harness.apply(.{ .tool_call = .{
        .call_id = try dupe("c1"),
        .name = try dupe("bash"),
        .summary = try .init(gpa, &.{.{ .text = "sleep 5" }}),
    } });
    try harness.showTools();
    try testing.expectEqual(null, try harness.redrawDelay());
    try harness.apply(.{ .tool_started = .{
        .call_id = try dupe("c1"),
        .started_ms = now,
        .actions = &.{},
    } });
    try testing.expectEqual(harness.untilStep(std.time.ms_per_s), try harness.redrawDelay());

    try harness.apply(.{ .tool_result = .{
        .call_id = try dupe("c1"),
        .is_error = false,
        .summary = try .init(gpa, &.{}),
        .time = 0,
    } });
    const call = harness.tui.pane.feed.transcript.items.items[0].tool;
    while (call.held == .running) try harness.applyUntilTick();
    try harness.endTurn();

    const job = try makeJob(gpa, "s1/1", "c1", "bash", "sleep 5", now);
    try harness.apply(.{ .job_started = job });
    harness.tui.jobs.items[0].started_ms = std.Io.Clock.real.now(io).toMilliseconds() - 500;
    try harness.tui.showChrome();
    try testing.expectEqual(@as(usize, 1), harness.tui.pane.view.job_rows.len);
    try testing.expectEqual(null, try harness.redrawDelay());
}

test "cap_kitty_graphics_features enables native animations and stops fast ticks once confirmed" {
    var sim: helpers.Sim = undefined;
    try sim.init(.{});
    defer sim.deinit();
    const io = try sim.io(0);
    var harness: Harness = undefined;
    try harness.init(io);
    defer harness.deinit();
    try harness.setSession("s1", "/tmp");
    try harness.tui.timers.start(&harness.tui.loop.queue);
    const gpa = testing.allocator;
    try harness.setOptions("{\"marks\":{\"background\":[\"\\u25c9\",{\"pulse\":1.4}]}}");

    harness.tui.palette.record(.{ .kind = .bg, .value = .{ 20, 24, 30 } });
    harness.tui.palette.record(.{ .kind = .fg, .value = .{ 220, 220, 220 } });

    const now = std.Io.Clock.real.now(io).toMilliseconds();
    const job = try makeJob(gpa, "s1/1", "c1", "bash", "sleep 5", now);
    try harness.apply(.{ .job_started = job });
    harness.tui.jobs.items[0].started_ms = std.Io.Clock.real.now(io).toMilliseconds() - 500;
    try harness.tui.showChrome();

    harness.tui.opened = true;
    defer harness.tui.opened = false;
    harness.tui.vx.caps.kitty_graphics = true;
    harness.tui.vx.caps.kitty_graphics_features = .{ .placeholders = true, .animation = true, .compose = true };
    harness.tui.vx.caps.kitty_graphics_features_guessed = true;

    harness.tui.syncGraphicsCaps();
    try testing.expect(!harness.tui.icons.native_animation);
    try testing.expectEqual(harness.untilStep(ui_spinner.pulse_redraw_ms), try harness.redrawDelay());

    harness.tui.dirty = false;
    harness.tui.urgent_frame = false;
    const confirmed: vaxis.graphics.kitty.Features = .{ .animation = true };
    harness.tui.vx.caps.kitty_graphics_features = confirmed;
    harness.tui.vx.caps.kitty_graphics_features_guessed = false;
    try testing.expect(try harness.tui.handle(.{ .cap_kitty_graphics_features = confirmed }));
    try testing.expect(harness.tui.icons.native_animation);
    try testing.expect(harness.tui.dirty);
    try testing.expect(harness.tui.urgent_frame);
    try testing.expectEqual(null, try harness.redrawDelay());
}

test "a notice shows in the feeds of the agents it lists, or in every feed" {
    var harness: Harness = undefined;
    try splitHarness(testing.io, &harness);
    defer harness.deinit();
    const tui = harness.tui;
    const root = tui.pane.feed;
    try tui.openPane("s/1", .vertical);
    const child = tui.pane.feed;
    try tui.openPane("s/2", .vertical);
    const other = tui.pane.feed;

    const about = try testing.allocator.alloc([]const u8, 1);
    about[0] = try dupe("s/1");
    var careful: protocol.Notice = try .initPlain(testing.allocator, .warning, "careful");
    careful.agents = about;
    try harness.apply(.{ .notice = careful });
    try testing.expectEqual(0, root.transcript.items.items.len);
    try testing.expectEqual(0, other.transcript.items.items.len);
    try testing.expectEqualStrings("careful", child.transcript.items.items[0].notice.text());

    try harness.apply(.{ .notice = try .initPlain(testing.allocator, .info, "hello") });
    for ([_]*Feed{ root, child, other }) |feed| {
        const items = feed.transcript.items.items;
        try testing.expectEqualStrings("hello", items[items.len - 1].notice.text());
    }
}

test "panes on two agents number their images apart" {
    var harness: Harness = undefined;
    try splitHarness(testing.io, &harness);
    defer harness.deinit();
    const tui = harness.tui;
    const root = tui.pane;
    try tui.openPane("s/1", .vertical);
    const first = (try root.feed.transcript.images.add(testing.allocator, images.test_png)).?;
    const second = (try tui.pane.feed.transcript.images.add(testing.allocator, images.test_png)).?;
    try testing.expect(first.id != second.id);
}

/// A TUI on a vaxis screen with kitty graphics, whose output goes to `out`.
const GraphicsHarness = struct {
    harness: Harness,
    env_map: std.process.Environ.Map,
    out: std.Io.Writer.Allocating,
    /// Whether frames show images with Unicode placeholders.
    placeholders: bool,

    fn init(self: *GraphicsHarness, io: std.Io) !void {
        try splitHarness(io, &self.harness);
        errdefer self.harness.deinit();
        self.env_map = try testing.environ.createMap(testing.allocator);
        errdefer self.env_map.deinit();
        self.out = .init(testing.allocator);
        errdefer self.out.deinit();
        self.placeholders = false;
        const tui = self.harness.tui;
        tui.vx = try vaxis.init(io, testing.allocator, &self.env_map, .{});
        errdefer tui.vx.deinit(testing.allocator, &self.out.writer);
        try tui.vx.resize(testing.allocator, &self.out.writer, .{ .rows = 4, .cols = 10, .x_pixel = 0, .y_pixel = 0 });
        try tui.vx.enterAltScreen(&self.out.writer);
        tui.vx.caps.kitty_graphics = true;
        tui.vx.caps.kitty_graphics_features = .{ .placeholders = true, .animation = true, .compose = true };
        tui.icons.ids.vx = &tui.vx;
        tui.workspace.setVaxis(&tui.vx);
        tui.icons.native_animation = true;
        try self.frame(&.{});
    }

    fn deinit(self: *GraphicsHarness) void {
        const tui = self.harness.tui;
        tui.icons.detach();
        tui.workspace.setVaxis(null);
        tui.vx.deinit(testing.allocator, &self.out.writer);
        self.out.deinit();
        self.env_map.deinit();
        self.harness.deinit();
        self.* = undefined;
    }

    /// Renders a frame that shows the images `ids`, and keeps only its output.
    fn frame(self: *GraphicsHarness, ids: []const u32) !void {
        self.out.clearRetainingCapacity();
        const tui = self.harness.tui;
        tui.dirty = false;
        tui.urgent_frame = false;
        tui.vx.screen.clear();
        for (ids, 0..) |id, col| try tui.vx.screen.addImage(.{
            .img_id = id,
            .col = @intCast(col),
            .placeholder = self.placeholders,
        });
        try tui.renderFrame(&self.out.writer, 0);
    }

    fn evicted(self: *GraphicsHarness, id: u32) !void {
        try testing.expect(try self.harness.tui.handle(.{ .graphics_reply = .{ .image_id = id, .err = .not_found } }));
    }

    /// How many commands of the last frame start with `prefix` and are for image `id`.
    fn commands(self: *GraphicsHarness, prefix: []const u8, id: u32) !usize {
        const wanted = try testing.allocator.print("i={d}", .{id});
        defer testing.allocator.free(wanted);
        var count: usize = 0;
        var parts = std.mem.splitSequence(u8, self.out.written(), "\x1b_G");
        _ = parts.next();
        while (parts.next()) |part| {
            const end = std.mem.findAny(u8, part, ";\x1b") orelse part.len;
            if (!std.mem.startsWith(u8, part, prefix)) continue;
            var fields = std.mem.splitScalar(u8, part[0..end], ',');
            while (fields.next()) |field| {
                if (std.mem.eql(u8, field, wanted)) count += 1;
            }
        }
        return count;
    }

    /// Checks that one synchronized update holds all output of the last frame.
    fn expectOneUpdate(self: *GraphicsHarness) !void {
        const out = self.out.written();
        try testing.expectStringStartsWith(out, vaxis.ctlseqs.sync_set);
        try testing.expectEqual(1, std.mem.count(u8, out, vaxis.ctlseqs.sync_set));
        try testing.expectEqual(1, std.mem.count(u8, out, vaxis.ctlseqs.sync_reset));
        const end = std.mem.find(u8, out, vaxis.ctlseqs.sync_reset) orelse return error.TestUnexpectedResult;
        try testing.expect(std.mem.findPos(u8, out, end, "\x1b_G") == null);
    }

    fn addPicture(self: *GraphicsHarness) !u32 {
        const tui = self.harness.tui;
        const picture = try tui.pane.feed.transcript.images.add(testing.allocator, images.test_png);
        return (picture orelse return error.TestUnexpectedResult).id;
    }
};

test "a transcript image that the terminal evicted is sent and placed again" {
    for ([_]bool{ false, true }) |placeholders| {
        var graphics: GraphicsHarness = undefined;
        try graphics.init(testing.io);
        defer graphics.deinit();
        graphics.placeholders = placeholders;
        const tui = graphics.harness.tui;
        const id = try graphics.addPicture();

        try graphics.frame(&.{id});
        try testing.expectEqual(1, try graphics.commands("f=100", id));
        try testing.expectEqual(1, try graphics.commands("a=p", id));
        try graphics.frame(&.{id});
        try testing.expectEqual(0, try graphics.commands("", id));

        try graphics.evicted(id);
        try graphics.evicted(id);
        try testing.expect(tui.needsFrame());
        try graphics.frame(&.{id});
        try testing.expectEqual(1, try graphics.commands("f=100", id));
        try testing.expectEqual(1, try graphics.commands("a=p", id));
        try graphics.frame(&.{id});
        try testing.expectEqual(0, try graphics.commands("", id));
    }
}

test "an icon that the terminal evicted is sent and placed again" {
    var graphics: GraphicsHarness = undefined;
    try graphics.init(testing.io);
    defer graphics.deinit();
    const tui = graphics.harness.tui;
    const id = (try tui.icons.resolve("copy", .default, &tui.palette, .{ .width = 10, .height = 20 })).?.id;

    try graphics.frame(&.{ id, id });
    try testing.expectEqual(1, try graphics.commands("f=32", id));
    try testing.expectEqual(2, try graphics.commands("a=p", id));

    try graphics.evicted(id);
    try testing.expect(tui.needsFrame());
    try graphics.frame(&.{ id, id });
    try testing.expectEqual(1, try graphics.commands("f=32", id));
    try testing.expectEqual(2, try graphics.commands("a=p", id));
}

test "an animated icon that the terminal evicted gets its frames again" {
    var graphics: GraphicsHarness = undefined;
    try graphics.init(testing.io);
    defer graphics.deinit();
    const tui = graphics.harness.tui;
    const cell: vxfw.Size = .{ .width = 10, .height = 20 };
    const id = (try tui.icons.resolveSpinner(80, 0, .default, &tui.palette, cell)).?.id;

    try graphics.frame(&.{id});
    const frames = try graphics.commands("a=f", id);
    try testing.expectEqual(ui_icons.spinner_frame_count - 1, frames);

    try graphics.evicted(id);
    try graphics.frame(&.{id});
    try testing.expectEqual(1, try graphics.commands("f=32", id));
    try testing.expectEqual(frames, try graphics.commands("a=f", id));
    try testing.expectEqual(1, try graphics.commands("a=a", id));
    try testing.expectEqual(1, try graphics.commands("a=p", id));
}

test "an image that the terminal rejects is not sent forever" {
    var graphics: GraphicsHarness = undefined;
    try graphics.init(testing.io);
    defer graphics.deinit();
    const tui = graphics.harness.tui;
    const picture = try graphics.addPicture();
    const icon = (try tui.icons.resolve("copy", .default, &tui.palette, .{ .width = 10, .height = 20 })).?.id;

    for ([_]u32{ picture, icon }) |id| {
        try graphics.frame(&.{id});
        var resent: usize = 0;
        for (0..20) |_| {
            try graphics.evicted(id);
            if (!tui.needsFrame()) break;
            try graphics.frame(&.{id});
            resent += try graphics.commands("f=", id);
        }
        try testing.expectEqual(3, resent);
        try testing.expect(!tui.needsFrame());

        try graphics.frame(&.{});
        try graphics.frame(&.{id});
        try graphics.evicted(id);
        try graphics.frame(&.{id});
        try testing.expectEqual(1, try graphics.commands("f=", id));
    }
}

test "image uploads and deletes are part of the frame's synchronized update" {
    var graphics: GraphicsHarness = undefined;
    try graphics.init(testing.io);
    defer graphics.deinit();
    const tui = graphics.harness.tui;
    const feed = tui.pane.feed;
    const cell: vxfw.Size = .{ .width = 10, .height = 20 };
    const old = try graphics.addPicture();
    const old_icon = (try tui.icons.resolveSpinner(80, 0, .default, &tui.palette, cell)).?.id;
    try graphics.frame(&.{ old, old_icon });
    try graphics.expectOneUpdate();

    feed.transcript.images.clear(testing.allocator);
    try testing.expect(try tui.icons.configure(true, &.{.{ .name = "custom", .source = "M4 4L20 20" }}));
    const picture = try graphics.addPicture();
    const icon = (try tui.icons.resolveSpinner(80, 0, .default, &tui.palette, cell)).?.id;
    try graphics.frame(&.{ picture, icon });

    for ([_]u32{ old, old_icon }) |id| try testing.expectEqual(1, try graphics.commands("a=d,d=I", id));
    for ([_]u32{ picture, icon }) |id| try testing.expectEqual(1, try graphics.commands("f=", id));
    try graphics.expectOneUpdate();
}

test "a graphics reply for an unknown image or another error requests no frame" {
    var graphics: GraphicsHarness = undefined;
    try graphics.init(testing.io);
    defer graphics.deinit();
    const tui = graphics.harness.tui;
    const id = try graphics.addPicture();
    try graphics.frame(&.{id});

    try graphics.evicted(id + 1);
    try testing.expect(!tui.needsFrame());
    try testing.expect(try tui.handle(.{ .graphics_reply = .{ .image_id = id, .err = .invalid } }));
    try testing.expect(!tui.needsFrame());
    try testing.expect(try tui.handle(.{ .graphics_reply = .{ .image_id = id } }));
    try testing.expect(!tui.needsFrame());
}

test "the images of a hidden tab stay in the terminal without placements" {
    for ([_]bool{ false, true }) |placeholders| {
        var graphics: GraphicsHarness = undefined;
        try graphics.init(testing.io);
        defer graphics.deinit();
        graphics.placeholders = placeholders;
        const tui = graphics.harness.tui;
        const id = try graphics.addPicture();
        try graphics.frame(&.{id});
        try testing.expectEqual(1, try graphics.commands("a=p", id));

        try tui.openPane("s/1", .tab);
        try graphics.frame(&.{});
        try testing.expectEqual(1, try graphics.commands("a=d,d=i", id));
        try testing.expectEqual(0, try graphics.commands("a=d,d=I", id));

        try tui.showTab(0);
        try graphics.frame(&.{id});
        try testing.expectEqual(0, try graphics.commands("f=", id));
        try testing.expectEqual(1, try graphics.commands("a=p", id));
    }
}

test "images that leave the transcript of a hidden tab are freed" {
    var graphics: GraphicsHarness = undefined;
    try graphics.init(testing.io);
    defer graphics.deinit();
    const tui = graphics.harness.tui;
    const feed = tui.pane.feed;
    const id = try graphics.addPicture();
    try graphics.frame(&.{id});

    try tui.openPane("s/1", .tab);
    feed.transcript.images.clear(testing.allocator);
    try graphics.frame(&.{});
    try testing.expectEqual(1, try graphics.commands("a=d,d=I", id));
    try graphics.frame(&.{});
    try testing.expectEqual(0, try graphics.commands("", id));
}

test "closing the TUI frees the images of each tab and the icons" {
    var graphics: GraphicsHarness = undefined;
    try graphics.init(testing.io);
    defer graphics.deinit();
    const tui = graphics.harness.tui;
    const cell: vxfw.Size = .{ .width = 10, .height = 20 };
    const hidden = try graphics.addPicture();
    const retired = (try tui.icons.resolve("copy", .default, &tui.palette, cell)).?.id;
    try graphics.frame(&.{ hidden, retired });

    try tui.openPane("s/1", .tab);
    const shown = try graphics.addPicture();
    try testing.expect(try tui.icons.configure(true, &.{.{ .name = "custom", .source = "M4 4L20 20" }}));
    const icon = (try tui.icons.resolve("copy", .default, &tui.palette, cell)).?.id;
    try graphics.frame(&.{ shown, icon });
    const unsent = (try tui.icons.resolve("check", .default, &tui.palette, cell)).?.id;
    try testing.expect(try tui.icons.configure(true, &.{}));

    graphics.out.clearRetainingCapacity();
    try tui.freeImages(&graphics.out.writer);
    for ([_]u32{ hidden, shown }) |id| try testing.expectEqual(1, try graphics.commands("a=d,d=I", id));
    try testing.expect(std.mem.find(u8, graphics.out.written(), vaxis.ctlseqs.sync_set) == null);

    graphics.out.clearRetainingCapacity();
    try tui.vx.render(&graphics.out.writer);
    try testing.expectEqual(1, try graphics.commands("a=d,d=I", icon));
    for ([_]u32{ retired, unsent }) |id| try testing.expectEqual(0, try graphics.commands("", id));
}

test "dropping a feed defers image deletion into the next synchronized update" {
    var graphics: GraphicsHarness = undefined;
    try graphics.init(testing.io);
    defer graphics.deinit();
    const tui = graphics.harness.tui;

    try tui.openPane("s/1", .tab);
    const id = try graphics.addPicture();
    const feed = tui.pane.feed;
    try graphics.frame(&.{id});
    try testing.expectEqual(1, try graphics.commands("f=100", id));

    tui.dropFeed(feed);
    try graphics.frame(&.{});
    try graphics.expectOneUpdate();
    try testing.expectEqual(1, try graphics.commands("a=d,d=I", id));
    try graphics.frame(&.{});
    try testing.expectEqual(0, try graphics.commands("", id));
}

test "leaving the screen frees the images of each tab and the icons" {
    var graphics: GraphicsHarness = undefined;
    try graphics.init(testing.io);
    defer graphics.deinit();
    const tui = graphics.harness.tui;
    const hidden = try graphics.addPicture();
    try graphics.frame(&.{hidden});

    try tui.openPane("s/1", .tab);
    const icon = (try tui.icons.resolve("copy", .default, &tui.palette, .{ .width = 10, .height = 20 })).?.id;
    try graphics.frame(&.{icon});

    graphics.out.clearRetainingCapacity();
    try tui.leaveScreen(&graphics.out.writer);
    for ([_]u32{ hidden, icon }) |id| try testing.expectEqual(1, try graphics.commands("a=d,d=I", id));

    try tui.vx.enterAltScreen(&graphics.out.writer);
    try graphics.frame(&.{icon});
    try testing.expectEqual(1, try graphics.commands("f=", icon));
    try testing.expectEqual(1, try graphics.commands("a=p", icon));
}

test "scroll actions defer large uncached image uploads until the settle window elapses" {
    var sim: helpers.Sim = undefined;
    try sim.init(.{});
    defer sim.deinit();
    const io = try sim.io(0);
    var harness: Harness = undefined;
    try harness.init(io);
    defer harness.deinit();
    const tui = harness.tui;

    const t0 = std.Io.Clock.awake.now(io).nanoseconds;
    try testing.expectEqual(@as(?u32, null), tui.imageSettleDelayMs(t0));

    try harness.key(vaxis.Key.page_up);
    try testing.expectEqual(@as(?u32, 75), tui.imageSettleDelayMs(t0));
    try testing.expectEqual(@as(?u32, 25), tui.imageSettleDelayMs(t0 + 50 * std.time.ns_per_ms));
    try testing.expectEqual(@as(?u32, null), tui.imageSettleDelayMs(t0 + 75 * std.time.ns_per_ms));
}

test "a call that runs in a pane without the focus turns the spinner" {
    var harness: Harness = undefined;
    try splitHarness(testing.io, &harness);
    defer harness.deinit();
    const tui = harness.tui;
    const root = tui.pane;
    try tui.openPane("s/1", .vertical);
    try tui.focusPane(root);
    const gpa = testing.allocator;

    try harness.runAgent("s/1", test_started_ms, "");
    try harness.applyFor("s/1", .{ .tool_call = .{
        .call_id = try dupe("c1"),
        .name = try dupe("bash"),
        .summary = try .init(gpa, &.{.{ .text = "sleep 1" }}),
    } });
    try harness.applyFor("s/1", .{ .tool_started = .{ .call_id = try dupe("c1"), .started_ms = 0, .actions = &.{} } });
    try harness.showTools();
    try testing.expect(try harness.redrawDelay() != null);
}

test "ctrl+t and ctrl+p cycle reasoning level and model with wraparound" {
    var harness: Harness = undefined;
    try harness.init(testing.io);
    defer harness.deinit();
    const tui = harness.tui;
    const gpa = testing.allocator;
    const choices = try gpa.alloc(protocol.Session.Choice, 2);
    choices[0] = .{ .name = try dupe("fake/a"), .levels = try gpa.dupe(protocol.Level, &.{ .low, .high }) };
    choices[1] = .{ .name = try dupe("fake/b") };
    tui.session.?.models = choices;
    try harness.apply(.{ .selection = .{ .agent = try dupe(""), .model = try dupe("fake/a"), .level = .low } });
    const last = struct {
        fn of(h: *Harness) protocol.Request.Method {
            return h.sent.requests.items[h.sent.requests.items.len - 1].method;
        }
    };

    try testing.expect(try tui.handle(ctrl('t')));
    try testing.expectEqual(protocol.Level.high, last.of(&harness).agent_update.level.?);
    try harness.respond(.ok);
    try harness.apply(.{ .selection = .{ .agent = try dupe(""), .model = try dupe("fake/a"), .level = .high } });
    try testing.expect(try tui.handle(ctrl('t')));
    try testing.expectEqual(protocol.Level.low, last.of(&harness).agent_update.level.?);
    try harness.respond(.ok);

    try testing.expect(try tui.handle(ctrl('p')));
    try testing.expectEqualStrings("fake/b", last.of(&harness).agent_update.model.?);
    try harness.respond(.ok);
    try harness.apply(.{ .selection = .{ .agent = try dupe(""), .model = try dupe("fake/b"), .level = null } });
    const sent = harness.sent.requests.items.len;
    try testing.expect(try tui.handle(ctrl('t')));
    try testing.expectEqual(sent, harness.sent.requests.items.len);
    try testing.expect(try tui.handle(ctrl('p')));
    try testing.expectEqualStrings("fake/a", last.of(&harness).agent_update.model.?);
    try harness.respond(.ok);

    const next = try gpa.alloc(protocol.Session.Choice, 2);
    next[0] = .{ .name = try dupe("fake/b") };
    next[1] = .{ .name = try dupe("fake/c") };
    try harness.apply(.{ .models = next });
    try testing.expect(try tui.handle(ctrl('p')));
    try testing.expectEqualStrings("fake/c", last.of(&harness).agent_update.model.?);
    try harness.respond(.ok);
}

test "a child agent's selection shows in its pane, where ctrl+t steps from its level" {
    var harness: Harness = undefined;
    try harness.init(testing.io);
    defer harness.deinit();
    const tui = harness.tui;
    const gpa = testing.allocator;
    const choices = try gpa.alloc(protocol.Session.Choice, 2);
    choices[0] = .{ .name = try dupe("fake") };
    choices[1] = .{ .name = try dupe("model-b"), .levels = try gpa.dupe(protocol.Level, &.{ .low, .high }) };
    tui.session.?.models = choices;
    try harness.setSession("s", "/tmp");
    const root = tui.pane;
    try tui.openPane("s/1", .vertical);
    const child = tui.pane;
    try harness.apply(.{ .agent_started = .{
        .agent = .{
            .id = try dupe("s/1"),
            .call_id = try dupe("c"),
            .parent = try dupe("s"),
            .name = try dupe("default"),
            .title = try dupe("look"),
            .cwd = try dupe(""),
            .model = try dupe("model-b"),
            .level = .high,
        },
    } });

    try harness.apply(.{ .selection = .{ .agent = try dupe("s/1"), .model = try dupe("model-b"), .level = .high } });
    try testing.expectEqualStrings("fake", tui.session.?.model);
    try testing.expectEqual(0, root.feed.transcript.items.items.len);
    try testing.expectEqualStrings("model-b • high", child.feed.transcript.items.items[0].notice.text());

    try testing.expect(try tui.handle(ctrl('t')));
    const sent = lastMethod(&harness).agent_update;
    try testing.expectEqualStrings("s/1", sent.agent);
    try testing.expectEqual(protocol.Level.low, sent.level.?);
}

test "a dialog names the agent that asks once the session has child agents" {
    var harness: Harness = undefined;
    try harness.init(testing.io);
    defer harness.deinit();
    const tui = harness.tui;
    try harness.setSession("s", "/tmp");
    try harness.apply(.{ .agent_started = .{
        .agent = .{
            .id = try dupe("s"),
            .call_id = try dupe(""),
            .parent = try dupe(""),
            .name = try dupe("default"),
            .title = try dupe("main"),
            .cwd = try dupe(""),
        },
    } });
    try harness.apply(.{ .dialog_opened = try (protocol.Dialog{
        .id = 1,
        .agent = "s",
        .questions = &.{.{ .header = "Allow?" }},
    }).dupe(testing.allocator) });
    try testing.expectEqualStrings("", tui.dialogs.top().?.label);

    try harness.apply(.{ .agent_started = .{
        .agent = .{
            .id = try dupe("s/1"),
            .call_id = try dupe("c"),
            .parent = try dupe("s"),
            .name = try dupe("reviewer"),
            .title = try dupe(""),
            .cwd = try dupe(""),
        },
    } });
    try harness.apply(.{ .dialog_opened = try (protocol.Dialog{
        .id = 2,
        .agent = "s/1",
        .questions = &.{.{ .header = "Allow?" }},
    }).dupe(testing.allocator) });
    try testing.expectEqualStrings("reviewer", tui.dialogs.top().?.label);
}

test "a new selection shows as a notice" {
    var harness: Harness = undefined;
    try harness.init(testing.io);
    defer harness.deinit();
    const tui = harness.tui;
    try testing.expectEqualStrings("fake", tui.session.?.model);
    try testing.expectEqual(null, tui.session.?.level);

    try harness.apply(.{ .selection = .{ .agent = try dupe(""), .model = try dupe("model-b"), .level = .high } });
    try testing.expectEqualStrings("model-b", tui.session.?.model);
    try testing.expectEqual(protocol.Level.high, tui.session.?.level.?);
    const first = tui.pane.feed.transcript.items.items[0].notice;
    try testing.expectEqual(protocol.Notice.Kind.info, first.kind);
    try testing.expectEqualStrings("model-b • high", first.text());

    try harness.apply(.{ .selection = .{ .agent = try dupe(""), .model = try dupe("plain"), .level = null } });
    try testing.expectEqualStrings("plain", tui.session.?.model);
    try testing.expectEqual(null, tui.session.?.level);
    try testing.expectEqualStrings("plain", tui.pane.feed.transcript.items.items[1].notice.text());
}

test "default chrome shows only activity and spinner, and options expand session templates" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var harness: Harness = undefined;
    harness.sent = .{};
    harness.answered = 0;
    harness.tui = try Tui.init(testing.allocator, testing.io);
    defer harness.deinit();
    harness.tui.pane.feed.activity = .{ .timing = .{ .delay_ms = 0 } };
    harness.tui.home = "/home/u";
    try harness.tui.attach(harness.sent.sink());
    const choices = try testing.allocator.alloc(protocol.Session.Choice, 1);
    choices[0] = .{ .name = try dupe("fake/model"), .cost = .{ .input = 1, .output = 2 } };
    try harness.respond(.{ .attach = .{
        .snapshot = .{
            .session = .{
                .model = try dupe("fake/model"),
                .cwd = try dupe("/home/u/src"),
                .models = choices,
            },
        },
    } });
    try harness.withKey(false, "ctrl+g", "git.status", "");

    try expectChrome(arena, harness.tui, &.{}, &.{""});
    try testing.expectEqual(@as(usize, 0), harness.tui.pane.view.borders[1].len);

    var used: protocol.Used = .{};
    try used.map.put(
        testing.allocator,
        try dupe("fake/model"),
        .{ .input = 12_000, .output = 1_200, .cache_read = 8_300 },
    );
    try harness.apply(.{ .usage = .{
        .model = try dupe("fake/model"),
        .request = .{ .input = 3 },
        .session = used,
        .cost = .{ .usd = 0.0144 },
        .context_tokens = 45_000,
        .context_window = 1_048_576,
    } });
    try harness.runAgent(harness.tui.rootId(), test_started_ms, "Working");
    const list = try testing.allocator.alloc(protocol.Available, 2);
    list[0] = .{ .name = try dupe("interrupt"), .label = try dupe("interrupt") };
    // A command of an extension stays out of the borders, though a key runs it.
    list[1] = .{ .name = try dupe("git.status"), .label = try dupe("status"), .source = .extension };
    try harness.apply(.{ .actions = list });

    try expectChrome(arena, harness.tui, &.{}, &.{"  Working "});
    try testing.expectEqual(@as(usize, 0), harness.tui.pane.view.borders[1].len);

    try harness.setOptions(
        \\{"footer":[["$cwd"],[
        \\  ["(↑$usage.input )(↓$usage.output )(R$usage.cache_read )(\\$$usage.cost )",
        \\   "($usage.context.percent%/$usage.context.window)"],
        \\  "$model"
        \\]],
        \\ "editor":{"top":["( $spinner $activity.text )"]}}
    );
    try expectChrome(
        arena,
        harness.tui,
        &.{ &.{"~/src"}, &.{ "↑12k ↓1.2k R8.3k $0.014 4.3%/1M", "fake/model" } },
        &.{"  Working "},
    );
}

fn expectChrome(
    arena: std.mem.Allocator,
    tui: *const Tui,
    footer: []const []const []const u8,
    top: []const []const u8,
) !void {
    try testing.expectEqual(footer.len, tui.screen.footer_rows.len);
    for (footer, tui.screen.footer_rows) |want, row| {
        try testing.expectEqual(want.len, row.len);
        for (want, row) |text, segment| try testing.expectEqualStrings(text, try row_view.plain(arena, segment));
    }
    try testing.expectEqual(top.len, tui.pane.view.borders[0].len);
    for (top, tui.pane.view.borders[0]) |text, segment| try testing.expectEqualStrings(
        text,
        try row_view.plain(arena, segment),
    );
}

test "shift tab cycles the thinking display, which starts at the thinking option" {
    var harness: Harness = undefined;
    try harness.init(testing.io);
    defer harness.deinit();
    const tui = harness.tui;
    const shift_tab: Event = .{ .key_press = .{ .codepoint = vaxis.Key.tab, .mods = .{ .shift = true } } };

    try testing.expectEqual(.hidden, tui.pane.feed.transcript.thinking);
    try testing.expect(try tui.handle(shift_tab));
    try testing.expectEqual(.collapsed, tui.pane.feed.transcript.thinking);
    try testing.expect(try tui.handle(shift_tab));
    try testing.expectEqual(.expanded, tui.pane.feed.transcript.thinking);
    try testing.expect(try tui.handle(shift_tab));
    try testing.expectEqual(.hidden, tui.pane.feed.transcript.thinking);
    try testing.expect(tui.pane.editor.isEmpty());

    try harness.setOptions("{\"thinking\":\"collapsed\"}");
    try testing.expectEqual(.collapsed, tui.pane.feed.transcript.thinking);
    try testing.expect(try tui.handle(shift_tab));
    try harness.setOptions("{\"thinking\":\"collapsed\",\"open_call_rows\":4}");
    try testing.expectEqual(.expanded, tui.pane.feed.transcript.thinking);
}

test "ctrl o cycles the tools display, which starts at the tools option" {
    var harness: Harness = undefined;
    try harness.init(testing.io);
    defer harness.deinit();
    const tui = harness.tui;

    try testing.expectEqual(.coalesced, tui.pane.feed.transcript.tools);
    try testing.expect(try tui.handle(ctrl('o')));
    try testing.expectEqual(.collapsed, tui.pane.feed.transcript.tools);
    try testing.expect(try tui.handle(ctrl('o')));
    try testing.expectEqual(.expanded, tui.pane.feed.transcript.tools);
    try testing.expect(try tui.handle(ctrl('o')));
    try testing.expectEqual(.coalesced, tui.pane.feed.transcript.tools);

    try harness.setOptions("{\"tools\":\"expanded\"}");
    try testing.expectEqual(.expanded, tui.pane.feed.transcript.tools);
}

test "toggle_timestamps flips the timestamps, which start at the timestamps option" {
    var harness: Harness = undefined;
    try harness.init(testing.io);
    defer harness.deinit();
    const tui = harness.tui;
    try harness.setKeys(&.{
        .{ .key = "f1", .action = "tui.toggle_timestamps" },
    });

    try testing.expect(!tui.pane.view.timestamps);
    try testing.expect(try tui.handle(.{ .key_press = .{ .codepoint = vaxis.Key.f1 } }));
    try testing.expect(tui.pane.view.timestamps);
    try testing.expect(try tui.handle(.{ .key_press = .{ .codepoint = vaxis.Key.f1 } }));
    try testing.expect(!tui.pane.view.timestamps);

    try harness.setOptions("{\"timestamps\":true}");
    try testing.expect(tui.pane.view.timestamps);
}

test "the divider option sets the pause before a prompt's rule, and 0 turns rules off" {
    var harness: Harness = undefined;
    try harness.init(testing.io);
    defer harness.deinit();
    const tui = harness.tui;

    try testing.expectEqual(900 * std.time.ms_per_s, tui.pane.view.look.divider_ms);
    try harness.setOptions("{\"divider\":60}");
    try testing.expectEqual(60 * std.time.ms_per_s, tui.pane.view.look.divider_ms);
    try harness.setOptions("{\"divider\":0}");
    try testing.expectEqual(0, tui.pane.view.look.divider_ms);
}

test "set_view sets the thinking and tools display, also while a dialog is open" {
    var harness: Harness = undefined;
    try harness.init(testing.io);
    defer harness.deinit();
    const tui = harness.tui;
    try harness.setKeys(&.{
        .{ .key = "f1", .action = "tui.set_view", .args = "{\"tools\":\"expanded\"}" },
        .{ .key = "f2", .action = "tui.set_view", .args = "{\"thinking\":\"collapsed\",\"tools\":\"collapsed\"}" },
        .{ .key = "f3", .action = "tui.set_view", .args = "{\"tools\":\"open\"}" },
    });

    try testing.expect(try tui.handle(.{ .key_press = .{ .codepoint = vaxis.Key.f1 } }));
    try testing.expectEqual(.expanded, tui.pane.feed.transcript.tools);
    try testing.expectEqual(.hidden, tui.pane.feed.transcript.thinking);

    try harness.apply(try dialogOpen(.{ .id = 5, .questions = &.{.{
        .header = "Pick",
        .options = &.{ .{ .label = "one" }, .{ .label = "two" } },
    }} }));
    try testing.expect(try tui.handle(.{ .key_press = .{ .codepoint = vaxis.Key.f2 } }));
    try testing.expectEqual(.collapsed, tui.pane.feed.transcript.tools);
    try testing.expectEqual(.collapsed, tui.pane.feed.transcript.thinking);

    try testing.expect(try tui.handle(.{ .key_press = .{ .codepoint = vaxis.Key.f3 } }));
    try testing.expectEqual(.collapsed, tui.pane.feed.transcript.tools);
    const items = tui.pane.feed.transcript.items.items;
    try testing.expectEqualStrings("Unknown tools display \"open\"", items[items.len - 1].notice.text());
}

test "a prompt submitted during a turn waits below the transcript and then runs" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    var harness: Harness = undefined;
    try harness.init(testing.io);
    defer harness.deinit();
    const tui = harness.tui;

    try tui.pane.editor.insert("first");
    try harness.key(vaxis.Key.enter);
    try harness.apply(.{ .user_message = .{ .queue_ref = 3, .queued = true, .text = try dupe("first") } });
    try harness.respond(.ok);
    try harness.startRun();
    try harness.apply(.{ .user_message = .{ .id = 3, .queue_ref = 3, .time = 0 } });
    try harness.apply(.{ .text_delta = try dupe("one") });
    try tui.pane.editor.insert("second");
    try harness.key(vaxis.Key.enter);
    try harness.respond(.ok);
    try testing.expectEqual(@as(usize, 0), tui.pane.feed.queued.items.len);
    try harness.apply(.{ .user_message = .{ .queue_ref = 4, .queued = true, .text = try dupe("second") } });

    try harness.expectSubmitted(&.{ "first", "second" });
    try testing.expect(tui.pane.editor.isEmpty());
    try testing.expectEqual(@as(usize, 1), tui.pane.feed.queued.items.len);
    try testing.expectEqualStrings("second", tui.pane.feed.queued.items[0].message.prompt.text);
    try testing.expectEqualStrings("first", tui.pane.feed.transcript.items.items[0].user.text);
    try testing.expectEqual(@as(usize, 2), tui.pane.feed.transcript.items.items.len);

    var screen: Fixture = undefined;
    try screen.init(10, 40);
    defer screen.deinit();
    try tui.draw(screen.win);
    var line: u16 = 0;
    while (line < 10 and !std.mem.startsWith(u8, try screen.row(line, arena_state.allocator()), "\u{2503} second")) {
        line += 1;
    }
    try testing.expect(line < 10);
    try testing.expectEqual(view_theme.default.queued.fg, screen.style(0, line).fg);
    try testing.expect(screen.style(2, line).dim);
    try testing.expect(screen.style(2, line).italic);
    var reply: u16 = 0;
    while (reply < 10 and !std.mem.startsWith(u8, try screen.row(reply, arena_state.allocator()), "  one")) {
        reply += 1;
    }
    try testing.expect(reply < line);

    try harness.apply(.{ .user_message = .{ .id = 4, .queue_ref = 4, .time = 0 } });
    try harness.apply(.{ .text_delta = try dupe("two") });
    try harness.endTurn();
    try testing.expectEqual(@as(usize, 0), tui.pane.feed.queued.items.len);
    try testing.expectEqualStrings("second", tui.pane.feed.transcript.items.items[2].user.text);
}

test "a refused prompt goes back to a pane on the agent it was sent to" {
    var harness: Harness = undefined;
    try splitHarness(testing.io, &harness);
    defer harness.deinit();
    const tui = harness.tui;
    const root = tui.pane;
    try tui.openPane("s/1", .vertical);
    const child = tui.pane;
    while (harness.answered < harness.sent.requests.items.len) try harness.respond(.ok);

    try child.editor.insert("go");
    try harness.key(vaxis.Key.enter);
    try tui.focusPane(root);
    try harness.respond(.{ .err = .refused });
    try testing.expectEqualStrings("go", child.editor.slice());
    try testing.expect(root.editor.isEmpty());

    try tui.focusPane(child);
    try harness.key(vaxis.Key.enter);
    try tui.closePane(child);
    try harness.respond(.{ .err = .refused });
    try testing.expectEqualStrings("go", root.editor.slice());
}

test "a prompt that the core has no room or no model for goes back to the editor with a message" {
    var harness: Harness = undefined;
    try harness.init(testing.io);
    defer harness.deinit();
    const tui = harness.tui;

    tui.core = refusing;
    try tui.pane.editor.insert("go");
    try harness.key(vaxis.Key.enter);
    try testing.expectEqualStrings("go", tui.pane.editor.slice());
    try harness.expectToast(.err, Tui.busy);

    tui.core = harness.sent.sink();
    try harness.key(vaxis.Key.enter);
    try testing.expect(tui.pane.editor.isEmpty());
    try tui.pane.editor.insert("draft");
    try harness.respond(.{ .err = .refused });
    try testing.expectEqualStrings("go\n\ndraft", tui.pane.editor.slice());
    try harness.expectToast(.err, "Too many queued prompts; try again later");
    try testing.expectEqual(@as(usize, 0), tui.pane.feed.queued.items.len);

    tui.pane.editor.clear();
    try tui.pane.editor.insert("again");
    try harness.key(vaxis.Key.enter);
    try harness.respond(.{ .err = .no_model });
    try testing.expectEqualStrings("again", tui.pane.editor.slice());
    try testing.expectEqualStrings("No model can be used yet", tui.pane.feed.transcript.items.items[0].notice.text());
}

test "an interrupt puts the returned prompts before the draft in the editor" {
    var harness: Harness = undefined;
    try harness.init(testing.io);
    defer harness.deinit();
    const tui = harness.tui;

    try harness.startRun();
    try harness.allow(&.{"interrupt"});
    for ([_][]const u8{ "second", "  ", "third" }) |prompt| {
        try tui.pane.editor.insert(prompt);
        try harness.key(vaxis.Key.enter);
        try harness.respond(.ok);
    }
    try tui.pane.editor.insert("draft");
    try harness.key(vaxis.Key.escape);
    try testing.expectEqual(@as(usize, 1), harness.sent.count(.action_run));
    try harness.respond(.ok);
    try harness.apply(.{ .prompts_returned = .{
        .queue_refs = try testing.allocator.dupe(u32, &.{ 1, 2, 3 }),
        .text = try dupe("second\n\nthird"),
    } });

    try testing.expectEqualStrings("second\n\nthird\n\ndraft", tui.pane.editor.slice());
    try testing.expectEqual(@as(usize, 0), tui.pane.feed.queued.items.len);

    tui.core = refusing;
    try harness.key(vaxis.Key.escape);
    try harness.expectToast(.err, Tui.busy);
}

test "the footer option takes the place of the footer of the TUI, and unknown options are ignored" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var harness: Harness = undefined;
    try harness.init(testing.io);
    defer harness.deinit();

    var screen: Fixture = undefined;
    try screen.init(6, 20);
    defer screen.deinit();
    try harness.tui.draw(screen.win);
    try testing.expectStringStartsWith(try screen.row(5, arena), "────");

    try harness.setOptions("{\"footer\":[[\"fake · /tmp\",\"1%\"]]}");
    try harness.tui.draw(screen.win);
    try testing.expectEqualStrings("fake · /tmp       1%", try screen.row(5, arena));

    try harness.setOptions("{\"sidebar\":1,\"footer\":[[\"one\"],[\"two\"]]}");
    try harness.tui.draw(screen.win);
    try testing.expectEqualStrings("one", std.mem.trimEnd(u8, try screen.row(4, arena), " "));
    try testing.expectEqualStrings("two", std.mem.trimEnd(u8, try screen.row(5, arena), " "));
}

test "the footer shows the values that the core published last" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var harness: Harness = undefined;
    try harness.init(testing.io);
    defer harness.deinit();

    var screen: Fixture = undefined;
    try screen.init(6, 20);
    defer screen.deinit();
    try harness.setOptions("{\"footer\":[[\"$var.a ($var.b)\"]]}");
    try harness.apply(.{ .vars = .{ .text = try dupe("{\"a\":\"one\",\"b\":2}") } });
    try harness.tui.draw(screen.win);
    try testing.expectEqualStrings("one 2", std.mem.trimEnd(u8, try screen.row(5, arena), " "));

    try harness.apply(.{ .vars = .{ .text = try dupe("{\"b\":null}") } });
    try harness.tui.draw(screen.win);
    try testing.expectEqualStrings("one", std.mem.trimEnd(u8, try screen.row(5, arena), " "));

    try harness.apply(.messages_dropped);
    try testing.expectEqual(0, harness.tui.vars.count());
    try harness.apply(.{ .vars = .{ .text = try dupe("{\"b\":3}") } });
    try testing.expect(!harness.tui.vars.contains("a"));
    try testing.expect(harness.tui.vars.contains("b"));
}

test "each pane shows its own agent's values before the session's" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var harness: Harness = undefined;
    try harness.init(testing.io);
    defer harness.deinit();
    const tui = harness.tui;
    try harness.setSession("s", "/tmp");
    try tui.openPane("s/1", .vertical);
    try harness.apply(.{ .vars = .{ .text = try dupe("{\"phase\":\"session\"}") } });
    try harness.applyFor("s", .{ .agent_vars = .{ .text = try dupe("{\"phase\":\"root\"}") } });
    try harness.applyFor("s/1", .{ .agent_vars = .{ .text = try dupe("{\"phase\":\"child\"}") } });

    const Shown = struct {
        fn phase(at: std.mem.Allocator, ui: *Tui, id: []const u8) ![]const u8 {
            const status = try ui.feedStatus(at, ui.feedOf(id).?);
            const segment = try chrome.expandSegment(at, &.{.{ .span = .{ .text = "$var.phase" } }}, status);
            return segment[0].text;
        }
    };
    try testing.expectEqualStrings("root", try Shown.phase(arena, tui, "s"));
    try testing.expectEqualStrings("child", try Shown.phase(arena, tui, "s/1"));

    try harness.applyFor("s/1", .{ .agent_vars = .{ .text = try dupe("{\"phase\":null}") } });
    try testing.expectEqualStrings("session", try Shown.phase(arena, tui, "s/1"));

    try harness.apply(.messages_dropped);
    try testing.expectEqual(0, tui.feedOf("s").?.vars.count());
}

const test_started_ms: i64 = 1;

test "an attach that finds another UI attached ends the TUI" {
    var sent: Sent = .{};
    defer sent.deinit();
    const tui = try Tui.init(testing.allocator, testing.io);
    defer tui.deinit();

    try tui.attach(sent.sink());

    const id = sent.requests.items[0].id;
    try testing.expectError(
        error.AlreadyAttached,
        tui.handle(.{ .core = .{ .message = .{
            .response = .{ .id = id, .outcome = .{ .err = .{ .code = .already_attached } } },
        } } }),
    );
}

test "the limit of pending requests refuses interrupt while preserving prompt and detach slot" {
    var harness: Harness = undefined;
    try harness.init(testing.io);
    defer harness.deinit();
    const tui = harness.tui;
    try harness.startRun();
    try harness.allow(&.{"interrupt"});

    for (0..pending_max - 1) |_| {
        try tui.pane.editor.insert("p");
        try harness.key(vaxis.Key.enter);
    }
    try tui.pane.editor.insert("last");
    try harness.key(vaxis.Key.enter);
    try harness.key(vaxis.Key.escape);

    try testing.expectEqualStrings("last", tui.pane.editor.slice());
    try testing.expectEqual(pending_max - 1, harness.sent.count(.prompt_send));
    try testing.expectEqual(0, harness.sent.count(.action_run));
    try harness.expectToast(.err, Tui.busy);

    try tui.loop.postEvent(.{ .core = .{ .message = .{
        .response = .{ .id = tui.next_id, .outcome = .{ .result = .detach } },
    } } });
    tui.detach();
    try testing.expectEqual(1, harness.sent.count(.detach));
}

test "core exit returns each agent's prompts to a pane on that agent" {
    var harness: Harness = undefined;
    try splitHarness(testing.io, &harness);
    defer harness.deinit();
    const tui = harness.tui;
    const root = tui.pane;
    try tui.openPane("s/1", .vertical);
    const child = tui.pane;
    while (harness.answered < harness.sent.requests.items.len) try harness.respond(.ok);

    try harness.applyFor("s/1", .{ .user_message = .{ .queue_ref = 5, .queued = true, .text = try dupe("queued") } });
    try child.editor.insert("sent");
    try harness.key(vaxis.Key.enter);
    try tui.focusPane(root);
    try root.editor.insert("root");
    try harness.key(vaxis.Key.enter);

    try testing.expect(!try tui.handle(.{ .core_ended = try dupe("") }));
    try testing.expectEqualStrings("queued\n\nsent", child.editor.slice());
    try testing.expectEqualStrings("root", root.editor.slice());
}

test "core exit shows stderr notice, restores queued prompts and stops spinner" {
    var harness: Harness = undefined;
    try harness.init(testing.io);
    defer harness.deinit();
    const tui = harness.tui;
    try harness.startRun();
    try tui.pane.editor.insert("one");
    try harness.key(vaxis.Key.enter);
    try harness.apply(.{ .user_message = .{ .queue_ref = 6, .queued = true, .text = try dupe("one") } });
    try harness.respond(.ok);
    try tui.pane.editor.insert("two");
    try harness.key(vaxis.Key.enter);
    try tui.pane.editor.insert("draft");

    try testing.expect(!try tui.handle(.{ .core_ended = try dupe("warning: low\nerror: boom\n") }));

    try testing.expectEqual(Tui.Outcome.core_ended, tui.outcome);
    try testing.expectEqualStrings("one\n\ntwo\n\ndraft", tui.pane.editor.slice());
    try testing.expectEqual(null, tui.feedTurn(tui.pane.feed).started_ms);
    const notice = tui.pane.feed.transcript.items.items[tui.pane.feed.transcript.items.items.len - 1].notice;
    try testing.expectEqual(.err, notice.kind);
    try testing.expectEqualStrings("the core stopped: warning: low\nerror: boom", notice.text());

    // The next core shows what its session recorded, and the notice stays below it.
    var next: Sent = .{};
    defer next.deinit();
    try tui.attach(next.sink());
    try testing.expectEqual(1, next.count(.attach));
    const session: protocol.Session = .{ .model = try dupe("next"), .cwd = try dupe("/tmp") };
    try testing.expect(
        try tui.handle(
            .{
                .core = .{ .message = .{
                    .response = .{
                        .id = next.requests.items[0].id,
                        .outcome = .{ .result = .{ .attach = .{
                            .snapshot = .{ .session = session },
                        } } },
                    },
                } },
            },
        ),
    );
    try testing.expectEqualStrings("next", tui.session.?.model);
    try testing.expectEqual(2, next.count(.subscribe));
    const session_wide = for (next.requests.items) |request| {
        if (request.method == .subscribe) break request.method.subscribe;
    } else unreachable;
    try testing.expectEqual(null, session_wide.agent);
    for ([_]protocol.Event{ .agent_updated, .surface_updated, .dialog_opened }) |event| {
        try testing.expect(std.mem.findScalar(protocol.Event, session_wide.events.?, event) != null);
    }
    try testing.expect(std.mem.findScalar(protocol.Event, session_wide.events.?, .notice) == null);
    try testing.expectEqual(1, next.count(.replay));
    try harness.apply(.{ .replay_started = .{ .from = 0, .to = 60, .last = 60 } });
    try harness.apply(.{ .user_message = .{ .text = try dupe("earlier"), .time = 0 } });
    try harness.apply(.{ .replay_ended = .{} });
    const items = tui.pane.feed.transcript.items.items;
    try testing.expectEqual(3, items.len);
    try testing.expectEqualStrings("earlier", items[0].user.text);
    try testing.expectEqualStrings("the core stopped: warning: low\nerror: boom", items[1].notice.text());
    try testing.expectEqualStrings("The conversation above is what the session file recorded", items[2].notice.text());
    try testing.expectEqualStrings("one\n\ntwo\n\ndraft", tui.pane.editor.slice());
}

test "a core that ends during a replay draws again" {
    var harness: Harness = undefined;
    try harness.init(testing.io);
    defer harness.deinit();

    try harness.apply(.{ .replay_started = .{ .from = 0, .to = 60, .last = 60 } });
    try testing.expect(!try harness.tui.handle(.{ .core_ended = try dupe("") }));

    try testing.expect(harness.tui.needsFrame());
}

test "a core that ends without output is reported without a colon" {
    var harness: Harness = undefined;
    try harness.init(testing.io);
    defer harness.deinit();

    try testing.expect(!try harness.tui.handle(.{ .core_ended = try dupe(" \n") }));

    try testing.expectEqualStrings("the core stopped", harness.tui.pane.feed.transcript.items.items[0].notice.text());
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

test "a core that ends before it takes the attach request has failed with its reason" {
    const Refusing = struct {
        fn send(_: *anyopaque, _: protocol.Request) bool {
            return false;
        }
    };
    const tui = try Tui.init(testing.allocator, testing.io);
    defer tui.deinit();
    try testing.expect(tui.endSink().send(try dupe("cannot continue session s")));

    const outcome = try tui.run(.{ .ctx = tui, .sendFn = Refusing.send });

    try testing.expectEqual(Tui.Outcome.core_failed, outcome);
    try testing.expectEqualStrings("cannot continue session s", tui.end_reason.?);
}

test "detach stops waiting when the core ends" {
    var harness: Harness = undefined;
    try harness.init(testing.io);
    defer harness.deinit();

    try testing.expect(harness.tui.endSink().send(try dupe("gone")));
    harness.tui.detach();

    try testing.expectEqual(1, harness.sent.count(.detach));
}

const restart_key: Event = .{ .key_press = .{ .codepoint = 'r', .mods = .{ .ctrl = true, .shift = true } } };

test "ctrl r without shift does not restart" {
    var harness: Harness = undefined;
    try harness.init(testing.io);
    defer harness.deinit();

    try testing.expect(try harness.tui.handle(.{ .key_press = .{ .codepoint = 'r', .mods = .{ .ctrl = true } } }));
    try testing.expect(harness.tui.outcome != .restart);
}

test "ctrl+shift+r requests restart and exits TUI once answered" {
    var harness: Harness = undefined;
    try harness.init(testing.io);
    defer harness.deinit();
    const tui = harness.tui;

    try testing.expect(try tui.handle(restart_key));
    try testing.expectEqual(1, harness.sent.count(.restart));
    try testing.expect(tui.outcome != .restart);
    const sent = harness.sent.requests.items[harness.sent.requests.items.len - 1];
    const restart_ok: protocol.Response = .{
        .id = sent.id,
        .outcome = .{ .result = .{ .restart = .restarting } },
    };
    try testing.expect(!try tui.handle(.{ .core = .{ .message = .{ .response = restart_ok } } }));
    try testing.expectEqual(.restart, tui.outcome);

    // Latched restart keeps TUI running, shows status, sends force on second press, and exits on .restarting.
    var latched: Harness = undefined;
    try latched.init(testing.io);
    defer latched.deinit();
    try testing.expect(try latched.tui.handle(restart_key));
    const first = latched.sent.requests.items[latched.sent.requests.items.len - 1];
    try testing.expectEqual(.auto, first.method.restart.mode);
    try testing.expect(try latched.tui.handle(.{ .core = .{ .message = .{ .response = .{
        .id = first.id,
        .outcome = .{ .result = .{ .restart = .{
            .pending = try testing.allocator.dupe(u8, "end of step"),
        } } },
    } } } }));
    try testing.expect(latched.tui.outcome != .restart);
    try testing.expect(latched.tui.canRequest());
    try testing.expectEqual(.waiting, latched.tui.restart_state);
    try testing.expectEqualStrings("end of step", latched.tui.restart_reason.?);

    try testing.expect(try latched.tui.handle(restart_key));
    const second = latched.sent.requests.items[latched.sent.requests.items.len - 1];
    try testing.expectEqual(.force, second.method.restart.mode);
    try testing.expect(!try latched.tui.handle(.{ .core = .{ .message = .restarting } }));
    try testing.expectEqual(.restart, latched.tui.outcome);

    // If the core dies while a restart is in flight, restart_id clears so the next core accepts requests.
    var dead: Harness = undefined;
    try dead.init(testing.io);
    defer dead.deinit();
    try testing.expect(try dead.tui.handle(restart_key));
    try testing.expect(!dead.tui.canRequest());
    try testing.expect(!try dead.tui.handle(.{ .core_ended = try testing.allocator.dupe(u8, "") }));
    try testing.expect(dead.tui.canRequest());
}

test "esc cancels a pending restart before interrupting and leaves TUI running" {
    var harness: Harness = undefined;
    try harness.init(testing.io);
    defer harness.deinit();
    const tui = harness.tui;

    try testing.expect(try tui.handle(restart_key));
    const first = harness.sent.requests.items[harness.sent.requests.items.len - 1];
    try testing.expect(try tui.handle(.{ .core = .{ .message = .{ .response = .{
        .id = first.id,
        .outcome = .{ .result = .{ .restart = .{
            .pending = try testing.allocator.dupe(u8, "1 background job"),
        } } },
    } } } }));
    try testing.expectEqual(.waiting, tui.restart_state);
    try testing.expectEqualStrings("1 background job", tui.restart_reason.?);

    try harness.key(vaxis.Key.escape);
    try testing.expectEqual(2, harness.sent.count(.restart));
    const cancel_req = harness.sent.requests.items[harness.sent.requests.items.len - 1];
    try testing.expectEqual(.cancel, cancel_req.method.restart.mode);
    try testing.expect(tui.canRequest());

    try testing.expect(try tui.handle(.{ .core = .{ .message = .{ .response = .{
        .id = cancel_req.id,
        .outcome = .{ .result = .{ .restart = .cancelled } },
    } } } }));
    try testing.expect(tui.outcome != .restart);
    try testing.expectEqual(.none, tui.restart_state);
    try testing.expect(tui.restart_reason == null);

    try harness.apply(.{ .restart_pending = .{ .forcing = "" } });
    const restarts_before = harness.sent.count(.restart);
    try harness.key(vaxis.Key.escape);
    try testing.expectEqual(restarts_before, harness.sent.count(.restart));
}

test "TUI applies ui_options live and keeps running after in-place reload" {
    var harness: Harness = undefined;
    try harness.init(testing.io);
    defer harness.deinit();
    const tui = harness.tui;

    try testing.expect(tui.options.timestamps == false);
    try harness.apply(.{ .ui_options = .{ .text = try testing.allocator.dupe(u8, "{\"timestamps\":true}") } });
    try testing.expect(tui.options.timestamps == true);

    try testing.expect(try tui.handle(.{ .key_press = .{
        .codepoint = 'r',
        .mods = .{ .ctrl = true, .shift = true },
    } }));
    const req = harness.sent.requests.items[harness.sent.requests.items.len - 1];
    try testing.expect(try tui.handle(.{ .core = .{ .message = .{ .response = .{
        .id = req.id,
        .outcome = .{ .result = .{ .restart = .reloaded } },
    } } } }));
    try testing.expect(tui.outcome != .restart);
    try testing.expect(tui.restart_id == null);
    try testing.expectEqual(.none, tui.restart_state);
    try testing.expect(tui.restart_reason == null);
}

test "ctrl z suspends the TUI, which runs on after it and asks nothing of the core" {
    var harness: Harness = undefined;
    try harness.init(testing.io);
    defer harness.deinit();
    const sent = harness.sent.requests.items.len;

    const ctrl_z: vaxis.Key = .{ .codepoint = 'z', .mods = .{ .ctrl = true } };
    try testing.expectEqual(.@"suspend", try harness.tui.pressKey(ctrl_z));
    try testing.expect(harness.tui.pane.editor.isEmpty());
    try testing.expect(try harness.tui.handle(.{ .key_press = ctrl_z }));
    try testing.expectEqual(sent, harness.sent.requests.items.len);
}

test "TUI attaches with default options and renders with core-returned options" {
    var harness: Harness = undefined;
    try harness.init(testing.io);
    defer harness.deinit();
    const tui = harness.tui;
    const attach = harness.sent.requests.items[0].method.attach;
    try testing.expectEqualStrings("tui", attach.name);
    try testing.expectEqualStrings(
        try std.json.Stringify.valueAlloc(tui.look_arena.allocator(), tui_options.Options{}, .{}),
        attach.options.text,
    );
    try testing.expectEqualStrings("quit", attach.actions[0]);
    try testing.expectEqualStrings("clear_prompt", attach.actions[1]);
    const has_suspend = for (attach.actions) |action| {
        if (std.mem.eql(u8, action, "suspend")) break true;
    } else false;
    try testing.expect(has_suspend);

    try tui.attach(harness.sent.sink());
    try harness.respond(
        .{
            .attach = .{
                .options = .{ .text = try dupe("{\"marks\":{\"user\":\">\"},\"cursor\":{\"style\":\"block\"}}") },
                .snapshot = .{
                    .session = .{ .model = try dupe("fake"), .cwd = try dupe("/tmp") },
                },
            },
        },
    );
    try testing.expectEqualStrings(">", tui.pane.view.look.user.glyph);
    try testing.expectEqual(vaxis.Cell.CursorShape.block_blink, tui.pane.view.look.cursor);

    // Chrome-only option updates keep the cached frame surface and look intact.
    var screen: Fixture = undefined;
    try screen.init(14, 50);
    defer screen.deinit();
    try tui.draw(screen.win);
    try testing.expect(tui.pane.view.last != null);
    try harness.setOptions("{\"marks\":{\"user\":\">\"},\"cursor\":{\"style\":\"block\"},\"footer\":[[\"ok\"]]}");
    try testing.expect(tui.pane.view.last != null);
    try testing.expectEqualStrings(">", tui.pane.view.look.user.glyph);
    try testing.expect(tui.options.footer != null);

    try tui.attach(harness.sent.sink());
    try harness.respond(
        .{
            .attach = .{
                .options = .{ .text = try dupe("{\"cursor\":{\"style\":\"square\"}}") },
                .snapshot = .{
                    .session = .{ .model = try dupe("fake"), .cwd = try dupe("/tmp") },
                },
            },
        },
    );
    try testing.expectEqualStrings("\u{2503}", tui.pane.view.look.user.glyph);
    const items = tui.pane.feed.transcript.items.items;
    try testing.expectEqualStrings(
        "The TUI's options: cursor.style must be \"block\", \"beam\" or \"underline\"",
        items[items.len - 1].notice.text(),
    );
}

test "refused restart reports reason without exiting TUI" {
    var harness: Harness = undefined;
    try harness.init(testing.io);
    defer harness.deinit();
    const tui = harness.tui;

    try testing.expect(try tui.handle(restart_key));
    try tui.pane.editor.insert("later");
    try testing.expect(try tui.handle(.{ .key_press = .{ .codepoint = vaxis.Key.enter } }));
    try testing.expectEqual(0, harness.sent.count(.prompt_send));
    try harness.respond(.{ .err = .busy });
    try testing.expectEqualStrings(Tui.busy, (tui.toast orelse return error.TestUnexpectedResult).text);
    try testing.expect(try tui.handle(.{ .key_press = .{ .codepoint = vaxis.Key.enter } }));
    try testing.expectEqual(1, harness.sent.count(.prompt_send));
    try testing.expect(tui.outcome != .restart);
}

test "an attach response shows the dialogs of the session" {
    var harness: Harness = undefined;
    try harness.init(testing.io);
    defer harness.deinit();
    const tui = harness.tui;
    try tui.attach(harness.sent.sink());

    const shown = try testing.allocator.alloc(protocol.Dialog, 1);
    shown[0] = (try dialogOpen(.{ .id = 5, .questions = &.{.{ .options = &.{.{ .label = "one" }} }} })).dialog_opened;
    try harness.respond(.{ .attach = .{
        .snapshot = .{
            .session = .{ .model = try dupe("fake"), .cwd = try dupe("/tmp") },
            .dialogs = shown,
        },
    } });

    try testing.expect(!tui.dialogs.isEmpty());
}

test "the queue stays during a replay and clears after messages_dropped" {
    var harness: Harness = undefined;
    try harness.init(testing.io);
    defer harness.deinit();
    const queued = &harness.tui.pane.feed.queued;
    try harness.apply(.{ .user_message = .{ .queue_ref = 7, .queued = true, .text = try dupe("old") } });

    try harness.apply(.{ .replay_started = .{ .from = 0, .to = 60, .last = 60 } });
    try harness.apply(.{ .replay_ended = .{} });
    try testing.expectEqual(1, queued.items.len);

    try harness.apply(.messages_dropped);
    try testing.expectEqual(0, queued.items.len);
    for (0..2) |_| {
        try harness.apply(.{ .user_message = .{ .queue_ref = 8, .queued = true, .text = try dupe("next") } });
    }
    try testing.expectEqual(1, queued.items.len);
    try testing.expectEqualStrings("next", queued.items[0].message.prompt.text);
}

test "a queued post moves into the transcript, and a message without content leaves a gap or a placeholder" {
    var harness: Harness = undefined;
    try harness.init(testing.io);
    defer harness.deinit();
    const feed = harness.tui.pane.feed;
    try harness.apply(.{ .post = .{
        .queue_ref = 1,
        .queued = true,
        .name = try dupe("bg.ended"),
        .text = try dupe("job 1 ended"),
        .origin = .extension,
    } });
    try testing.expectEqual(0, feed.transcript.items.items.len);

    try harness.apply(.{ .post = .{ .id = 5, .queue_ref = 1, .time = 9 } });
    try testing.expectEqual(0, feed.queued.items.len);
    try testing.expectEqualStrings("job 1 ended", feed.transcript.items.items[0].aside.text);
    try testing.expectEqual(9, feed.transcript.items.items[0].aside.time);

    try harness.apply(.{ .user_message = .{ .id = 6, .queue_ref = 2, .time = 10 } });
    try testing.expectEqual(6, feed.transcript.items.items[1].gap.from);
    try harness.apply(.{ .user_message = .{ .queue_ref = 3, .time = 11 } });
    try testing.expectEqualStrings("A message is missing here", feed.transcript.items.items[2].aside.text);
}

test "a replay updates running tools' action hints only on replay_ended" {
    var harness: Harness = undefined;
    try harness.init(testing.io);
    defer harness.deinit();
    try harness.allow(&.{ "tool_stop", "interrupt" });

    try harness.apply(.{ .replay_started = .{ .from = 0, .to = 60, .last = 60 } });
    try harness.apply(.{ .tool_call = .{
        .call_id = try dupe("c1"),
        .name = try dupe("bash"),
        .summary = try .init(testing.allocator, &.{.{ .text = "sleep 10" }}),
    } });
    const tool_actions = try testing.allocator.alloc(protocol.Action, 1);
    tool_actions[0] = .{ .name = try dupe("tool_stop"), .label = try dupe("Stop") };
    try harness.apply(.{ .tool_started = .{
        .call_id = try dupe("c1"),
        .started_ms = 1000,
        .actions = tool_actions,
    } });
    const tool = harness.tui.pane.feed.transcript.items.items[0].tool;
    try testing.expectEqual(0, tool.action_hints.len);

    try harness.apply(.{ .replay_ended = .{} });
    try testing.expectEqual(1, tool.action_hints.len);
    try testing.expectEqualStrings("tool_stop", tool.action_hints[0].name);
}

test "messages_dropped mid-replay clears replaying and restores chrome updates" {
    var harness: Harness = undefined;
    try harness.init(testing.io);
    defer harness.deinit();

    try harness.apply(.{ .replay_started = .{ .from = 0, .to = 60, .last = 60 } });
    try testing.expect(harness.tui.pane.feed.replaying);

    try harness.apply(.messages_dropped);
    try testing.expect(!harness.tui.pane.feed.replaying);
    try testing.expect(harness.tui.needsFrame());
}

test "two running calls that offer the same action show it without a key" {
    var harness: Harness = undefined;
    try harness.init(testing.io);
    defer harness.deinit();
    try harness.allow(&.{ "tool_stop", "interrupt" });

    try harness.apply(.{ .tool_call = .{
        .call_id = try dupe("c1"),
        .name = try dupe("bash"),
        .summary = try .init(testing.allocator, &.{.{ .text = "first" }}),
    } });
    try harness.apply(.{ .tool_call = .{
        .call_id = try dupe("c2"),
        .name = try dupe("bash"),
        .summary = try .init(testing.allocator, &.{.{ .text = "second" }}),
    } });

    const a2 = try testing.allocator.alloc(protocol.Action, 1);
    a2[0] = .{ .name = try dupe("tool_stop"), .label = try dupe("Stop") };
    try harness.apply(.{ .tool_started = .{ .call_id = try dupe("c2"), .started_ms = 1000, .actions = a2 } });

    const a1 = try testing.allocator.alloc(protocol.Action, 1);
    a1[0] = .{ .name = try dupe("tool_stop"), .label = try dupe("Stop") };
    try harness.apply(.{ .tool_started = .{ .call_id = try dupe("c1"), .started_ms = 1100, .actions = a1 } });

    const c1 = harness.tui.pane.feed.transcript.items.items[0].tool;
    const c2 = harness.tui.pane.feed.transcript.items.items[1].tool;
    try testing.expect(c1.action_hints.len == 1 and c1.action_hints[0].key.len == 0);
    try testing.expect(c2.action_hints.len == 1 and c2.action_hints[0].key.len == 0);
}

test "agent messages collapse on replay and keep independent state during live updates" {
    var harness: Harness = undefined;
    try harness.init(testing.io);
    defer harness.deinit();
    const transcript = &harness.tui.pane.feed.transcript;

    for ([_]bool{ false, true }) |replay| {
        if (replay) try harness.apply(.{ .replay_started = .{ .from = 0, .to = 60, .last = 60 } });
        try harness.apply(.{ .post = .{
            .text = try dupe("first agent message"),
            .origin = .agent,
            .from_agent = try dupe("s/1"),
            .time = 1,
        } });
        if (replay) try harness.apply(.{ .replay_ended = .{} });
        try testing.expectEqual(@as(?bool, false), transcript_view.openState(&transcript.items.items[0]));
        transcript.toggleItem(0);
    }

    try harness.apply(.{ .post = .{
        .text = try dupe("second agent message"),
        .origin = .agent,
        .from_agent = try dupe("s/1"),
        .time = 2,
    } });
    try testing.expectEqual(@as(?bool, true), transcript_view.openState(&transcript.items.items[0]));
    try testing.expectEqual(@as(?bool, false), transcript_view.openState(&transcript.items.items[1]));
}

test "replay_started replaces pre-replay transcript items without dropping notices" {
    var harness: Harness = undefined;
    try harness.init(testing.io);
    defer harness.deinit();
    const tui = harness.tui;

    try harness.apply(.{ .notice = try .initPlain(testing.allocator, .warning, "startup warning") });
    try harness.apply(.{ .text_delta = try dupe("live before replay") });

    try harness.apply(.{ .replay_started = .{ .from = 0, .to = 60, .last = 60 } });
    try harness.apply(.{ .text_delta = try dupe("live before replay") });
    try harness.apply(.{ .replay_ended = .{} });

    const items = tui.pane.feed.transcript.items.items;
    try testing.expectEqual(@as(usize, 2), items.len);
    try testing.expectEqualStrings("startup warning", items[0].notice.text());
    try testing.expectEqualStrings("live before replay", items[1].assistant.text.items);
}

test "subscribe requests a paginated replay and scrolling near the top loads earlier pages without jumping" {
    var harness: Harness = undefined;
    try harness.init(testing.io);
    defer harness.deinit();
    const tui = harness.tui;

    // Initial subscribe must request a bounded replay page.
    const initial = blk: {
        for (harness.sent.requests.items) |req| {
            if (req.method == .replay) break :blk req.method.replay;
        }
        return error.TestUnexpectedResult;
    };
    try testing.expect(initial.limit != null);
    try testing.expectEqual(null, initial.to);

    // Deliver an initial page of 25 items that starts at id 42.
    try harness.apply(.{ .replay_started = .{ .from = 42, .to = 60, .last = 60 } });
    for (0..25) |i| {
        const msg = try testing.allocator.print("latest {d}", .{i});
        try harness.apply(.{ .user_message = .{ .text = msg, .time = @intCast(100 + i) } });
    }
    try harness.apply(.{ .replay_ended = .{ .from = 42, .to = 60, .last = 60 } });
    try testing.expectEqual(@as(usize, 26), tui.pane.feed.transcript.items.items.len);
    try testing.expect(tui.pane.view.follow);

    // Scroll near the top with a focused item; TUI requests the earlier page once.
    var screen: Fixture = undefined;
    try screen.init(12, 40);
    defer screen.deinit();
    tui.pane.view.follow = false;
    tui.pane.view.bars.scroll_view.scroll.top = 2;
    tui.pane.view.focus = .{ .index = 4, .group = false };
    const before_count = harness.sent.count(.replay);
    try tui.draw(screen.win);
    try testing.expectEqual(before_count + 1, harness.sent.count(.replay));
    const page_req = harness.sent.requests.items[harness.sent.requests.items.len - 1].method.replay;
    try testing.expectEqual(41, page_req.to);
    try testing.expectEqual(initial.limit, page_req.limit);

    // Repeating page_up while the page is in flight must not send a duplicate replay request.
    try harness.key(vaxis.Key.page_up);
    try tui.draw(screen.win);
    try testing.expectEqual(before_count + 1, harness.sent.count(.replay));

    // Deliver the earlier page. The focus stays on its item.
    const focused = tui.pane.view.focus.?.index;
    try harness.apply(.{ .replay_started = .{ .from = 0, .to = 41, .last = 60 } });
    try harness.apply(.{ .user_message = .{ .text = try dupe("old 0"), .time = 1 } });
    try harness.apply(.{ .user_message = .{ .text = try dupe("old 1"), .time = 2 } });
    try harness.apply(.{ .text_delta = try dupe("old reply") });
    try harness.apply(.{ .replay_ended = .{ .from = 0, .to = 41, .last = 60 } });

    const items = tui.pane.feed.transcript.items.items;
    try testing.expectEqual(@as(usize, 28), items.len);
    try testing.expectEqualStrings("old 0", items[0].user.text);
    try testing.expectEqualStrings("old 1", items[1].user.text);
    try testing.expectEqualStrings("old reply", items[2].assistant.text.items);
    try testing.expectEqualStrings("latest 0", items[3].user.text);
    try testing.expect(!tui.pane.view.follow);
    try testing.expectEqual(focused + 2, tui.pane.view.focus.?.index);

    // With the start loaded, further upward scrolls send no more replay requests.
    tui.pane.view.bars.scroll_view.scroll.top = 0;
    try harness.key(vaxis.Key.page_up);
    try testing.expectEqual(before_count + 1, harness.sent.count(.replay));
}

fn screenRow(screen: *Fixture, arena: std.mem.Allocator, text: []const u8) !u16 {
    for (0..screen.win.height) |line| {
        if (std.mem.find(u8, try screen.row(@intCast(line), arena), text) != null) return @intCast(line);
    }
    return error.TestUnexpectedResult;
}

fn applyPage(harness: *Harness, page: protocol.ReplayPage) !void {
    const from = page.from orelse return error.TestUnexpectedResult;
    const to = page.to orelse return error.TestUnexpectedResult;
    try harness.apply(.{ .replay_started = page });
    var id = from;
    while (id <= to) : (id += 1) {
        try harness.apply(.{ .user_message = .{
            .id = id,
            .text = try testing.allocator.print("entry {d}.", .{id}),
            .time = 1,
        } });
    }
    try harness.apply(.{ .replay_ended = page });
}

const SearchHarness = struct {
    harness: Harness,
    screen: Fixture,

    fn init(self: *SearchHarness, io: std.Io) !void {
        try self.harness.init(io);
        errdefer self.harness.deinit();
        try self.harness.setSession("s1", "/tmp");
        try self.screen.init(24, 120);
        errdefer self.screen.deinit();
        self.harness.tui.width = 120;
        self.harness.tui.height = 24;
        try applyPage(&self.harness, .{ .from = 1, .to = 40, .last = 40 });
        try self.draw();
    }

    fn deinit(self: *SearchHarness) void {
        self.screen.deinit();
        self.harness.deinit();
        self.* = undefined;
    }

    fn draw(self: *SearchHarness) !void {
        try self.harness.tui.draw(self.screen.win);
    }

    fn openKey(self: *SearchHarness) !void {
        const key: vaxis.Key = .{ .codepoint = 'f', .mods = .{ .ctrl = true, .shift = true } };
        try testing.expect(try self.harness.tui.handle(.{ .key_press = key }));
    }

    fn enter(self: *SearchHarness, text: []const u8) !void {
        try testing.expect(try self.harness.tui.handle(.{ .paste = try testing.allocator.dupe(u8, text) }));
    }

    fn sent(self: *SearchHarness) protocol.SearchRequest {
        return self.harness.sent.requests.getLast().method.search;
    }

    fn answer(self: *SearchHarness, hits: []const protocol.SearchResult.Hit) !void {
        const id = self.harness.sent.requests.getLast().id;
        const page = try owned.dupe(testing.allocator, protocol.SearchResult{ .hits = hits });
        try self.harness.apply(.{ .response = .{ .id = id, .outcome = .{ .result = .{ .search = page } } } });
        try self.draw();
    }

    fn hit(agent: []const u8, id: u32, after: []const u8) protocol.SearchResult.Hit {
        const snippet: protocol.SearchResult.Snippet = .{ .match = "entry", .after = after };
        return .{ .agent = agent, .kind = .user_message, .time = 1, .id = id, .snippet = snippet };
    }

    /// The text of the row that has the current match, before the side pane.
    fn current(self: *SearchHarness, arena: std.mem.Allocator) ![]const u8 {
        for (0..self.screen.win.height) |row| for (0..self.harness.tui.width) |col| {
            const cell = self.screen.win.readCell(@intCast(col), @intCast(row)) orelse continue;
            if (!std.meta.eql(cell.style, self.harness.tui.screen.theme.search_current)) continue;
            const text = try self.screen.row(@intCast(row), arena);
            const start = std.mem.find(u8, text, "entry") orelse continue;
            return std.mem.trim(u8, text[start..][0..9], " ");
        };
        return "";
    }

    /// The text of the cells that have `style`, before the side pane.
    fn styled(self: *SearchHarness, arena: std.mem.Allocator, style: vaxis.Style) ![]const u8 {
        var text: std.ArrayList(u8) = .empty;
        for (0..self.screen.win.height) |row| for (0..self.harness.tui.width) |col| {
            const cell = self.screen.win.readCell(@intCast(col), @intCast(row)) orelse continue;
            if (std.meta.eql(cell.style, style)) try text.appendSlice(arena, cell.char.grapheme);
        };
        return text.items;
    }

    fn rowWith(self: *SearchHarness, arena: std.mem.Allocator, text: []const u8) !i16 {
        for (0..self.screen.win.height) |row| {
            if (std.mem.find(u8, try self.screen.row(@intCast(row), arena), text) != null) return @intCast(row);
        }
        return error.NoRow;
    }
};

test "a search goes to the latest match, and down goes to the next match below" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var search: SearchHarness = undefined;
    try search.init(testing.io);
    defer search.deinit();
    const tui = search.harness.tui;

    try search.openKey();
    try search.enter("entry");
    try testing.expectEqualStrings("s1", search.sent().agent.?);
    try testing.expectEqualStrings("entry", search.sent().text);
    try search.answer(&.{
        SearchHarness.hit("s1", 40, " 40."),
        SearchHarness.hit("s1", 22, " 22."),
        SearchHarness.hit("s1", 3, " 3."),
    });
    try testing.expectEqualStrings("entry 40.", try search.current(arena));

    for ([_]struct { u21, []const u8 }{
        .{ vaxis.Key.up, "entry 22." },
        .{ vaxis.Key.up, "entry 3." },
        .{ vaxis.Key.up, "entry 3." },
        .{ vaxis.Key.down, "entry 22." },
        .{ vaxis.Key.enter, "entry 3." },
    }) |case| {
        try search.harness.key(case[0]);
        try search.draw();
        try testing.expectEqualStrings(case[1], try search.current(arena));
    }

    try search.harness.key(vaxis.Key.tab);
    try testing.expectEqualSlices(protocol.SearchRequest.Kind, &.{.user_message}, search.sent().kinds.?);
    try search.answer(&.{});
    try search.harness.key(vaxis.Key.escape);
    try testing.expect(!tui.search.open);
    try testing.expectEqual(0, tui.keymap.mode_depth);
}

test "the selected match is highlighted with the spaces at its ends" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var search: SearchHarness = undefined;
    try search.init(testing.io);
    defer search.deinit();

    try search.openKey();
    try search.enter("entry ");
    var hit = SearchHarness.hit("s1", 40, "40.");
    hit.snippet.match = "entry ";
    try search.answer(&.{hit});
    try testing.expectEqualStrings("entry ", try search.styled(arena, search.harness.tui.screen.theme.search_current));
}

test "the highlights stay until the core answers a changed search" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var search: SearchHarness = undefined;
    try search.init(testing.io);
    defer search.deinit();
    const theme = &search.harness.tui.screen.theme;

    try search.openKey();
    try search.enter("entry");
    try search.answer(&.{SearchHarness.hit("s1", 40, " 40.")});
    const others = try search.styled(arena, theme.search_match);
    try testing.expect(others.len > 0);

    try search.enter(" 40");
    try search.draw();
    try testing.expectEqualStrings("entry", try search.styled(arena, theme.search_current));
    try testing.expectEqualStrings(others, try search.styled(arena, theme.search_match));

    var hit = SearchHarness.hit("s1", 40, ".");
    hit.snippet.match = "entry 40";
    try search.answer(&.{hit});
    try testing.expectEqualStrings("entry 40", try search.styled(arena, theme.search_current));
    try testing.expectEqualStrings("", try search.styled(arena, theme.search_match));
}

test "a search of every agent lists the matches, and esc returns to the place it started from" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var search: SearchHarness = undefined;
    try search.init(testing.io);
    defer search.deinit();
    const tui = search.harness.tui;
    tui.pane.view.scrollToItem(9);
    try search.draw();
    const start = tui.pane.view.placeOf();
    try testing.expectEqual(9, start.id);

    try search.openKey();
    try search.openKey();
    try testing.expectEqual(null, search.sent().agent);
    try search.answer(&.{});
    try search.enter("entry");
    try search.answer(&.{
        SearchHarness.hit("s1", 40, " 40."),
        SearchHarness.hit("s1/2", 7, " 7 of the child"),
        SearchHarness.hit("s1", 30, " 30."),
    });
    try testing.expectEqual(start, tui.pane.view.placeOf());
    try testing.expect(tui.width < 120);

    const child = try search.rowWith(arena, "/2 ");
    const listed = tui.search.pane.rows.len;
    const over: vaxis.Mouse = .{ .col = 110, .row = child, .button = .none, .mods = .{}, .type = .motion };
    try testing.expect(try tui.handle(.{ .mouse = over }));
    try testing.expectEqual(vaxis.Mouse.Shape.pointer, tui.mouse_shape);
    try click(tui, child, 110);
    try search.draw();
    try testing.expectEqual(listed - 1, tui.search.pane.rows.len);

    try search.harness.key(vaxis.Key.up);
    try search.draw();
    try testing.expectEqualStrings("entry 30.", try search.current(arena));
    try search.harness.key(vaxis.Key.escape);
    try search.draw();
    try testing.expectEqual(120, tui.width);
    try testing.expectEqual(start, tui.pane.view.placeOf());
}

test "text typed during a failed search is searched" {
    var search: SearchHarness = undefined;
    try search.init(testing.io);
    defer search.deinit();
    try search.openKey();
    try search.enter("ent");
    try search.enter("ry");
    try testing.expectEqualStrings("ent", search.sent().text);
    try search.harness.apply(.{ .response = .{
        .id = search.harness.sent.requests.getLast().id,
        .outcome = .{ .err = .{ .code = .busy } },
    } });
    try testing.expectEqualStrings("entry", search.sent().text);
    try testing.expect(!search.harness.tui.search.failed);
}

test "a lost connection closes the search, and the next one sends a request" {
    var search: SearchHarness = undefined;
    try search.init(testing.io);
    defer search.deinit();
    const tui = search.harness.tui;
    try search.openKey();
    try search.enter("entry");
    tui.resetConnection();
    try testing.expect(!tui.search.open);
    try testing.expectEqual(0, tui.keymap.mode_depth);
    try search.draw();

    tui.attached = true;
    const sent = search.harness.sent.count(.search);
    try search.openKey();
    try testing.expectEqual(sent + 1, search.harness.sent.count(.search));
    try testing.expectEqualStrings("entry", search.sent().text);
}

test "a paste goes to the dialog that is open over a search" {
    var search: SearchHarness = undefined;
    try search.init(testing.io);
    defer search.deinit();
    const tui = search.harness.tui;
    try search.openKey();
    try search.harness.apply(try dialogOpen(.{ .id = 5, .questions = textQuestion("") }));
    try search.enter("answer");
    try testing.expectEqualStrings("answer", tui.dialogs.open.items[0].asked[0].texts[0].slice());
    try testing.expect(tui.search.editor.isEmpty());
}

test "a search runs the keys that show the key hints, and that quit" {
    var search: SearchHarness = undefined;
    try search.init(testing.io);
    defer search.deinit();
    const tui = search.harness.tui;
    try tui.useOptions(
        \\{"keys": [
        \\  {"key": "ctrl+shift+f", "action": "tui.search"},
        \\  {"key": "ctrl+/", "action": "tui.show_keys"},
        \\  {"key": "search/ctrl+q", "action": "tui.quit"}
        \\]}
    );
    try search.openKey();
    try testing.expect(tui.search.open);
    try search.enter("entry");
    for ([_]bool{ true, false }) |visible| {
        try testing.expect(try tui.handle(.{ .key_press = .{ .codepoint = '/', .mods = .{ .ctrl = true } } }));
        try testing.expectEqual(visible, tui.keymap.hints_visible);
    }
    try testing.expect(!try tui.handle(.{ .key_press = .{ .codepoint = 'q', .mods = .{ .ctrl = true } } }));
}

test "the wheel over the list of matches scrolls it and keeps the selected match" {
    var search: SearchHarness = undefined;
    try search.init(testing.io);
    defer search.deinit();
    const tui = search.harness.tui;
    var hits: [40]protocol.SearchResult.Hit = undefined;
    for (&hits, 0..) |*hit, index| hit.* = SearchHarness.hit("s1", @intCast(40 - index), "");
    try search.openKey();
    try search.openKey();
    try search.answer(&.{});
    try search.enter("entry");
    try search.answer(&hits);

    const list = &tui.search.pane.bars.scroll_view.scroll;
    const top = list.top;
    try testing.expect(top > 10);
    for (0..5) |_| {
        const wheel: vaxis.Mouse = .{ .col = 110, .row = 12, .button = .wheel_up, .mods = .{}, .type = .press };
        try testing.expect(try tui.handle(.{ .mouse = wheel }));
        try search.draw();
    }
    try testing.expect(list.top < top);
    try testing.expectEqual(0, tui.search.selected);
}

test "a page that arrives after a refresh fills its gap" {
    var harness: Harness = undefined;
    try harness.init(testing.io);
    defer harness.deinit();
    const feed = harness.tui.pane.feed;
    try harness.setSession("s1", "/tmp");
    try applyPage(&harness, .{ .from = 90, .to = 99, .last = 99 });
    feed.loading = null;
    try applyPage(&harness, .{ .from = 40, .to = 49, .last = 99 });
    const items = feed.transcript.items.items;
    try testing.expectEqual(22, items.len);
    try testing.expectEqual(39, items[0].gap.to);
    try testing.expectEqualStrings("entry 40.", items[1].user.text);
    try testing.expectEqual([2]u32{ 50, 89 }, [2]u32{ items[11].gap.from, items[11].gap.to });
    try testing.expectEqualStrings("entry 99.", items[21].user.text);
}

test "a jump into unloaded history loads the entries there, and rows on screen keep their place" {
    var harness: Harness = undefined;
    try harness.init(testing.io);
    defer harness.deinit();
    const tui = harness.tui;
    try harness.setSession("s1", "/tmp");
    var screen: Fixture = undefined;
    try screen.init(14, 40);
    defer screen.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    try applyPage(&harness, .{ .from = 5000, .to = 5030, .last = 5030 });
    try tui.draw(screen.win);
    const requests = harness.sent.count(.replay);
    const view = &tui.pane.view;
    const scroll = &view.bars.scroll_view.scroll;
    view.follow = false;
    scroll.* = .{ .top = 2, .vertical_offset = 500 };
    try tui.draw(screen.win);
    try testing.expectEqual(requests + 1, harness.sent.count(.replay));
    const middle = harness.sent.requests.getLast().method.replay;
    try testing.expectEqual(2048 + 500, middle.from);

    try applyPage(&harness, .{ .from = 2540, .to = 2600, .last = 5030 });
    try tui.draw(screen.win);
    _ = try screenRow(&screen, arena, "entry 2548.");
    try testing.expectEqual(requests + 1, harness.sent.count(.replay));

    view.scrollUp(20);
    try tui.draw(screen.win);
    const above = harness.sent.requests.getLast().method.replay;
    try testing.expectEqual(null, above.from);
    try testing.expectEqual(2539, above.to);
    const kept = try screenRow(&screen, arena, "entry 2541.");
    try applyPage(&harness, .{ .from = 2500, .to = 2539, .last = 5030 });
    try tui.draw(screen.win);
    try testing.expectEqual(kept, try screenRow(&screen, arena, "entry 2541."));

    const last = tui.pane.feed.transcript.indexOfEntry(2600) orelse return error.TestUnexpectedResult;
    scroll.* = .{ .top = @intCast(last - 1) };
    try tui.draw(screen.win);
    const below = harness.sent.requests.getLast().method.replay;
    try testing.expectEqual(2601, below.from);
    const first = try screenRow(&screen, arena, "entry 2599.");
    try applyPage(&harness, .{ .from = 2601, .to = 2640, .last = 5030 });
    try tui.draw(screen.win);
    try testing.expectEqual(first, try screenRow(&screen, arena, "entry 2599."));
    _ = try screenRow(&screen, arena, "entry 2601.");
}

test "drawing a frame does not unload the history that it shows" {
    var harness: Harness = undefined;
    try harness.init(testing.io);
    defer harness.deinit();
    const tui = harness.tui;
    try harness.setSession("s1", "/tmp");
    var screen: Fixture = undefined;
    try screen.init(14, 40);
    defer screen.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();

    try applyPage(&harness, .{ .from = 0, .to = 999, .last = 999 });
    try harness.apply(.{ .reply_started = .{ .time = 1 } });
    try harness.apply(.{ .text_delta = try dupe("- a **bold** answer\n\n```zig\nconst answer = 42;\n```") });
    try harness.apply(.{ .reply_finished = .{ .id = 1000 } });
    tui.max_loaded_bytes = 0;
    try tui.draw(screen.win);
    _ = try screenRow(&screen, arena_state.allocator(), "a bold answer");
    _ = try screenRow(&screen, arena_state.allocator(), "const answer = 42;");

    try tui.unloadHistory();
    try testing.expect(tui.pane.feed.hasGaps());
    try testing.expect(tui.dirty);
    try tui.draw(screen.win);
    _ = try screenRow(&screen, arena_state.allocator(), "const answer = 42;");
}

test "history that could not unload during a replay unloads after it" {
    var harness: Harness = undefined;
    try harness.init(testing.io);
    defer harness.deinit();
    const tui = harness.tui;
    try harness.setSession("s1", "/tmp");
    var screen: Fixture = undefined;
    try screen.init(14, 40);
    defer screen.deinit();
    try applyPage(&harness, .{ .from = 0, .to = 999, .last = 999 });
    try tui.draw(screen.win);
    tui.max_loaded_bytes = 0;
    const feed = tui.pane.feed;

    feed.replaying = true;
    try tui.unloadHistory();
    try testing.expect(!feed.hasGaps());
    feed.replaying = false;
    try tui.unloadHistory();
    try testing.expect(feed.hasGaps());
}

test "unloading history keeps the rows on screen, and scrolling back loads it again" {
    var harness: Harness = undefined;
    try harness.init(testing.io);
    defer harness.deinit();
    const tui = harness.tui;
    try harness.setSession("s1", "/tmp");
    var screen: Fixture = undefined;
    try screen.init(14, 40);
    defer screen.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    try applyPage(&harness, .{ .from = 0, .to = 999, .last = 999 });
    const feed = tui.pane.feed;
    const view = &tui.pane.view;
    view.follow = false;
    view.bars.scroll_view.scroll = .{ .top = 500 };
    try tui.draw(screen.win);
    const row = try screenRow(&screen, arena, "entry 501.");
    const total = view.row_cache.rowsBefore(1000);

    try testing.expect(try tui.unloadCold(feed, 0));
    try testing.expect(feed.transcript.items.items[0] == .gap);
    try tui.draw(screen.win);
    try testing.expectEqual(row, try screenRow(&screen, arena, "entry 501."));
    try testing.expectEqual(total, view.row_cache.rowsBefore(@intCast(feed.transcript.items.items.len)));

    const requests = harness.sent.count(.replay);
    view.scrollUp(40);
    try tui.draw(screen.win);
    try testing.expectEqual(requests + 1, harness.sent.count(.replay));
    const wanted = harness.sent.requests.getLast().method.replay;
    try testing.expect(wanted.to.? < 500);
}

test "a visible gap loads while following the bottom, without prefetching off-screen gaps" {
    var harness: Harness = undefined;
    try harness.init(testing.io);
    defer harness.deinit();
    const tui = harness.tui;
    try harness.setSession("s1", "/tmp");

    var tall: Fixture = undefined;
    try tall.init(30, 60);
    defer tall.deinit();

    const before_tall = harness.sent.count(.replay);
    try harness.apply(.{ .replay_started = .{ .from = 2000, .to = 2024, .last = 2024 } });
    for (0..24) |i| {
        const call_id = try testing.allocator.print("c{d}", .{i});
        defer testing.allocator.free(call_id);
        try harness.apply(.{ .tool_call = .{
            .id = @intCast(2000 + i),
            .call_id = try dupe(call_id),
            .name = try dupe("read"),
            .summary = try .init(testing.allocator, &.{.{ .text = "f.zig" }}),
        } });
        try harness.apply(.{ .tool_result = .{
            .call_id = try dupe(call_id),
            .is_error = false,
            .summary = try .init(testing.allocator, &.{}),
            .time = 10,
        } });
    }
    try harness.apply(.{ .reply_started = .{ .time = 20 } });
    try harness.apply(.{ .text_delta = try dupe("tail reply") });
    try harness.apply(.{ .reply_finished = .{ .id = 2024 } });
    try harness.apply(.{ .replay_ended = .{ .from = 2000, .to = 2024, .last = 2024 } });
    try testing.expectEqual(before_tall, harness.sent.count(.replay));

    try tui.draw(tall.win);
    try testing.expect(tui.pane.view.follow);
    try testing.expect(tui.pane.feed.transcript.items.items[0] == .gap);
    try testing.expect(tui.pane.feed.transcript.items.items[1] == .gap);
    try testing.expectEqual(before_tall + 1, harness.sent.count(.replay));
    const first = harness.sent.requests.getLast().method.replay;
    try testing.expectEqual(@as(?u32, null), first.from);
    try testing.expectEqual(@as(?u32, 1999), first.to);

    try harness.apply(.{ .replay_started = .{ .from = 1995, .to = 1999, .last = 2024 } });
    try harness.apply(.{ .user_message = .{ .id = 1999, .text = try dupe("earlier prompt"), .time = 5 } });
    try harness.apply(.{ .replay_ended = .{ .from = 1995, .to = 1999, .last = 2024 } });
    try tui.draw(tall.win);
    try testing.expect(tui.pane.view.follow);
    try testing.expectEqual(before_tall + 2, harness.sent.count(.replay));
    const second = harness.sent.requests.getLast().method.replay;
    try testing.expectEqual(@as(?u32, null), second.from);
    try testing.expectEqual(@as(?u32, 1994), second.to);

    var short: Fixture = undefined;
    try short.init(10, 60);
    defer short.deinit();
    try harness.apply(.{ .replay_started = .{ .from = 100, .to = 104, .last = 104 } });
    for (100..105) |id| {
        const text = try testing.allocator.print("line {d}", .{id});
        defer testing.allocator.free(text);
        try harness.apply(.{ .user_message = .{ .id = @intCast(id), .text = try dupe(text), .time = @intCast(id) } });
    }
    try harness.apply(.{ .replay_ended = .{ .from = 100, .to = 104, .last = 104 } });
    tui.pane.feed.loading = null;
    const before_short = harness.sent.count(.replay);
    try tui.draw(short.win);
    try testing.expect(tui.pane.view.follow);
    try testing.expectEqual(before_short, harness.sent.count(.replay));
    try testing.expectEqual(@as(?transcripts.Transcript.EntryRange, null), tui.pane.view.wantedEntries());
    tui.pane.view.follow = false;
    try testing.expect(tui.pane.view.wantedEntries() != null);
}

test "a gap that the core cannot send shows that it did not load and is not requested again" {
    var harness: Harness = undefined;
    try harness.init(testing.io);
    defer harness.deinit();
    const tui = harness.tui;
    try harness.setSession("s1", "/tmp");
    var screen: Fixture = undefined;
    try screen.init(14, 60);
    defer screen.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();

    try applyPage(&harness, .{ .from = 100, .to = 130, .last = 130 });
    tui.pane.view.follow = false;
    tui.pane.view.bars.scroll_view.scroll = .{ .top = 1 };
    try tui.draw(screen.win);
    const requests = harness.sent.count(.replay);
    try harness.apply(.{ .response = .{
        .id = harness.sent.requests.getLast().id,
        .outcome = .{ .err = .{ .code = .unknown_agent, .message = try dupe("cannot read it") } },
    } });
    tui.pane.view.bars.scroll_view.scroll = .{ .top = 0, .vertical_offset = 90 };
    try tui.draw(screen.win);
    _ = try screenRow(&screen, arena_state.allocator(), "did not load");
    try testing.expectEqual(requests, harness.sent.count(.replay));

    try applyPage(&harness, .{ .from = 100, .to = 130, .last = 130 });
    try testing.expect(tui.pane.feed.hasGaps());
}

test "an earlier page keeps queued prompts and live transcript items" {
    var harness: Harness = undefined;
    try harness.init(testing.io);
    defer harness.deinit();
    const tui = harness.tui;

    try harness.apply(.{ .user_message = .{ .queue_ref = 9, .queued = true, .text = try dupe("waiting") } });
    try harness.apply(.{ .user_message = .{ .text = try dupe("current"), .time = 50 } });

    try tui.pane.feed.transcript.addGapsBefore(42);
    tui.pane.feed.loading = .{ .id = 0, .range = .{ .to = 41 } };
    try harness.apply(.{ .replay_started = .{ .from = 7, .to = 41, .last = 60 } });
    try harness.apply(.{ .user_message = .{ .text = try dupe("earlier"), .time = 10 } });
    try harness.apply(.{ .replay_ended = .{ .from = 7, .to = 41, .last = 60 } });

    try testing.expectEqual(@as(usize, 1), tui.pane.feed.queued.items.len);
    try testing.expectEqualStrings("waiting", tui.pane.feed.queued.items[0].message.prompt.text);
    try testing.expectEqual(3, tui.pane.feed.transcript.items.items.len);
    try testing.expectEqual(6, tui.pane.feed.transcript.items.items[0].gap.to);
    try testing.expectEqualStrings("earlier", tui.pane.feed.transcript.items.items[1].user.text);
    try testing.expectEqualStrings("current", tui.pane.feed.transcript.items.items[2].user.text);
}

test "core ending during an earlier page frees staged items cleanly" {
    var harness: Harness = undefined;
    try harness.init(testing.io);
    defer harness.deinit();
    const tui = harness.tui;

    try harness.apply(.{ .user_message = .{ .text = try dupe("existing"), .time = 20 } });
    try harness.apply(.{ .tool_call = .{
        .call_id = try dupe("c1"),
        .name = try dupe("bash"),
        .summary = try .init(testing.allocator, &.{.{ .text = "sleep 10" }}),
    } });
    try tui.pane.feed.transcript.addGapsBefore(42);
    tui.pane.feed.loading = .{ .id = 0, .range = .{ .to = 41 } };
    try harness.apply(.{ .replay_started = .{ .from = 0, .to = 41, .last = 60 } });
    try harness.apply(.{ .user_message = .{ .text = try dupe("partial earlier"), .time = 10 } });

    try testing.expect(!try tui.handle(.{ .core_ended = try dupe("") }));
    try testing.expect(tui.needsFrame());
    try testing.expectEqual(0, tui.pane.feed.transcript.runningTools().len);
    try testing.expect(tui.pane.feed.transcript.tools_by_id.get("c1") == null);
}

test "streaming deltas pace to 60fps while interactive and non-delta events draw immediately" {
    var harness: Harness = undefined;
    try harness.init(testing.io);
    defer harness.deinit();
    const tui = harness.tui;

    // First frame draws immediately.
    const t0: i64 = 1_000_000_000;
    try harness.apply(.{ .text_delta = try dupe("hello") });
    try testing.expectEqual(@as(?u32, null), tui.frameDeferMs(t0));
    tui.last_frame_ns = t0;
    tui.urgent_frame = false;

    // Another streaming delta 5ms later defers by the remaining 11ms.
    try harness.apply(.{ .text_delta = try dupe(" world") });
    try testing.expectEqual(@as(?u32, 11), tui.frameDeferMs(t0 + 5 * std.time.ns_per_ms));

    // Once 16ms have elapsed, the streaming frame draws immediately.
    try testing.expectEqual(@as(?u32, null), tui.frameDeferMs(t0 + 16 * std.time.ns_per_ms));

    // A non-streaming event (such as a keypress) forces an immediate frame even at +5ms.
    try harness.key(vaxis.Key.down);
    try testing.expectEqual(@as(?u32, null), tui.frameDeferMs(t0 + 5 * std.time.ns_per_ms));

    // Tool result also forces an immediate frame.
    tui.last_frame_ns = t0;
    tui.urgent_frame = false;
    try harness.apply(.{ .text_delta = try dupe("!") });
    try testing.expectEqual(@as(?u32, 12), tui.frameDeferMs(t0 + 4 * std.time.ns_per_ms));
    try harness.apply(.{ .notice = try .initPlain(testing.allocator, .info, "done") });
    try testing.expectEqual(@as(?u32, null), tui.frameDeferMs(t0 + 4 * std.time.ns_per_ms));

    // Spinner animation ticks also respect the 60fps pacing window.
    tui.last_frame_ns = t0;
    tui.urgent_frame = false;
    try testing.expect(try tui.handle(.{ .tick = tui.screen.redrawTimer() }));
    try testing.expectEqual(@as(?u32, 12), tui.frameDeferMs(t0 + 4 * std.time.ns_per_ms));
}

test "after messages_dropped, the TUI requests a replay that replaces the transcript" {
    var harness: Harness = undefined;
    try harness.init(testing.io);
    defer harness.deinit();
    const tui = harness.tui;
    try harness.apply(.{ .text_delta = try dupe("old") });

    const before = harness.sent.count(.replay);
    try harness.apply(.messages_dropped);
    try testing.expectEqual(before + 1, harness.sent.count(.replay));
    try harness.apply(.{ .replay_started = .{ .from = 0, .to = 60, .last = 60 } });
    try testing.expectEqual(0, tui.pane.feed.transcript.items.items.len);
    try harness.apply(.{ .user_message = .{ .text = try dupe("go"), .time = 10 } });
    try harness.apply(.{ .text_delta = try dupe("done") });
    try harness.apply(.{ .user_message = .{ .text = try dupe("more"), .time = 20 } });
    try testing.expect(!tui.needsFrame());
    try harness.key(vaxis.Key.down);
    try testing.expect(!tui.needsFrame());
    try harness.apply(.{ .replay_ended = .{} });
    try testing.expect(tui.needsFrame());

    const items = tui.pane.feed.transcript.items.items;
    try testing.expectEqual(3, items.len);
    try testing.expectEqualStrings("go", items[0].user.text);
    try testing.expectEqualStrings("done", items[1].assistant.text.items);
    try testing.expectEqualStrings("more", items[2].user.text);
    try testing.expectEqual(10, items[0].user.time);
    try testing.expectEqual(20, items[2].user.time);
}

test "messages_dropped clears stale usage from the footer while later usage restores it" {
    var harness: Harness = undefined;
    try harness.init(testing.io);
    defer harness.deinit();
    const tui = harness.tui;

    try harness.setOptions("{\"footer\":[[\"(↑$usage.input)\"]]}");

    var used: meter.Used = .{};
    try used.map.put(testing.allocator, try dupe("fake/model"), .{ .input = 1000, .output = 200 });
    try harness.apply(.{ .usage = .{
        .model = try dupe("fake/model"),
        .request = .{ .input = 1000, .output = 200 },
        .session = used,
        .context_tokens = 1000,
        .context_window = 100_000,
    } });
    try testing.expect(tui.screen.footer_rows[0][0].len > 0);

    try harness.apply(.messages_dropped);
    try harness.apply(.{ .replay_started = .{ .from = 0, .to = 60, .last = 60 } });
    try harness.apply(.{ .replay_ended = .{} });
    try testing.expectEqual(@as(usize, 0), tui.screen.footer_rows[0][0].len);

    var restored: meter.Used = .{};
    try restored.map.put(testing.allocator, try dupe("fake/model"), .{ .input = 500 });
    try harness.apply(.{ .usage = .{
        .model = try dupe("fake/model"),
        .request = .{ .input = 500 },
        .session = restored,
        .context_tokens = 500,
        .context_window = 100_000,
    } });
    try testing.expect(tui.screen.footer_rows[0][0].len > 0);
}

test "a replay brings back the prompts that wait and the turn that goes on" {
    var harness: Harness = undefined;
    try harness.init(testing.io);
    defer harness.deinit();
    const tui = harness.tui;
    try tui.pane.editor.insert("stale");
    try harness.key(vaxis.Key.enter);
    try harness.respond(.ok);
    try tui.pane.editor.insert("draft");

    try harness.apply(.messages_dropped);
    try harness.apply(.{ .replay_started = .{ .from = 0, .to = 60, .last = 60 } });
    try harness.apply(.{ .user_message = .{ .text = try dupe("go"), .time = 0 } });
    try harness.apply(.{ .text_delta = try dupe("par") });
    try harness.apply(.{ .user_message = .{ .queue_ref = 8, .queued = true, .text = try dupe("next") } });
    try harness.startRun();
    try harness.apply(.{ .replay_ended = .{} });

    try testing.expectEqual(1, tui.pane.feed.queued.items.len);
    try testing.expectEqualStrings("next", tui.pane.feed.queued.items[0].message.prompt.text);
    try testing.expect(tui.feedTurn(tui.pane.feed).started_ms != null);
    try testing.expectEqualStrings("draft", tui.pane.editor.slice());
    try harness.apply(.{ .user_message = .{ .id = 8, .queue_ref = 8, .time = 0 } });
    const items = tui.pane.feed.transcript.items.items;
    try testing.expectEqual(3, items.len);
    try testing.expectEqualStrings("next", items[2].user.text);
}

test "responses match requests by id out of order and ignore unknown ids" {
    var harness: Harness = undefined;
    try harness.init(testing.io);
    defer harness.deinit();
    const tui = harness.tui;
    try harness.startRun();
    try tui.pane.editor.insert("a");
    try harness.key(vaxis.Key.enter);
    try tui.pane.editor.insert("b");
    try harness.key(vaxis.Key.enter);
    const all = harness.sent.requests.items;
    const requests = all[all.len - 2 ..];

    try harness.apply(.{ .response = .{ .id = requests[1].id, .outcome = .{ .err = .{ .code = .refused } } } });
    try harness.apply(.{ .response = .{ .id = 999, .outcome = .{ .result = .prompt_send } } });
    try harness.apply(.{ .response = .{ .id = requests[0].id, .outcome = .{ .result = .prompt_send } } });

    try testing.expectEqualStrings("b", tui.pane.editor.slice());
    try testing.expectEqual(0, tui.pane.feed.queued.items.len);
    try testing.expectEqual(0, tui.pending.items.len);
}

test "a result the UI could not read fails its request" {
    var harness: Harness = undefined;
    try harness.init(testing.io);
    defer harness.deinit();
    const tui = harness.tui;
    try tui.pane.editor.insert("a");
    try harness.key(vaxis.Key.enter);

    try harness.respond(.{ .err = .unreadable });

    try testing.expectEqualStrings("a", tui.pane.editor.slice());
    try testing.expectEqual(0, tui.pending.items.len);
}

test "a detach closes dialogs and the next attach clears the transcript" {
    var harness: Harness = undefined;
    try harness.init(testing.io);
    defer harness.deinit();
    const tui = harness.tui;
    try harness.apply(try dialogOpen(.{ .id = 5, .questions = &.{.{ .options = &.{.{ .label = "one" }} }} }));
    try harness.apply(.{ .text_delta = try dupe("old") });

    try tui.loop.postEvent(.{ .core = .{ .message = .{
        .response = .{ .id = tui.next_id, .outcome = .{ .result = .detach } },
    } } });
    tui.detach();
    try testing.expect(tui.dialogs.isEmpty());
    try tui.attach(harness.sent.sink());

    try testing.expectEqual(2, harness.sent.count(.attach));
    try testing.expectEqual(0, tui.pane.feed.transcript.items.items.len);
}

/// Detaches `harness` and attaches it again to the session `id`.
fn reattach(harness: *Harness, id: []const u8) !void {
    const tui = harness.tui;
    try tui.loop.postEvent(.{ .core = .{ .message = .{
        .response = .{ .id = tui.next_id, .outcome = .{ .result = .detach } },
    } } });
    tui.detach();
    harness.answered = harness.sent.requests.items.len;
    try tui.attach(harness.sent.sink());
    try harness.respond(.{ .attach = .{
        .snapshot = .{
            .session = .{
                .id = try dupe(id),
                .model = try dupe("fake"),
                .cwd = try dupe("/tmp"),
            },
        },
    } });
}

/// The agents that `harness` subscribed to after its `from`th request.
fn subscribedSince(arena: std.mem.Allocator, harness: *const Harness, from: usize) ![]const []const u8 {
    var agents: std.ArrayList([]const u8) = .empty;
    for (harness.sent.requests.items[from..]) |request| switch (request.method) {
        .subscribe => |sub| if (sub.agent) |id| try agents.append(arena, id),
        else => {},
    };
    return agents.items;
}

test "each session keeps its panes while another session shows" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var harness: Harness = undefined;
    try harness.init(testing.io);
    defer harness.deinit();
    const tui = harness.tui;
    try harness.setSession("s", "/tmp");
    try tui.openPane("s/1", .vertical);
    try tui.pane.editor.insert("draft");

    var from = harness.sent.requests.items.len;
    try reattach(&harness, "t");
    try testing.expectEqual(1, tui.workspace.panes.items.len);
    try testing.expectEqual(1, tui.workspace.feeds.items.len);
    try testing.expectEqualStrings("", tui.pane.editor.slice());
    try testing.expectEqualDeep(&[_][]const u8{"t"}, try subscribedSince(arena, &harness, from));

    from = harness.sent.requests.items.len;
    try reattach(&harness, "s");
    try testing.expectEqual(2, tui.workspace.panes.items.len);
    try testing.expectEqualStrings("s/1", tui.agentOf(tui.pane.feed));
    try testing.expectEqualStrings("draft", tui.pane.editor.slice());
    try testing.expectEqualDeep(&[_][]const u8{ "s", "s/1" }, try subscribedSince(arena, &harness, from));
}

test "a detach stops the spinner of every pane" {
    var harness: Harness = undefined;
    try harness.init(testing.io);
    defer harness.deinit();
    const tui = harness.tui;
    try harness.setSession("s", "/tmp");
    const root = tui.pane;
    try tui.openPane("s/1", .vertical);
    try harness.runAgent("s/1", test_started_ms, "");
    try tui.focusPane(root);
    const child = tui.workspace.panes.items[1];
    try testing.expect(harness.tui.feedTurn(child.feed).started_ms != null);

    try reattach(&harness, "s");
    try testing.expectEqual(null, harness.tui.feedTurn(child.feed).started_ms);
}

test "detach frees the core messages that arrive before its response" {
    var harness: Harness = undefined;
    try harness.init(testing.io);
    defer harness.deinit();
    const tui = harness.tui;

    try tui.loop.postEvent(.{ .paste = try dupe("dropped paste") });
    try tui.loop.postEvent(.{ .core = .{ .message = .{ .text_delta = try dupe("late") } } });
    try tui.loop.postEvent(.{ .core = .{ .message = .{
        .response = .{ .id = tui.next_id, .outcome = .{ .result = .detach } },
    } } });
    try tui.loop.postEvent(.{ .core = .{ .message = .{ .text_delta = try dupe("after") } } });
    tui.detach();

    try testing.expectEqual(1, harness.sent.count(.detach));
    try testing.expectEqual(@as(usize, 0), tui.pane.feed.transcript.items.items.len);
    const left = try tui.loop.nextEvent();
    try testing.expectEqualStrings("after", left.core.message.text_delta);
    left.core.deinit(testing.allocator);
}

test "prompts that come back while a detach waits go to the editor" {
    var harness: Harness = undefined;
    try harness.init(testing.io);
    defer harness.deinit();
    const tui = harness.tui;
    try tui.pane.editor.insert("draft");

    try tui.loop.postEvent(.{ .core = .{ .message = .{
        .prompts_returned = .{ .text = try dupe("two") },
    } } });
    try tui.loop.postEvent(.{ .core = .{ .message = .{
        .response = .{ .id = tui.next_id, .outcome = .{ .result = .detach } },
    } } });
    tui.detach();

    try testing.expectEqualStrings("two\n\ndraft", tui.pane.editor.slice());
}

test "prompts that come back while a detach waits go to a pane on their agent" {
    var harness: Harness = undefined;
    try splitHarness(testing.io, &harness);
    defer harness.deinit();
    const tui = harness.tui;
    const root = tui.pane;
    try tui.openPane("s/1", .vertical);
    const child = tui.pane;
    while (harness.answered < harness.sent.requests.items.len) try harness.respond(.ok);
    try tui.focusPane(root);

    try tui.loop.postEvent(.{ .core = .{ .agent = try dupe("s/1"), .message = .{
        .prompts_returned = .{ .text = try dupe("two") },
    } } });
    try tui.loop.postEvent(.{ .core = .{ .message = .{
        .response = .{ .id = tui.next_id, .outcome = .{ .result = .detach } },
    } } });
    tui.detach();

    try testing.expectEqualStrings("two", child.editor.slice());
    try testing.expect(root.editor.isEmpty());
}

test "returned prompts replace a draft that is only whitespace" {
    var harness: Harness = undefined;
    try harness.init(testing.io);
    defer harness.deinit();
    const tui = harness.tui;

    try tui.pane.editor.insert(" \n");
    try tui.pane.restore("a", &.{}, &.{});
    try testing.expectEqualStrings("a", tui.pane.editor.slice());
    try tui.pane.restore("", &.{}, &.{});
    try testing.expectEqualStrings("a", tui.pane.editor.slice());
}

fn appendTool(tui: *Tui) !void {
    try tui.pane.feed.transcript.appendTool(.{
        .id = try testing.allocator.dupe(u8, "call"),
        .state = .ok,
        .name = try testing.allocator.dupe(u8, "bash"),
        .call = try .init(testing.allocator, &.{.{ .text = "ls" }}),
        .summary = try .init(testing.allocator, &.{.{ .text = "0.01s" }}),
        .expanded = try .init(testing.allocator, &.{.{ .text = "out" }}),
    });
}

test "the TUI reports program status for working, blocked, error, done, and interrupted runs" {
    var harness: Harness = undefined;
    try harness.init(testing.io);
    defer harness.deinit();
    const tui = harness.tui;
    try harness.setSession("s", "/tmp");
    try testing.expectEqual(ProgramStatus.State.idle, tui.programStatus().state);

    try harness.updateAgent(tui.rootId(), .{ .ended = .{
        .reason = .completed,
        .time = test_started_ms,
    } });
    try testing.expectEqual(ProgramStatus.State.idle, tui.programStatus().state);

    try harness.startRun();
    try testing.expectEqual(ProgramStatus.State.working, tui.programStatus().state);
    try harness.updateAgent(tui.rootId(), .{
        .started_ms = test_started_ms,
        .activity = .{ .text = "Reading tests", .progress = 40 },
    });
    try testing.expect(Tui.sameStatus(
        tui.programStatus(),
        .{ .state = .working, .msg = "Reading tests", .progress = 40 },
    ));
    const choices = try testing.allocator.alloc(protocol.Session.Choice, 1);
    choices[0] = .{ .name = try dupe("fake/a") };
    tui.session.?.models = choices;
    try testing.expect(try tui.handle(ctrl('l')));
    try testing.expect(Tui.sameStatus(
        tui.programStatus(),
        .{ .state = .working, .msg = "Reading tests", .progress = 40 },
    ));
    try harness.key(vaxis.Key.escape);

    try harness.apply(.{
        .dialog_opened = .{
            .id = 1,
            .agent = try dupe(tui.rootId()),
            .activity = try dupe("Waiting for review"),
            .questions = &.{},
        },
    });
    try testing.expect(Tui.sameStatus(tui.programStatus(), .{ .state = .blocked, .msg = "Waiting for review" }));
    try harness.apply(.{ .dialog_closed = 1 });
    try testing.expectEqual(ProgramStatus.State.working, tui.programStatus().state);

    try harness.updateAgent(tui.rootId(), .{ .ended = .{
        .reason = .failed,
        .time = test_started_ms + 1,
        .@"error" = "rate limited\nretry later",
    } });
    try testing.expect(Tui.sameStatus(tui.programStatus(), .{ .state = .@"error", .msg = "rate limited" }));

    try harness.startRun();
    try harness.endTurn();
    try testing.expectEqual(ProgramStatus.State.done, tui.programStatus().state);
    try harness.key('a');
    try testing.expectEqual(ProgramStatus.State.idle, tui.programStatus().state);

    try harness.startRun();
    try harness.endTurn();
    try testing.expectEqual(ProgramStatus.State.done, tui.programStatus().state);
    try testing.expect(try tui.handle(.{ .paste = try dupe("hello") }));
    try testing.expectEqual(ProgramStatus.State.idle, tui.programStatus().state);

    try harness.startRun();
    try harness.updateAgent(tui.rootId(), .{ .ended = .{
        .reason = .interrupted,
        .time = test_started_ms + 2,
    } });
    try testing.expectEqual(ProgramStatus.State.idle, tui.programStatus().state);
    try testing.expect(!tui.pane.feed.unseen);

    try testing.expect(try tui.handle(.focus_out));
    try harness.startRun();
    try harness.updateAgent(tui.rootId(), .{ .ended = .{
        .reason = .interrupted,
        .time = test_started_ms + 3,
    } });
    try testing.expectEqual(ProgramStatus.State.idle, tui.programStatus().state);
    try testing.expect(!tui.pane.feed.unseen);

    try harness.startRun();
    try harness.endTurn();
    try testing.expectEqual(ProgramStatus.State.done, tui.programStatus().state);
    try testing.expect(try tui.handle(.focus_in));
    try testing.expectEqual(ProgramStatus.State.idle, tui.programStatus().state);
}

test "notices with alerts emit OSC 9 or OSC 777 and empty content skips the transcript" {
    var harness: Harness = undefined;
    try harness.init(testing.io);
    defer harness.deinit();
    const tui = harness.tui;
    const before = tui.pane.feed.transcript.items.items.len;

    try harness.apply(.{ .notice = .{
        .kind = .info,
        .alert = .{ .body = try dupe("Needs\x1b[31m attention\nnow") },
    } });
    try testing.expectEqual(before, tui.pane.feed.transcript.items.items.len);

    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try tui.flushAlerts(&out.writer);
    try testing.expectEqualStrings("\x1b]9;Needs [31m attention now\x1b\\", out.written());

    out.clearRetainingCapacity();
    var with_content: protocol.Notice = try .initPlain(testing.allocator, .warning, "Build done");
    with_content.alert = .{ .title = try dupe("CI;job"), .body = try dupe("Passed") };
    try harness.apply(.{ .notice = with_content });
    try testing.expectEqual(before + 1, tui.pane.feed.transcript.items.items.len);
    try tui.flushAlerts(&out.writer);
    try testing.expectEqualStrings("\x1b]777;notify;CI job;Passed\x1b\\", out.written());

    const long: [1021]u8 = @splat('x');
    for ([_][]const u8{ "é€", "€é" }, [_][]const u8{ "é", "€" }) |end, kept| {
        out.clearRetainingCapacity();
        const body = try std.mem.concat(testing.allocator, u8, &.{ &long, end });
        try harness.apply(.{ .notice = .{ .kind = .info, .alert = .{ .body = body } } });
        try tui.flushAlerts(&out.writer);
        const shown = std.mem.trimEnd(u8, out.written()["\x1b]9;".len + long.len ..], "\x1b\\");
        try testing.expectEqualStrings(kept, shown);
    }
}

test "a status with a long message goes to the terminal once" {
    var harness: Harness = undefined;
    try harness.init(testing.io);
    defer harness.deinit();
    const tui = harness.tui;
    try harness.startRun();
    const long = try testing.allocator.alloc(u8, 300);
    defer testing.allocator.free(long);
    @memset(long, 'x');
    try harness.apply(.{ .notice = try .initPlain(testing.allocator, .err, long) });
    try harness.endTurn();

    try testing.expect(tui.nextStatus() != null);
    try testing.expect(tui.nextStatus() == null);
}

test "formatRetry counts down by ceiling seconds and schedules next tick" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const waiting: protocol.Retry = .{
        .attempt = 1,
        .max_attempts = 3,
        .next_attempt_ms = 10_000,
        .reason = "HTTP 502: Bad gateway",
    };

    var changes_at: ?i64 = null;
    try testing.expectEqualStrings(
        "Retrying (1/3) in 4s: HTTP 502: Bad gateway",
        try Tui.formatRetry(arena, waiting, 6_200, &changes_at),
    );
    try testing.expectEqual(@as(?i64, 7_000), changes_at);

    changes_at = null;
    try testing.expectEqualStrings(
        "Retrying (1/3) in 1s: HTTP 502: Bad gateway",
        try Tui.formatRetry(arena, waiting, 9_001, &changes_at),
    );
    try testing.expectEqual(@as(?i64, 10_000), changes_at);

    changes_at = null;
    try testing.expectEqualStrings(
        "Retrying (1/3): HTTP 502: Bad gateway",
        try Tui.formatRetry(arena, waiting, 10_000, &changes_at),
    );
    try testing.expectEqual(@as(?i64, null), changes_at);

    const compact: protocol.Retry = .{
        .attempt = 2,
        .max_attempts = 3,
        .next_attempt_ms = 12_000,
        .reason = "HTTP 503: busy",
        .compaction = true,
    };
    changes_at = null;
    try testing.expectEqualStrings(
        "Retrying compaction (2/3) in 2s: HTTP 503: busy",
        try Tui.formatRetry(arena, compact, 10_500, &changes_at),
    );
    try testing.expectEqual(@as(?i64, 11_000), changes_at);

    const no_reason: protocol.Retry = .{ .attempt = 1, .max_attempts = 2, .reason = "" };
    try testing.expectEqualStrings("Retrying (1/2)", try Tui.formatRetry(arena, no_reason, 0, null));
}

test "a retry shows a live countdown and clears when the retry ends" {
    var harness: Harness = undefined;
    try harness.init(testing.io);
    defer harness.deinit();
    const tui = harness.tui;

    const now_ms = std.Io.Clock.real.now(testing.io).toMilliseconds();
    try harness.startRun();
    try harness.updateAgent(tui.rootId(), .{ .started_ms = test_started_ms, .retry = .{
        .attempt = 1,
        .max_attempts = 3,
        .next_attempt_ms = now_ms + 5_000,
        .reason = "HTTP 502: Bad gateway",
    } });
    const shown = tui.pane.view.retry_text orelse return error.TestUnexpectedResult;
    try testing.expectStringStartsWith(shown, "Retrying (1/3) in ");
    try testing.expectStringEndsWith(shown, ": HTTP 502: Bad gateway");

    try harness.updateAgent(tui.rootId(), .{ .started_ms = test_started_ms });
    try testing.expectEqual(@as(?[]const u8, null), tui.pane.view.retry_text);
}

test "tui.rename_session pre-fills the focused agent's title and sends agent_update for it" {
    var harness: Harness = undefined;
    try harness.init(testing.io);
    defer harness.deinit();
    const tui = harness.tui;

    try harness.apply(.{ .agent_updated = .{
        .agent = .{
            .id = try testing.allocator.dupe(u8, tui.rootId()),
            .parent = try testing.allocator.dupe(u8, ""),
            .call_id = try testing.allocator.dupe(u8, ""),
            .name = try testing.allocator.dupe(u8, "default"),
            .title = try testing.allocator.dupe(u8, "Old title"),
            .cwd = try dupe("/work"),
        },
    } });
    try testing.expectEqualStrings("Old title", tui.rootTitle());

    try testing.expectEqual(.handled, try tui.runUiAction("rename_session", ""));
    try testing.expectEqual(dialog_view.Source.action_param, tui.dialogs.focused().?.source);
    try testing.expectEqualStrings("Old title", tui.dialogs.top().?.dialog.questions[0].options[0].input.?.value);

    try testing.expect(try tui.handle(.{ .key_press = .{ .codepoint = vaxis.Key.escape } }));
    try testing.expect(tui.dialogs.isEmpty());
    try testing.expectEqual(@as(usize, 0), harness.sent.count(.agent_update));

    try testing.expectEqual(.handled, try tui.runUiAction("rename_session", ""));
    try testing.expect(try tui.handle(.{ .key_press = .{ .codepoint = 'u', .mods = .{ .ctrl = true } } }));
    try typeFilter(tui, "New title");
    try testing.expect(try tui.handle(.{ .key_press = .{ .codepoint = vaxis.Key.enter } }));
    try testing.expect(tui.dialogs.isEmpty());
    try testing.expectEqual(@as(usize, 1), harness.sent.count(.agent_update));
    const req = harness.sent.requests.items[harness.sent.requests.items.len - 1].method.agent_update;
    try testing.expectEqualStrings(tui.rootId(), req.agent);
    try testing.expectEqualStrings("New title", req.title.?);
    try harness.respond(.ok);

    try testing.expectEqual(.handled, try tui.runUiAction("rename_session", ""));
    try testing.expect(try tui.handle(.{ .key_press = .{ .codepoint = 'u', .mods = .{ .ctrl = true } } }));
    try testing.expect(try tui.handle(.{ .key_press = .{ .codepoint = vaxis.Key.enter } }));
    const cleared = harness.sent.requests.items[harness.sent.requests.items.len - 1].method.agent_update;
    try testing.expectEqualStrings(tui.rootId(), cleared.agent);
    try testing.expectEqualStrings("", cleared.title.?);
    try harness.respond(.ok);

    try harness.apply(.{ .agent_started = .{
        .agent = .{
            .id = try dupe("s/1"),
            .call_id = try dupe("c1"),
            .parent = try dupe(tui.rootId()),
            .name = try dupe("default"),
            .title = try dupe("look"),
            .cwd = try dupe("/work"),
        },
    } });
    try tui.openPane("s/1", .vertical);
    try testing.expectEqual(.handled, try tui.runUiAction("rename_session", ""));
    try testing.expectEqualStrings("Agent title", tui.dialogs.top().?.dialog.questions[0].header);
    try testing.expectEqualStrings("look", tui.dialogs.top().?.dialog.questions[0].options[0].input.?.value);
    try testing.expect(try tui.handle(.{ .key_press = .{ .codepoint = vaxis.Key.enter } }));
    const child = harness.sent.requests.items[harness.sent.requests.items.len - 1].method.agent_update;
    try testing.expectEqualStrings("s/1", child.agent);
    try testing.expectEqualStrings("look", child.title.?);
}

test "window title pushes, writes deduplicated OSC 2, respects empty option, and pops" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var harness: Harness = undefined;
    try harness.init(testing.io);
    defer harness.deinit();
    const tui = harness.tui;
    try harness.setSession("sess-1", "/tmp");

    var buf: std.Io.Writer.Allocating = .init(testing.allocator);
    defer buf.deinit();
    var env_map: std.process.Environ.Map = .init(testing.allocator);
    defer env_map.deinit();
    tui.vx = try vaxis.init(testing.io, testing.allocator, &env_map, .{});
    defer {
        var discard: std.Io.Writer.Allocating = .init(testing.allocator);
        defer discard.deinit();
        tui.vx.deinit(testing.allocator, &discard.writer);
    }

    try tui.vx.pushTitle(&buf.writer);
    try testing.expectEqualStrings("\x1b[22;2t", buf.written());
    buf.clearRetainingCapacity();

    try tui.writeWindowTitle(arena, &buf.writer, try tui.feedStatus(arena, tui.pane.feed));
    try testing.expectEqualStrings("\x1b]2;tmp\x1b\\", buf.written());
    buf.clearRetainingCapacity();

    try tui.writeWindowTitle(arena, &buf.writer, try tui.feedStatus(arena, tui.pane.feed));
    try testing.expectEqualStrings("", buf.written());

    try harness.apply(.{ .agent_updated = .{
        .agent = .{
            .id = try testing.allocator.dupe(u8, "sess-1"),
            .parent = try testing.allocator.dupe(u8, ""),
            .call_id = try testing.allocator.dupe(u8, ""),
            .name = try testing.allocator.dupe(u8, "default"),
            .title = try testing.allocator.dupe(u8, "Fix\x1b]2;bad\x07 titles"),
            .cwd = try dupe("/work"),
        },
    } });
    try tui.writeWindowTitle(arena, &buf.writer, try tui.feedStatus(arena, tui.pane.feed));
    try testing.expectEqualStrings("\x1b]2;Fix]2;bad titles\x1b\\", buf.written());
    buf.clearRetainingCapacity();

    tui.options.window_title = "";
    try harness.apply(.{ .agent_updated = .{
        .agent = .{
            .id = try testing.allocator.dupe(u8, "sess-1"),
            .parent = try testing.allocator.dupe(u8, ""),
            .call_id = try testing.allocator.dupe(u8, ""),
            .name = try testing.allocator.dupe(u8, "default"),
            .title = try testing.allocator.dupe(u8, "Ignored"),
            .cwd = try dupe("/work"),
        },
    } });
    try tui.writeWindowTitle(arena, &buf.writer, try tui.feedStatus(arena, tui.pane.feed));
    try testing.expectEqualStrings("", buf.written());

    tui.clearWindowTitle();
    try tui.vx.resetState(&buf.writer);
    try testing.expectStringEndsWith(buf.written(), "\x1b[23;2t");
    buf.clearRetainingCapacity();
    try tui.vx.resetState(&buf.writer);
    try testing.expect(std.mem.find(u8, buf.written(), "\x1b[23;2t") == null);
    buf.clearRetainingCapacity();
    tui.options.window_title = "$title";
    try tui.vx.pushTitle(&buf.writer);
    try tui.writeWindowTitle(arena, &buf.writer, try tui.feedStatus(arena, tui.pane.feed));
    try testing.expectEqualStrings("\x1b[22;2t\x1b]2;Ignored\x1b\\", buf.written());
}

fn click(tui: *Tui, row: i16, col: i16) !void {
    try testing.expect(
        try tui.handle(.{ .mouse = .{ .col = col, .row = row, .button = .left, .mods = .{}, .type = .press } }),
    );
    try testing.expect(
        try tui.handle(.{ .mouse = .{ .col = col, .row = row, .button = .left, .mods = .{}, .type = .release } }),
    );
}

test "clicking tool call header toggles it while clicks or drags in output do not" {
    const tui = try Tui.init(testing.allocator, testing.io);
    defer tui.deinit();
    try appendTool(tui);
    var screen: Fixture = undefined;
    try screen.init(12, 40);
    defer screen.deinit();
    try tui.draw(screen.win);

    try click(tui, 0, 0);
    try testing.expect(!tui.pane.feed.transcript.items.items[0].tool.open);
    try click(tui, 0, 30);
    try testing.expect(!tui.pane.feed.transcript.items.items[0].tool.open);

    try click(tui, 0, 4);
    try testing.expect(tui.dirty);
    try testing.expect(tui.pane.feed.transcript.items.items[0].tool.open);
    try tui.draw(screen.win);

    try testing.expect(
        try tui.handle(.{ .mouse = .{ .col = 4, .row = 1, .button = .left, .mods = .{}, .type = .press } }),
    );
    try testing.expect(
        try tui.handle(.{ .mouse = .{ .col = 6, .row = 1, .button = .left, .mods = .{}, .type = .drag } }),
    );
    try testing.expect(
        try tui.handle(.{ .mouse = .{ .col = 6, .row = 1, .button = .left, .mods = .{}, .type = .release } }),
    );
    try testing.expect(tui.pane.feed.transcript.items.items[0].tool.open);
    try testing.expect(tui.pane.view.selection != null);
    try tui.draw(screen.win);

    // The first click only clears the selection.
    try click(tui, 1, 4);
    try testing.expect(tui.pane.view.selection == null);
    try tui.draw(screen.win);
    try click(tui, 1, 5);
    try testing.expect(tui.pane.feed.transcript.items.items[0].tool.open);
    try tui.draw(screen.win);

    try click(tui, 0, 30);
    try testing.expect(tui.pane.feed.transcript.items.items[0].tool.open);

    try click(tui, 0, 13);
    try testing.expect(!tui.pane.feed.transcript.items.items[0].tool.open);
}

fn modClick(tui: *Tui, row: i16, col: i16, mods: vaxis.Mouse.Modifiers) !void {
    try testing.expect(
        try tui.handle(.{ .mouse = .{ .col = col, .row = row, .button = .left, .mods = mods, .type = .press } }),
    );
    try testing.expect(
        try tui.handle(.{ .mouse = .{ .col = col, .row = row, .button = .left, .mods = mods, .type = .release } }),
    );
}

test "a click with ctrl or alt held opens or closes a tool call from any of its rows" {
    const tui = try Tui.init(testing.allocator, testing.io);
    defer tui.deinit();
    try appendTool(tui);
    tui.pane.feed.transcript.items.items[0].tool.open = true;
    var screen: Fixture = undefined;
    try screen.init(12, 40);
    defer screen.deinit();
    try tui.draw(screen.win);

    try modClick(tui, 1, 4, .{ .ctrl = true });
    try testing.expect(!tui.pane.feed.transcript.items.items[0].tool.open);
    try testing.expect(tui.pane.view.selection == null);
    try tui.draw(screen.win);

    try modClick(tui, 0, 4, .{ .alt = true });
    try testing.expect(tui.pane.feed.transcript.items.items[0].tool.open);
}

fn appendCall(tui: *Tui, id: []const u8, name: []const u8, call: []const u8) !void {
    try tui.pane.feed.transcript.appendTool(.{
        .id = try testing.allocator.dupe(u8, id),
        .state = .ok,
        .name = try testing.allocator.dupe(u8, name),
        .call = try .init(testing.allocator, &.{.{ .text = call }}),
        .expanded = try .init(testing.allocator, &.{.{ .text = "out" }}),
    });
}

test "wheel scrolling and key input preserve selection" {
    const tui = try Tui.init(testing.allocator, testing.io);
    defer tui.deinit();
    try appendTool(tui);
    tui.pane.feed.transcript.items.items[0].tool.open = true;
    var screen: Fixture = undefined;
    try screen.init(12, 40);
    defer screen.deinit();
    try tui.draw(screen.win);

    try testing.expect(
        try tui.handle(.{ .mouse = .{ .col = 4, .row = 1, .button = .left, .mods = .{}, .type = .press } }),
    );
    try testing.expect(
        try tui.handle(.{ .mouse = .{ .col = 6, .row = 1, .button = .left, .mods = .{}, .type = .drag } }),
    );
    try testing.expect(
        try tui.handle(.{ .mouse = .{ .col = 6, .row = 1, .button = .wheel_up, .mods = .{}, .type = .press } }),
    );
    try testing.expect(tui.pane.view.selection != null);

    try testing.expect(try tui.handle(.{ .key_press = .{ .codepoint = 'x' } }));
    try testing.expect(tui.pane.view.selection != null);
}

test "the selection stays on its items when a nested call comes in before them" {
    var harness: Harness = undefined;
    try harness.init(testing.io);
    defer harness.deinit();
    const tui = harness.tui;
    try appendTool(tui);
    try tui.pane.feed.transcript.appendItem(
        .{ .assistant = .{ .text = .fromOwnedSlice(try testing.allocator.dupe(u8, "reply")) } },
    );
    var screen: Fixture = undefined;
    try screen.init(12, 40);
    defer screen.deinit();
    try tui.draw(screen.win);
    _ = try tui.handle(.{ .mouse = .{ .col = 2, .row = 2, .button = .left, .mods = .{}, .type = .press } });
    _ = try tui.handle(.{ .mouse = .{ .col = 6, .row = 2, .button = .left, .mods = .{}, .type = .drag } });
    try testing.expectEqual(1, tui.pane.view.selection.?.anchor.item);

    try harness.apply(
        .{
            .tool_call = .{
                .call_id = try dupe("child"),
                .parent = try dupe("call"),
                .name = try dupe("read"),
                .summary = .{},
            },
        },
    );
    try testing.expectEqual(3, tui.pane.feed.transcript.items.items.len);
    try testing.expect(tui.pane.feed.transcript.items.items[1] == .tool);
    try testing.expectEqual(2, tui.pane.view.selection.?.anchor.item);
    try testing.expectEqual(2, tui.pane.view.selection.?.head.item);
}

test "opening or closing items clears the selection" {
    var harness: Harness = undefined;
    try harness.init(testing.io);
    defer harness.deinit();
    const tui = harness.tui;
    try appendTool(tui);
    var screen: Fixture = undefined;
    try screen.init(12, 40);
    defer screen.deinit();
    try tui.draw(screen.win);

    try testing.expect(
        try tui.handle(.{ .mouse = .{ .col = 4, .row = 0, .button = .left, .mods = .{}, .type = .press } }),
    );
    try testing.expect(
        try tui.handle(.{ .mouse = .{ .col = 6, .row = 0, .button = .left, .mods = .{}, .type = .drag } }),
    );
    try testing.expect(tui.pane.view.selection != null);
    try testing.expect(try tui.handle(ctrl('o')));
    try testing.expect(tui.pane.view.selection == null);

    try testing.expect(
        try tui.handle(.{ .mouse = .{ .col = 4, .row = 0, .button = .left, .mods = .{}, .type = .press } }),
    );
    try testing.expect(
        try tui.handle(.{ .mouse = .{ .col = 6, .row = 0, .button = .left, .mods = .{}, .type = .drag } }),
    );
    try testing.expect(tui.pane.view.selection != null);
    try testing.expect(try tui.handle(.{ .key_press = .{ .codepoint = vaxis.Key.tab, .mods = .{ .shift = true } } }));
    try testing.expect(tui.pane.view.selection == null);

    try testing.expect(
        try tui.handle(.{ .mouse = .{ .col = 4, .row = 0, .button = .left, .mods = .{}, .type = .press } }),
    );
    try testing.expect(
        try tui.handle(.{ .mouse = .{ .col = 6, .row = 0, .button = .left, .mods = .{}, .type = .drag } }),
    );
    try testing.expect(tui.pane.view.selection != null);
    tui.pane.view.setLook(tui.pane.view.look);
    tui.screen.setLook(tui.pane.view.look);
    try testing.expect(tui.pane.view.selection == null);
}

test "pointer shape switches between hand, text cursor and arrow by target" {
    const tui = try Tui.init(testing.allocator, testing.io);
    defer tui.deinit();
    try appendTool(tui);
    tui.pane.feed.transcript.items.items[0].tool.open = true;
    var screen: Fixture = undefined;
    try screen.init(12, 40);
    defer screen.deinit();
    try tui.draw(screen.win);

    const cases = [_]struct { i16, i16, vaxis.Mouse.Shape }{
        .{ 0, 4, .pointer },
        .{ 1, 4, .text },
        .{ 0, 13, .pointer },
        // The bottom border, then the prompt.
        .{ 11, 4, .default },
        .{ 10, 4, .text },
    };
    for (cases) |case| {
        try testing.expect(
            try tui.handle(
                .{ .mouse = .{ .row = case[0], .col = case[1], .button = .none, .mods = .{}, .type = .motion } },
            ),
        );
        try testing.expectEqual(case[2], tui.mouse_shape);
        // A frame sends the new shape.
        try testing.expect(tui.dirty);
        try tui.draw(screen.win);
    }
    // Motion that keeps the shape needs no frame.
    try testing.expect(
        try tui.handle(.{ .mouse = .{ .row = 10, .col = 6, .button = .none, .mods = .{}, .type = .motion } }),
    );
    try testing.expect(!tui.dirty);
}

test "clickable transcript items only show pointer and toggle over text or expander" {
    const gpa = testing.allocator;

    {
        const tui = try Tui.init(gpa, testing.io);
        defer tui.deinit();
        try appendTool(tui);
        var screen: Fixture = undefined;
        try screen.init(12, 40);
        defer screen.deinit();
        try tui.draw(screen.win);

        for ([_]i16{ 0, 30 }) |col| {
            _ = try tui.handle(.{ .mouse = .{ .row = 0, .col = col, .button = .none, .mods = .{}, .type = .motion } });
            try testing.expect(tui.mouse_shape != .pointer);
            try click(tui, 0, col);
            try testing.expect(!tui.pane.feed.transcript.items.items[0].tool.open);
        }

        _ = try tui.handle(.{ .mouse = .{ .row = 0, .col = 13, .button = .none, .mods = .{}, .type = .motion } });
        try testing.expectEqual(vaxis.Mouse.Shape.pointer, tui.mouse_shape);
        try click(tui, 0, 13);
        try testing.expect(tui.pane.feed.transcript.items.items[0].tool.open);
    }

    {
        const tui = try Tui.init(gpa, testing.io);
        defer tui.deinit();
        tui.pane.feed.transcript.setToolGroupMin(2);
        try appendCall(tui, "a", "read", "a.zig");
        try appendCall(tui, "b", "bash", "ls");
        var screen: Fixture = undefined;
        try screen.init(12, 40);
        defer screen.deinit();
        try tui.draw(screen.win);

        for ([_]i16{ 0, 30 }) |col| {
            _ = try tui.handle(.{ .mouse = .{ .row = 0, .col = col, .button = .none, .mods = .{}, .type = .motion } });
            try testing.expect(tui.mouse_shape != .pointer);
            try click(tui, 0, col);
            try testing.expect(!tui.pane.feed.transcript.items.items[0].tool.group_open);
        }

        _ = try tui.handle(.{ .mouse = .{ .row = 0, .col = 4, .button = .none, .mods = .{}, .type = .motion } });
        try testing.expectEqual(vaxis.Mouse.Shape.pointer, tui.mouse_shape);
        try click(tui, 0, 4);
        try testing.expect(tui.pane.feed.transcript.items.items[0].tool.group_open);
    }

    {
        const tui = try Tui.init(gpa, testing.io);
        defer tui.deinit();
        tui.pane.feed.transcript.setThinking(.collapsed);
        tui.pane.feed.transcript.apply(.{ .thinking_delta = try gpa.dupe(u8, "deep thought") });
        var screen: Fixture = undefined;
        try screen.init(12, 40);
        defer screen.deinit();
        try tui.draw(screen.win);

        for ([_]i16{ 0, 30 }) |col| {
            _ = try tui.handle(.{ .mouse = .{ .row = 0, .col = col, .button = .none, .mods = .{}, .type = .motion } });
            try testing.expect(tui.mouse_shape != .pointer);
            try click(tui, 0, col);
            try testing.expect(!tui.pane.feed.transcript.items.items[0].thinking.open);
        }

        _ = try tui.handle(.{ .mouse = .{ .row = 0, .col = 4, .button = .none, .mods = .{}, .type = .motion } });
        try testing.expectEqual(vaxis.Mouse.Shape.pointer, tui.mouse_shape);
        try click(tui, 0, 4);
        try testing.expect(tui.pane.feed.transcript.items.items[0].thinking.open);
    }

    {
        const tui = try Tui.init(gpa, testing.io);
        defer tui.deinit();
        tui.pane.feed.transcript.apply(.{ .post = .{
            .name = try gpa.dupe(u8, "read"),
            .text = try gpa.dupe(u8, "done\n\ndetails"),
            .origin = .jig,
            .time = 0,
        } });
        var screen: Fixture = undefined;
        try screen.init(12, 40);
        defer screen.deinit();
        try tui.draw(screen.win);

        for ([_]i16{ 0, 30 }) |col| {
            _ = try tui.handle(.{ .mouse = .{ .row = 0, .col = col, .button = .none, .mods = .{}, .type = .motion } });
            try testing.expect(tui.mouse_shape != .pointer);
            try click(tui, 0, col);
            try testing.expect(!tui.pane.feed.transcript.items.items[0].aside.open);
        }

        _ = try tui.handle(.{ .mouse = .{ .row = 0, .col = 4, .button = .none, .mods = .{}, .type = .motion } });
        try testing.expectEqual(vaxis.Mouse.Shape.pointer, tui.mouse_shape);
        try click(tui, 0, 4);
        try testing.expect(tui.pane.feed.transcript.items.items[0].aside.open);
    }
}

test "a drag of the scrollbar's thumb scrolls the transcript and stops it following" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const tui = try Tui.init(testing.allocator, testing.io);
    defer tui.deinit();
    for (0..30) |index| {
        const text = try testing.allocator.print("reply {d}", .{index});
        const item: transcripts.Transcript.Item = .{ .assistant = .{ .text = .fromOwnedSlice(text) } };
        try tui.pane.feed.transcript.appendItem(item);
    }
    var screen: Fixture = undefined;
    try screen.init(12, 40);
    defer screen.deinit();
    try tui.draw(screen.win);
    const thumb: i16 = @intCast(tui.pane.view.bars.vertical_thumb_top_row);
    try testing.expect(thumb > 0);

    for ([_]vaxis.Mouse{
        .{ .col = 39, .row = thumb, .button = .left, .mods = .{}, .type = .press },
        .{ .col = 39, .row = 0, .button = .left, .mods = .{}, .type = .drag },
        .{ .col = 39, .row = 0, .button = .left, .mods = .{}, .type = .release },
    }) |mouse| {
        try testing.expect(try tui.handle(.{ .mouse = mouse }));
        if (tui.dirty) try tui.draw(screen.win);
    }
    try testing.expect(!tui.pane.view.follow);
    try testing.expectStringStartsWith(try screen.row(0, arena), "  reply 0");
}

test "a click on a scrollbar mark scrolls to its compaction and stops following" {
    var harness: Harness = undefined;
    try harness.init(testing.io);
    defer harness.deinit();
    const tui = harness.tui;
    const view = &tui.pane.view;
    for ([_]u64{ 100_000, 200_000, 300_000 }) |tokens_before| {
        try harness.apply(.{ .compaction = .{ .tokens_before = tokens_before, .tokens_after = 20_000 } });
        try harness.apply(.{ .reply_started = .{ .time = 1 } });
        try harness.apply(.{ .text_delta = try dupe("a\n\nb\n\nc\n\nd\n\ne\n\nf\n\ng\n\nh\n\ni\n\nj") });
    }
    var screen: Fixture = undefined;
    try screen.init(16, 40);
    defer screen.deinit();
    try tui.draw(screen.win);
    try testing.expect(view.follow);

    var marks: [3]i16 = undefined;
    var found: usize = 0;
    for (0..view.bars.last_frame_size.height) |row| {
        if (!std.mem.eql(u8, "\u{2500}", screen.win.readCell(39, @intCast(row)).?.char.grapheme)) continue;
        try testing.expect(found < marks.len);
        marks[found] = @intCast(row);
        found += 1;
    }
    try testing.expectEqual(marks.len, found);

    try click(tui, marks[1], 39);
    try testing.expect(tui.dirty);
    try tui.draw(screen.win);
    const scroll = &view.bars.scroll_view.scroll;
    const items = tui.pane.feed.transcript.items.items;
    try testing.expect(!view.follow);
    try testing.expectEqual(200_000, items[scroll.top].compaction.tokens_before);
    try testing.expectEqual(0, scroll.vertical_offset);

    try click(tui, marks[0], 39);
    try tui.draw(screen.win);
    try testing.expectEqual(100_000, items[scroll.top].compaction.tokens_before);
}

test "a click on the mark of an unloaded compaction loads the compaction at the top of the view" {
    var harness: Harness = undefined;
    try harness.init(testing.io);
    defer harness.deinit();
    const tui = harness.tui;
    try harness.setSession("s1", "/tmp");
    var screen: Fixture = undefined;
    try screen.init(20, 40);
    defer screen.deinit();
    try applyPage(&harness, .{ .from = 900, .to = 1000, .last = 1000 });

    const search = harness.sent.requests.getLast();
    try testing.expectEqual(.compaction, search.method.search.kinds.?[0]);
    try harness.apply(.{ .response = .{ .id = search.id, .outcome = .{ .result = .{ .search = try owned.dupe(
        testing.allocator,
        protocol.SearchResult{
            .hits = &.{
                .{ .agent = "s1", .kind = .compaction, .time = 1, .id = 910 },
                .{ .agent = "s1", .kind = .compaction, .time = 1, .id = 450 },
            },
            .cursor = "next",
        },
    ) } } } });
    try testing.expectEqualStrings("next", harness.sent.requests.getLast().method.search.before.?);

    try tui.draw(screen.win);
    const view = &tui.pane.view;
    const row = for (0..view.bars.last_frame_size.height) |row| {
        if (std.mem.eql(u8, "\u{2500}", screen.win.readCell(39, @intCast(row)).?.char.grapheme)) break row;
    } else return error.TestUnexpectedResult;
    try click(tui, @intCast(row), 39);
    try tui.draw(screen.win);
    const wanted = harness.sent.requests.getLast().method.replay;
    try testing.expectEqual(450, wanted.from);

    try harness.apply(.{ .replay_started = .{ .from = 450, .to = 480, .last = 1000 } });
    try harness.apply(.{ .compaction = .{ .id = 450, .tokens_before = 150_000, .tokens_after = 30_000 } });
    var id: u32 = 451;
    while (id <= 480) : (id += 1) {
        try harness.apply(.{ .user_message = .{
            .id = id,
            .text = try testing.allocator.print("entry {d}.", .{id}),
            .time = 1,
        } });
    }
    try harness.apply(.{ .replay_ended = .{ .from = 450, .to = 480, .last = 1000 } });
    try tui.draw(screen.win);
    const top = view.bars.scroll_view.scroll.top;
    try testing.expectEqual(150_000, tui.pane.feed.transcript.items.items[top].compaction.tokens_before);
}

test "search mode replaces compaction marks with clickable search match marks" {
    var harness: Harness = undefined;
    try harness.init(testing.io);
    defer harness.deinit();
    const tui = harness.tui;
    try harness.setSession("s1", "/tmp");
    const view = &tui.pane.view;

    var id: u32 = 1;
    for ([_]u32{ 1, 2, 3 }) |group| {
        try harness.apply(.{ .compaction = .{ .id = id, .tokens_before = group * 100_000, .tokens_after = 20_000 } });
        id += 1;
        for (0..10) |n| {
            try harness.apply(.{ .user_message = .{
                .id = id,
                .text = if (n == 5)
                    try testing.allocator.print("needle {d}", .{group})
                else
                    try testing.allocator.print("filler {d}-{d}", .{ group, n }),
                .time = 1,
            } });
            id += 1;
        }
    }
    var screen: Fixture = undefined;
    try screen.init(16, 40);
    defer screen.deinit();
    try tui.draw(screen.win);

    var compactions_before: usize = 0;
    for (0..view.bars.last_frame_size.height) |row| {
        if (std.mem.eql(u8, "\u{2500}", screen.win.readCell(39, @intCast(row)).?.char.grapheme)) {
            compactions_before += 1;
        }
    }
    try testing.expectEqual(3, compactions_before);

    try tui.openSearch();
    try tui.draw(screen.win);
    for (0..view.bars.last_frame_size.height) |row| {
        const g = screen.win.readCell(39, @intCast(row)).?.char.grapheme;
        try testing.expect(!std.mem.eql(u8, "\u{2500}", g));
        try testing.expect(!std.mem.eql(u8, "\u{2501}", g));
    }

    try tui.search.editor.insert("needle");
    try tui.runSearch(false);
    const req = harness.sent.requests.getLast();
    try harness.apply(.{ .response = .{ .id = req.id, .outcome = .{ .result = .{ .search = try owned.dupe(
        testing.allocator,
        protocol.SearchResult{
            .hits = &.{
                .{ .agent = "s1", .kind = .user_message, .time = 1, .id = 29 },
                .{ .agent = "s1", .kind = .user_message, .time = 1, .id = 18 },
                .{ .agent = "s1", .kind = .user_message, .time = 1, .id = 7 },
            },
        },
    ) } } } });
    try tui.draw(screen.win);

    var search_rows: [3]i16 = undefined;
    var found: usize = 0;
    for (0..view.bars.last_frame_size.height) |row| {
        const cell = screen.win.readCell(39, @intCast(row)).?;
        try testing.expect(!std.mem.eql(u8, "\u{2500}", cell.char.grapheme));
        if (!std.mem.eql(u8, "\u{2501}", cell.char.grapheme)) continue;
        try testing.expectEqual(tui.screen.theme.search_match.bg, cell.style.fg);
        try testing.expect(found < search_rows.len);
        search_rows[found] = @intCast(row);
        found += 1;
    }
    try testing.expectEqual(2, found);

    try click(tui, search_rows[0], 39);
    try tui.draw(screen.win);
    try testing.expectEqual(2, tui.search.selected);
    try testing.expectEqual(7, tui.pane.feed.transcript.items.items[view.bars.scroll_view.scroll.top].user.id.?);

    view.scrollDown(1000);
    try tui.draw(screen.win);
    var saw_current = false;
    for (0..view.bars.last_frame_size.height) |row| {
        const cell = screen.win.readCell(39, @intCast(row)).?;
        if (std.mem.eql(u8, "\u{2501}", cell.char.grapheme) and
            std.meta.eql(tui.screen.theme.search_current.bg, cell.style.fg))
        {
            saw_current = true;
        }
    }
    try testing.expect(saw_current);

    try tui.closeSearch();
    try tui.draw(screen.win);
    var compactions_after: usize = 0;
    for (0..view.bars.last_frame_size.height) |row| {
        const g = screen.win.readCell(39, @intCast(row)).?.char.grapheme;
        try testing.expect(!std.mem.eql(u8, "\u{2501}", g));
        if (std.mem.eql(u8, "\u{2500}", g)) compactions_after += 1;
    }
    try testing.expect(compactions_after > 0);
}

test "clicking the scrollbar track pages up from follow and pages down back to follow" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const tui = try Tui.init(testing.allocator, testing.io);
    defer tui.deinit();
    for (0..30) |index| {
        const text = try testing.allocator.print("reply {d}", .{index});
        const item: transcripts.Transcript.Item = .{ .assistant = .{ .text = .fromOwnedSlice(text) } };
        try tui.pane.feed.transcript.appendItem(item);
    }
    var screen: Fixture = undefined;
    try screen.init(12, 40);
    defer screen.deinit();
    try tui.draw(screen.win);
    try testing.expect(tui.pane.view.follow);
    const thumb_top_at_bottom: i16 = @intCast(tui.pane.view.bars.vertical_thumb_top_row);
    try testing.expect(thumb_top_at_bottom > 0);
    try testing.expectStringStartsWith(try screen.row(1, arena), "  reply 26");

    try click(tui, 0, 39);
    try testing.expect(!tui.pane.view.follow);
    try testing.expect(tui.dirty);
    try tui.draw(screen.win);
    try testing.expect(!tui.pane.view.follow);
    try testing.expectStringStartsWith(try screen.row(1, arena), "  reply 22");

    try click(tui, 0, 39);
    try tui.draw(screen.win);
    try testing.expect(!tui.pane.view.follow);
    try testing.expectStringStartsWith(try screen.row(1, arena), "  reply 18");

    const viewport: i16 = @intCast(tui.pane.view.viewport);
    const thumb_bottom: i16 = @intCast(tui.pane.view.bars.vertical_thumb_bottom_row);
    try testing.expect(thumb_bottom < viewport);
    try click(tui, viewport - 1, 39);
    try testing.expect(tui.dirty);
    try tui.draw(screen.win);
    try testing.expect(!tui.pane.view.follow);
    try testing.expectStringStartsWith(try screen.row(1, arena), "  reply 22");

    try click(tui, viewport - 1, 39);
    try testing.expect(tui.dirty);
    try tui.draw(screen.win);
    try testing.expect(tui.pane.view.follow);
    try testing.expectStringStartsWith(try screen.row(1, arena), "  reply 26");
}

test "queryPalette writes all 18 color queries in a single flush" {
    const Counting = struct {
        const Self = @This();

        drains: usize = 0,
        out: *std.Io.Writer,
        writer: std.Io.Writer,

        fn drain(w: *std.Io.Writer, data: []const []const u8, splat: usize) std.Io.Writer.Error!usize {
            const self: *Self = @fieldParentPtr("writer", w);
            self.drains += 1;
            try self.out.writeAll(w.buffered());
            w.end = 0;
            return self.out.writeSplat(data, splat);
        }
    };

    const tui = try Tui.init(testing.allocator, testing.io);
    defer tui.deinit();
    var sink: std.Io.Writer.Allocating = .init(testing.allocator);
    defer sink.deinit();
    var buf: [512]u8 = undefined;
    var counting: Counting = .{
        .out = &sink.writer,
        .writer = .{ .vtable = &.{ .drain = Counting.drain }, .buffer = &buf },
    };
    var env_map: std.process.Environ.Map = .init(testing.allocator);
    defer env_map.deinit();
    tui.vx = try vaxis.init(testing.io, testing.allocator, &env_map, .{});
    defer {
        var discard: std.Io.Writer.Allocating = .init(testing.allocator);
        defer discard.deinit();
        tui.vx.deinit(testing.allocator, &discard.writer);
    }

    tui.queryPalette(&counting.writer);

    try testing.expectEqual(@as(usize, 1), counting.drains);
    var expected: std.ArrayList(u8) = .empty;
    defer expected.deinit(testing.allocator);
    try expected.appendSlice(testing.allocator, "\x1b]11;?\x1b\\\x1b]10;?\x1b\\");
    for (0..16) |idx| {
        try expected.print(testing.allocator, "\x1b]4;{d};?\x1b\\", .{idx});
    }
    try testing.expectEqualStrings(expected.items, sink.written());
}

test "reenterTerminalModes restores modes without querying even when the event queue is full" {
    const tui = try Tui.init(testing.allocator, testing.io);
    defer tui.deinit();
    var env_map: std.process.Environ.Map = .init(testing.allocator);
    defer env_map.deinit();
    tui.vx = try vaxis.init(testing.io, testing.allocator, &env_map, .{});
    defer {
        var discard: std.Io.Writer.Allocating = .init(testing.allocator);
        defer discard.deinit();
        tui.vx.deinit(testing.allocator, &discard.writer);
    }
    tui.vx.setPasteAllocator(testing.allocator);
    tui.vx.caps.kitty_keyboard = true;
    tui.vx.caps.unicode = .unicode;
    tui.vx.caps.explicit_width = false;
    tui.vx.caps.clipboard = true;
    tui.signal_resize = false;

    for (0..tui.loop.queue.buf.len) |_| try tui.loop.postEvent(.syntax_ready);
    try testing.expect(try tui.loop.queue.isFull());

    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try tui.reenterTerminalModes(&out.writer);

    const written = out.written();
    try testing.expect(std.mem.find(u8, written, vaxis.ctlseqs.smcup) != null);
    try testing.expect(std.mem.find(u8, written, vaxis.ctlseqs.title_push) != null);
    try testing.expect(std.mem.find(u8, written, vaxis.ctlseqs.mouse_set) != null);
    try testing.expect(std.mem.find(u8, written, vaxis.ctlseqs.bp_set) != null);
    try testing.expect(std.mem.find(u8, written, "\x1b[>") != null);
    try testing.expect(std.mem.find(u8, written, vaxis.ctlseqs.unicode_set) != null);
    try testing.expect(std.mem.find(u8, written, vaxis.ctlseqs.in_band_resize_set) != null);
    try testing.expect(std.mem.find(u8, written, vaxis.ctlseqs.clipboard_paste_events_set) != null);
    try testing.expect(std.mem.find(u8, written, vaxis.ctlseqs.primary_device_attrs) == null);
    try testing.expect(tui.vx.state.alt_screen);
    try testing.expectEqual(@as(u8, 1), tui.vx.state.title_depth);
    try testing.expect(tui.vx.state.mouse);
    try testing.expect(tui.vx.state.bracketed_paste);
    try testing.expect(tui.vx.state.kitty_keyboard);
    try testing.expect(tui.vx.state.in_band_resize);
    try testing.expect(tui.vx.state.clipboard_paste_events);

    try tui.vx.resetState(&out.writer);
    out.clearRetainingCapacity();
    tui.signal_resize = true;
    try tui.reenterTerminalModes(&out.writer);
    try testing.expect(std.mem.find(u8, out.written(), vaxis.ctlseqs.in_band_resize_set) == null);
    try testing.expect(!tui.vx.state.in_band_resize);
}

test "syncTerminalColors applies RGB normal colors via OSC 10/11 and restores defaults on change or reset" {
    const tui = try Tui.init(testing.allocator, testing.io);
    defer tui.deinit();
    var env_map: std.process.Environ.Map = .init(testing.allocator);
    defer env_map.deinit();
    tui.vx = try vaxis.init(testing.io, testing.allocator, &env_map, .{});
    defer {
        var discard: std.Io.Writer.Allocating = .init(testing.allocator);
        defer discard.deinit();
        tui.vx.deinit(testing.allocator, &discard.writer);
    }
    tui.vx.setPasteAllocator(testing.allocator);

    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();

    try tui.syncTerminalColors(&out.writer);
    try testing.expectEqualStrings("", out.written());
    try testing.expect(!tui.vx.state.changed_default_fg);
    try testing.expect(!tui.vx.state.changed_default_bg);

    try tui.useOptions("{\"theme\":{\"roles\":{\"normal\":{\"fg\":\"#d8dee9\",\"bg\":\"#2e3440\"}}}}");
    try tui.syncTerminalColors(&out.writer);
    try testing.expect(std.mem.find(u8, out.written(), "\x1b]10;rgb:d8d8/dede/e9e9\x1b\\") != null);
    try testing.expect(std.mem.find(u8, out.written(), "\x1b]11;rgb:2e2e/3434/4040\x1b\\") != null);
    try testing.expect(tui.vx.state.changed_default_fg);
    try testing.expect(tui.vx.state.changed_default_bg);

    out.clearRetainingCapacity();
    try tui.useOptions("{\"theme\":{\"roles\":{\"normal\":{\"fg\":\"#eceff4\"}}}}");
    try tui.syncTerminalColors(&out.writer);
    try testing.expect(std.mem.find(u8, out.written(), "\x1b]10;rgb:ecec/efef/f4f4\x1b\\") != null);
    try testing.expect(std.mem.find(u8, out.written(), vaxis.ctlseqs.osc11_reset) != null);
    try testing.expect(tui.vx.state.changed_default_fg);
    try testing.expect(!tui.vx.state.changed_default_bg);

    out.clearRetainingCapacity();
    try tui.useOptions("{\"theme\":{\"roles\":{\"normal\":{\"fg\":7,\"bg\":0}}}}");
    try tui.syncTerminalColors(&out.writer);
    try testing.expect(std.mem.find(u8, out.written(), vaxis.ctlseqs.osc10_reset) != null);
    try testing.expect(std.mem.find(u8, out.written(), vaxis.ctlseqs.osc11_reset) == null);
    try testing.expect(!tui.vx.state.changed_default_fg);
    try testing.expect(!tui.vx.state.changed_default_bg);

    out.clearRetainingCapacity();
    try tui.syncTerminalColors(&out.writer);
    try testing.expectEqualStrings("", out.written());

    try tui.useOptions("{\"theme\":{\"roles\":{\"normal\":{\"fg\":\"#d8dee9\",\"bg\":\"#2e3440\"}}}}");
    try tui.syncTerminalColors(&out.writer);
    out.clearRetainingCapacity();
    try tui.vx.resetState(&out.writer);
    try testing.expect(std.mem.find(u8, out.written(), vaxis.ctlseqs.osc10_reset) != null);
    try testing.expect(std.mem.find(u8, out.written(), vaxis.ctlseqs.osc11_reset) != null);
    try testing.expect(!tui.vx.state.changed_default_fg);
    try testing.expect(!tui.vx.state.changed_default_bg);

    out.clearRetainingCapacity();
    try tui.reenterTerminalModes(&out.writer);
    try testing.expect(std.mem.find(u8, out.written(), "\x1b]10;rgb:d8d8/dede/e9e9\x1b\\") != null);
    try testing.expect(std.mem.find(u8, out.written(), "\x1b]11;rgb:2e2e/3434/4040\x1b\\") != null);
    try testing.expect(tui.vx.state.changed_default_fg);
    try testing.expect(tui.vx.state.changed_default_bg);
}

test "applyTerminalColors queries the palette after it sets or resets the theme's colors" {
    const tui = try Tui.init(testing.allocator, testing.io);
    defer tui.deinit();
    var env_map: std.process.Environ.Map = .init(testing.allocator);
    defer env_map.deinit();
    tui.vx = try vaxis.init(testing.io, testing.allocator, &env_map, .{});
    defer {
        var discard: std.Io.Writer.Allocating = .init(testing.allocator);
        defer discard.deinit();
        tui.vx.deinit(testing.allocator, &discard.writer);
    }
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();

    tui.vx.caps.rgb = true;
    try tui.useOptions("{\"theme\":{\"roles\":{\"normal\":{\"bg\":\"#2e3440\"}}}}");
    try tui.applyTerminalColors(&out.writer);
    try testing.expectStringStartsWith(
        out.written(),
        "\x1b]11;rgb:2e2e/3434/4040\x1b\\" ++ vaxis.ctlseqs.osc11_query,
    );

    out.clearRetainingCapacity();
    try tui.useOptions("{}");
    try tui.applyTerminalColors(&out.writer);
    try testing.expectStringStartsWith(
        out.written(),
        vaxis.ctlseqs.osc11_reset ++ vaxis.ctlseqs.osc11_query,
    );

    out.clearRetainingCapacity();
    tui.vx.caps.rgb = false;
    try tui.applyTerminalColors(&out.writer);
    try testing.expectEqualStrings("", out.written());
}

test "the wheel scrolls the transcript" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const tui = try Tui.init(testing.allocator, testing.io);
    defer tui.deinit();
    // Two spaces end a line in Markdown.
    const lines = "0  \n1  \n2  \n3  \n4  \n5  \n6  \n7  \n8  \n9  \n10  \n11  \n12  \n13  \n14  \n15";
    try tui.pane.feed.transcript.appendItem(
        .{ .assistant = .{ .text = .fromOwnedSlice(try testing.allocator.dupe(u8, lines)) } },
    );
    var screen: Fixture = undefined;
    try screen.init(12, 40);
    defer screen.deinit();
    // The transcript shows eight rows above the padding and the prompt.
    try tui.draw(screen.win);
    try testing.expectStringStartsWith(try screen.row(0, arena), "  8 ");

    try testing.expect(
        try tui.handle(.{ .mouse = .{ .col = 2, .row = 1, .button = .wheel_up, .mods = .{}, .type = .press } }),
    );
    try testing.expect(tui.dirty);
    try tui.draw(screen.win);
    try testing.expectStringStartsWith(try screen.row(0, arena), "  7 ");

    try testing.expect(
        try tui.handle(.{ .mouse = .{ .col = 2, .row = 1, .button = .wheel_down, .mods = .{}, .type = .press } }),
    );
    try tui.draw(screen.win);
    try testing.expectStringStartsWith(try screen.row(0, arena), "  8 ");

    tui.pane.view.bars.scroll_view.wheel_scroll.vertical = .{
        .button = .wheel_up,
        .burst_start = std.Io.Clock.awake.now(testing.io).addDuration(.fromSeconds(60)),
        .gap_ms = 10,
    };
    try testing.expect(
        try tui.handle(.{ .mouse = .{ .col = 2, .row = 1, .button = .wheel_up, .mods = .{}, .type = .press } }),
    );
    try tui.draw(screen.win);
    try testing.expectStringStartsWith(try screen.row(0, arena), "  5 ");
}

test "a turn of the wheel scrolls what it started on: an open call that can move, or else the transcript" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const tui = try Tui.init(testing.allocator, testing.io);
    defer tui.deinit();
    var look = tui.pane.view.look;
    look.open_call_rows = 4;
    tui.pane.view.setLook(look);
    tui.screen.setLook(look);
    const lines = "0  \n1  \n2  \n3  \n4  \n5  \n6  \n7  \n8  \n9  \n10  \n11  \n12  \n13  \n14  \n15";
    try tui.pane.feed.transcript.appendItem(
        .{ .assistant = .{ .text = .fromOwnedSlice(try testing.allocator.dupe(u8, lines)) } },
    );
    try tui.pane.feed.transcript.appendTool(.{
        .id = try testing.allocator.dupe(u8, "call"),
        .name = try testing.allocator.dupe(u8, "bash"),
        .state = .ok,
        .call = try .init(testing.allocator, &.{.{ .text = "seq 10" }}),
        .expanded = try .init(testing.allocator, &.{.{ .text = "1\n2\n3\n4\n5\n6\n7\n8\n9\n10" }}),
        .open = true,
    });
    var screen: Fixture = undefined;
    try screen.init(13, 40);
    defer screen.deinit();
    // The reply ends at the top, and the four rows of the call fill rows 4 to 7.
    try tui.draw(screen.win);
    try testing.expectStringStartsWith(try screen.row(4, arena), "    \u{2502} 1 ");

    tui.pane.view.bars.scroll_view.wheel_scroll = .{ .amount = 2, .max_multiplier = 1 };
    // Each turn of the wheel is a list of steps that come close together.
    const turns = [_][]const struct { vaxis.Mouse.Button, []const u8, []const u8 }{
        &.{
            .{ .wheel_down, "  15 ", "    \u{2502} 3 " },
            .{ .wheel_down, "  15 ", "    \u{2502} 5 " },
            .{ .wheel_down, "  15 ", "    \u{2502} 7 " },
            .{ .wheel_down, "  15 ", "    \u{2502} 7 " },
        },
        // The call reaches its top, and the transcript does not move.
        &.{
            .{ .wheel_up, "  15 ", "    \u{2502} 5 " },
            .{ .wheel_up, "  15 ", "    \u{2502} 3 " },
            .{ .wheel_up, "  15 ", "    \u{2502} 1 " },
            .{ .wheel_up, "  15 ", "    \u{2502} 1 " },
        },
        // From its top, the transcript moves for the rest of the turn.
        &.{
            .{ .wheel_up, "  14 ", "" },
            .{ .wheel_up, "  13 ", "" },
        },
    };
    for (turns, 0..) |turn, turn_index| {
        if (turn_index == 2) tui.pane.view.bars.scroll_view.wheel_scroll.amount = 1;
        if (tui.wheel) |*wheel| wheel.at_ms -= Tui.Wheel.gap_ms + 1;
        for (turn) |step| {
            try testing.expect(
                try tui.handle(.{ .mouse = .{ .col = 6, .row = 4, .button = step[0], .mods = .{}, .type = .press } }),
            );
            try tui.draw(screen.win);
            try testing.expectStringStartsWith(try screen.row(0, arena), step[1]);
            try testing.expectStringStartsWith(try screen.row(4, arena), step[2]);
        }
    }

    // Starting a wheel_down turn from the bottom of an open call scrolls the transcript, not the call.
    tui.pane.feed.transcript.items.items[1].tool.scroll = 6;
    try tui.draw(screen.win);
    if (tui.wheel) |*wheel| wheel.at_ms -= Tui.Wheel.gap_ms + 1;
    try testing.expect(
        try tui.handle(.{ .mouse = .{ .col = 6, .row = 4, .button = .wheel_down, .mods = .{}, .type = .press } }),
    );
    try tui.draw(screen.win);
    try testing.expectStringStartsWith(try screen.row(0, arena), "  14 ");
    try testing.expectEqual(@as(u32, 6), tui.pane.feed.transcript.items.items[1].tool.scroll);

    // A running call follows the end of its output. A turn up stops that, and a
    // turn down to the end follows the end again.
    const tool = tui.pane.feed.transcript.items.items[1].tool;
    tool.state = .running;
    tool.output = .fromOwnedSlice(try testing.allocator.dupe(u8, "1\n2\n3\n4\n5\n6\n7\n8\n9\n10\n"));
    tool.scroll = std.math.maxInt(u32);
    tui.pane.view.toBottom();
    try tui.draw(screen.win);
    try testing.expectStringStartsWith(try screen.row(4, arena), "    \u{2502} 7 ");
    for ([_]struct { vaxis.Mouse.Button, []const u8, u32 }{
        .{ .wheel_up, "    \u{2502} 6 ", 5 },
        .{ .wheel_down, "    \u{2502} 7 ", std.math.maxInt(u32) },
    }) |step| {
        tui.wheel = null;
        try testing.expect(
            try tui.handle(.{ .mouse = .{ .col = 6, .row = 4, .button = step[0], .mods = .{}, .type = .press } }),
        );
        try tui.draw(screen.win);
        try testing.expectStringStartsWith(try screen.row(4, arena), step[1]);
        try testing.expectEqual(step[2], tool.scroll);
    }
}

test "a turn of the wheel over an open user attachment box scrolls the attachment" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const tui = try Tui.init(testing.allocator, testing.io);
    defer tui.deinit();
    var look = tui.pane.view.look;
    look.open_call_rows = 4;
    tui.pane.view.setLook(look);
    tui.screen.setLook(look);

    var source_buf: std.ArrayList(u8) = .empty;
    for (1..16) |line_no| {
        try source_buf.print(arena, "line {d}\n", .{line_no});
    }
    const payloads = try testing.allocator.dupe(attachments.AttachmentPayload, &.{
        .{ .reference = .{
            .provider = try testing.allocator.dupe(u8, "file"),
            .value = try testing.allocator.dupe(u8, "notes.txt"),
            .display = try testing.allocator.dupe(u8, "@notes.txt"),
            .content = .{ .text = try testing.allocator.dupe(u8, source_buf.items) },
            .mime = try testing.allocator.dupe(u8, "text/plain"),
            .summary = .{ .text = try testing.allocator.dupe(u8, "15 lines") },
        } },
    });
    try tui.pane.feed.transcript.addUser(.{
        .text = try testing.allocator.dupe(u8, "check @notes.txt"),
        .payloads = payloads,
    }, false);
    tui.pane.feed.transcript.toggleUserAttachment(0, 0);

    var screen: Fixture = undefined;
    try screen.init(13, 40);
    defer screen.deinit();
    try tui.draw(screen.win);
    try testing.expect(std.mem.find(u8, try screen.row(4, arena), "line 1") != null);

    tui.pane.view.bars.scroll_view.wheel_scroll = .{ .amount = 2, .max_multiplier = 1 };
    try testing.expect(
        try tui.handle(.{ .mouse = .{ .col = 8, .row = 4, .button = .wheel_down, .mods = .{}, .type = .press } }),
    );
    try tui.draw(screen.win);
    try testing.expect(std.mem.find(u8, try screen.row(4, arena), "line 3") != null);
    try testing.expectEqual(@as(u32, 2), tui.pane.feed.transcript.items.items[0].user.attachments[0].scroll);
}

test "the new output pill shows only after text, visible thinking, or a tool result arrives" {
    const gpa = testing.allocator;
    var harness: Harness = undefined;
    try harness.init(testing.io);
    defer harness.deinit();
    const tui = harness.tui;
    const view = &tui.pane.view;
    const transcript = &tui.pane.feed.transcript;

    for (&[_][]const u8{ "one", "two", "three", "four", "five", "six" }) |msg| {
        try harness.apply(.{ .user_message = .{ .text = try gpa.dupe(u8, msg), .time = 1 } });
        try harness.apply(.{ .reply_started = .{ .time = 1 } });
        try harness.apply(.{ .text_delta = try gpa.dupe(u8, msg) });
    }
    var screen: Fixture = undefined;
    try screen.init(10, 40);
    defer screen.deinit();
    try tui.draw(screen.win);
    view.scrollUp(3);
    try tui.draw(screen.win);
    try testing.expect(!view.follow);

    try harness.apply(.{ .thinking_delta = try gpa.dupe(u8, "hidden") });
    try harness.apply(.{ .tool_call = .{
        .call_id = try gpa.dupe(u8, "c1"),
        .name = try gpa.dupe(u8, "bash"),
        .summary = try .init(gpa, &.{.{ .text = "make" }}),
    } });
    transcript.tools_by_id.get("c1").?.open = true;
    try tui.draw(screen.win);
    try testing.expect(!view.unseen_below);

    try harness.apply(.{ .tool_result = .{
        .call_id = try gpa.dupe(u8, "c1"),
        .summary = try .init(gpa, &.{.{ .text = "done" }}),
        .is_error = false,
        .time = 1,
    } });
    try testing.expect(view.unseen_below);

    view.unseen_below = false;
    transcript.setThinking(.expanded);
    try harness.apply(.{ .thinking_delta = try gpa.dupe(u8, "shown") });
    try testing.expect(view.unseen_below);

    view.unseen_below = false;
    try harness.apply(.{ .text_delta = try gpa.dupe(u8, "reply") });
    try testing.expect(view.unseen_below);
}

test "clicking not-tailing pill and tui.scroll_bottom jump back to live tailing" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var harness: Harness = undefined;
    try harness.init(testing.io);
    defer harness.deinit();
    const tui = harness.tui;

    for (&[_][]const u8{ "one", "two", "three", "four", "five", "six" }) |msg| {
        try harness.apply(.{ .user_message = .{ .text = try testing.allocator.dupe(u8, msg), .time = 1 } });
        try harness.apply(.{ .reply_started = .{ .time = 1 } });
        try harness.apply(.{ .text_delta = try testing.allocator.dupe(u8, msg) });
    }
    var screen: Fixture = undefined;
    try screen.init(10, 40);
    defer screen.deinit();

    try tui.draw(screen.win);
    try testing.expect(tui.pane.view.follow);
    try testing.expectEqual(@as(?View.PillRect, null), tui.pane.view.pill);

    // Wheel up stops tailing and shows the paused pill.
    try testing.expect(try tui.handle(.{ .mouse = .{
        .col = 4,
        .row = 2,
        .button = .wheel_up,
        .mods = .{},
        .type = .press,
    } }));
    try tui.draw(screen.win);
    try testing.expect(!tui.pane.view.follow);
    try testing.expect(!tui.pane.view.unseen_below);
    const paused = tui.pane.view.pill orelse return error.TestUnexpectedResult;
    const paused_label = "\u{2191} \u{2502} Jump to bottom \u{2502} \u{2193}";
    try testing.expect(std.mem.find(u8, try screen.row(paused.row, arena), paused_label) != null);

    // Streaming new output while scrolled up marks unseen_below and highlights the pill.
    try harness.apply(.{ .text_delta = try testing.allocator.dupe(u8, " more") });
    try tui.draw(screen.win);
    try testing.expect(tui.pane.view.unseen_below);
    const pill = tui.pane.view.pill orelse return error.TestUnexpectedResult;
    const pill_label = "\u{2191} \u{2502} New output \u{2502} \u{2193}";
    try testing.expect(std.mem.find(u8, try screen.row(pill.row, arena), pill_label) != null);

    // Hovering over the pill requests the pointer cursor.
    try testing.expect(try tui.handle(.{ .mouse = .{
        .col = @intCast(pill.col + pill.width / 2),
        .row = @intCast(pill.row),
        .button = .none,
        .mods = .{},
        .type = .motion,
    } }));
    try testing.expectEqual(vaxis.Mouse.Shape.pointer, tui.mouse_shape);

    // Clicking the pill jumps back to bottom and clears unseen_below.
    try testing.expect(try tui.handle(.{ .mouse = .{
        .col = @intCast(pill.col + pill.width / 2),
        .row = @intCast(pill.row),
        .button = .left,
        .mods = .{},
        .type = .press,
    } }));
    try testing.expect(try tui.handle(.{ .mouse = .{
        .col = @intCast(pill.col + pill.width / 2),
        .row = @intCast(pill.row),
        .button = .left,
        .mods = .{},
        .type = .release,
    } }));
    try tui.draw(screen.win);
    try testing.expect(tui.pane.view.follow);
    try testing.expect(!tui.pane.view.unseen_below);
    try testing.expectEqual(@as(?View.PillRect, null), tui.pane.view.pill);

    // Entering transcript mode pauses tailing; tui.scroll_bottom exits transcript mode and resumes tailing.
    try testing.expect(try tui.handle(ctrl('s')));
    try testing.expect(try tui.handle(.{ .key_press = .{ .codepoint = 't', .text = "t" } }));
    try testing.expect(tui.hasActiveMode("transcript"));
    try testing.expect(!tui.pane.view.follow);
    try testing.expectEqual(.handled, try tui.runUiAction("scroll_bottom", ""));
    try tui.draw(screen.win);
    try testing.expect(!tui.hasActiveMode("transcript"));
    try testing.expect(tui.pane.view.follow);
}

test "core action_run message executes a TUI action with args and replies" {
    var harness: Harness = undefined;
    try harness.init(testing.io);
    defer harness.deinit();

    try testing.expect(!harness.tui.pane.view.timestamps);
    try testing.expect(try harness.tui.handle(.{ .core = .{ .message = .{ .action_run = .{
        .id = 1,
        .name = try testing.allocator.dupe(u8, "toggle_timestamps"),
    } } } }));
    try testing.expect(harness.tui.pane.view.timestamps);
    try testing.expectEqualDeep(protocol.ActionReply{ .id = 1 }, lastMethod(&harness).action_reply);

    try testing.expect(try harness.tui.handle(.{ .core = .{ .message = .{ .action_run = .{
        .id = 2,
        .name = try testing.allocator.dupe(u8, "set_view"),
        .args = .{ .text = try testing.allocator.dupe(u8, "{\"thinking\":\"expanded\"}") },
    } } } }));
    try testing.expectEqual(transcripts.ThinkingDisplay.expanded, harness.tui.pane.feed.transcript.thinking);
    try testing.expectEqual(2, lastMethod(&harness).action_reply.id);

    try testing.expect(try harness.tui.handle(.{ .core = .{ .message = .{ .action_run = .{
        .id = 3,
        .name = try testing.allocator.dupe(u8, "missing"),
    } } } }));
    const failed = lastMethod(&harness).action_reply;
    try testing.expectEqual(3, failed.id);
    try testing.expectEqualStrings("unknown action", failed.outcome.?.@"error");

    try harness.tui.pane.editor.insert("hi");
    try testing.expect(try harness.tui.handle(.{ .core = .{ .message = .{ .action_run = .{
        .id = 4,
        .name = try testing.allocator.dupe(u8, "submit"),
    } } } }));
    const sent = harness.sent.requests.items;
    try testing.expect(sent.len >= 2);
    try testing.expect(sent[sent.len - 2].method == .prompt_send);
    try testing.expectEqualDeep(protocol.ActionReply{ .id = 4 }, sent[sent.len - 1].method.action_reply);
}

test "tui.open_editor edits the prompt buffer and opens explicit file paths" {
    var temp: helpers.TempDir = try .init(testing.io);
    defer temp.cleanup();
    const root = temp.path();

    var env_map: std.process.Environ.Map = .init(testing.allocator);
    defer env_map.deinit();
    try env_map.put("TMPDIR", root);

    var harness: Harness = undefined;
    try harness.init(testing.io);
    defer harness.deinit();
    const tui = harness.tui;
    tui.env_map = &env_map;
    tui.home = root;

    // Missing VISUAL and EDITOR emits an error notice.
    try testing.expectEqual(.handled, try tui.runUiAction("open_editor", ""));
    try testing.expect(tui.pane.feed.transcript.items.items.len > 0);

    // Edit prompt text via VISUAL script; trailing newline is stripped and CRLF normalized.
    try temp.dir.writeFile(testing.io, .{
        .sub_path = "edit.sh",
        .data = "#!/bin/sh\nprintf 'hello\\r\\nworld\\n' > \"$1\"\n",
    });
    const edit_script = try std.Io.Dir.path.join(testing.allocator, &.{ root, "edit.sh" });
    defer testing.allocator.free(edit_script);
    try std.Io.Dir.cwd().setFilePermissions(testing.io, edit_script, .fromMode(0o755), .{});
    try env_map.put("VISUAL", edit_script);

    try tui.pane.editor.insert("before");
    try testing.expectEqual(.handled, try tui.runUiAction("open_editor", ""));
    try testing.expectEqualStrings("hello\nworld", tui.pane.editor.slice());

    var screen: Fixture = undefined;
    try screen.init(30, 100);
    defer screen.deinit();
    try focusField(&harness, &screen, "draft");
    tui.pane.editor.clear();
    try testing.expectEqual(.handled, try tui.runUiAction("open_editor", ""));
    try testing.expectEqualStrings("hello\nworld", tui.pane.feed.transcript.part_input.?.editor.slice());
    try testing.expect(tui.pane.editor.isEmpty());
    _ = tui.pane.feed.transcript.blurPartInput();
    try tui.pane.editor.insert("hello\nworld");

    // Non-zero exit code preserves the prompt buffer.
    try temp.dir.writeFile(testing.io, .{
        .sub_path = "fail.sh",
        .data = "#!/bin/sh\nprintf 'discarded\\n' > \"$1\"\nexit 1\n",
    });
    const fail_script = try std.Io.Dir.path.join(testing.allocator, &.{ root, "fail.sh" });
    defer testing.allocator.free(fail_script);
    try std.Io.Dir.cwd().setFilePermissions(testing.io, fail_script, .fromMode(0o755), .{});
    try env_map.put("VISUAL", fail_script);

    try testing.expectEqual(.handled, try tui.runUiAction("open_editor", ""));
    try testing.expectEqualStrings("hello\nworld", tui.pane.editor.slice());

    // Opening an explicit file path (including multi-word VISUAL and ~ expansion) leaves prompt intact.
    try temp.dir.writeFile(testing.io, .{ .sub_path = "config.lua", .data = "old" });
    const target_path = try std.Io.Dir.path.join(testing.allocator, &.{ root, "config.lua" });
    defer testing.allocator.free(target_path);
    try env_map.put("VISUAL", "/bin/sh -c 'printf updated > \"$2\"' _ _");
    const args_json = try std.json.Stringify.valueAlloc(testing.allocator, .{ .path = "~/config.lua" }, .{});
    defer testing.allocator.free(args_json);

    try testing.expect(try tui.handle(.{ .core = .{ .message = .{ .action_run = .{
        .id = 101,
        .name = try testing.allocator.dupe(u8, "open_editor"),
        .args = .{ .text = try testing.allocator.dupe(u8, args_json) },
    } } } }));
    try testing.expectEqualStrings("hello\nworld", tui.pane.editor.slice());
    const file_text = try std.Io.Dir.cwd().readFileAlloc(testing.io, target_path, testing.allocator, .limited(64));
    defer testing.allocator.free(file_text);
    try testing.expectEqualStrings("updated", file_text);

    // Temporary prompt files were cleaned up.
    var it = temp.dir.iterate();
    while (try it.next(testing.io)) |entry| {
        try testing.expect(!std.mem.startsWith(u8, entry.name, "jig-prompt-"));
    }

    // open_editor is advertised in attach.actions and bound to ctrl+s>e.
    const has_open_editor = for (own_actions) |action| {
        if (std.mem.eql(u8, action, "open_editor")) break true;
    } else false;
    try testing.expect(has_open_editor);
}

test "clicking the footer of an open call toggles its full output and keeps the call in view" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const tui = try Tui.init(testing.allocator, testing.io);
    defer tui.deinit();
    var look = tui.pane.view.look;
    look.open_call_rows = 4;
    tui.pane.view.setLook(look);
    tui.screen.setLook(look);
    const lines: [60][2]u8 = @splat("1\n".*);
    try tui.pane.feed.transcript.appendTool(.{
        .id = try testing.allocator.dupe(u8, "call"),
        .name = try testing.allocator.dupe(u8, "bash"),
        .state = .ok,
        .call = try .init(testing.allocator, &.{.{ .text = "seq 6" }}),
        .expanded = try .init(testing.allocator, &.{.{ .text = std.mem.asBytes(&lines) }}),
        .open = true,
    });
    for ([_][]const u8{ "first", "second" }) |reply| {
        tui.pane.feed.transcript.apply(.{ .reply_started = .{ .time = 1 } });
        tui.pane.feed.transcript.apply(.{ .text_delta = try testing.allocator.dupe(u8, reply) });
    }
    var screen: Fixture = undefined;
    try screen.init(16, 40);
    defer screen.deinit();
    for ([_]bool{ true, false }) |full| {
        tui.pane.view.toBottom();
        try tui.draw(screen.win);
        const row, const col = try findOnScreen(&screen, arena, if (full) "show all" else "show less");
        try testing.expectEqual(vaxis.Mouse.Shape.pointer, try hoverShape(tui, row, col));
        for ([_]vaxis.Mouse.Type{ .press, .release }) |kind| {
            _ = try tui.handle(.{ .mouse = .{ .col = col, .row = row, .button = .left, .mods = .{}, .type = kind } });
        }
        try testing.expect(tui.pane.feed.transcript.items.items[0].tool.open);
        try testing.expectEqual(full, tui.pane.feed.transcript.items.items[0].tool.full);
    }
    try tui.draw(screen.win);
    _ = try findOnScreen(&screen, arena, "seq 6");
    const row, const col = try findOnScreen(&screen, arena, "\u{29c9}");
    try testing.expectEqual(vaxis.Mouse.Shape.pointer, try hoverShape(tui, row, col));
    try testing.expectEqual(vaxis.Mouse.Shape.text, try hoverShape(tui, row, col - 4));
}

/// The row and column where `needle` starts on `screen`.
fn findOnScreen(screen: *Fixture, arena: std.mem.Allocator, needle: []const u8) !struct { i16, i16 } {
    for (0..screen.win.height) |row| {
        const text = try screen.row(@intCast(row), arena);
        const at = std.mem.find(u8, text, needle) orelse continue;
        return .{ @intCast(row), @intCast(try std.unicode.utf8CountCodepoints(text[0..at])) };
    }
    return error.TestUnexpectedResult;
}

/// The mouse shape after the mouse moves to `row` and `col`.
fn hoverShape(tui: *Tui, row: i16, col: i16) !vaxis.Mouse.Shape {
    _ = try tui.handle(.{ .mouse = .{ .row = row, .col = col, .button = .none, .mods = .{}, .type = .motion } });
    return tui.mouse_shape;
}

/// Shows the call `id` of `name` with the text `text` as running with `offered` actions.
fn startCall(harness: *Harness, id: []const u8, name: []const u8, text: []const u8, offered: []const []const u8) !void {
    try harness.apply(.{ .tool_call = .{
        .call_id = try dupe(id),
        .name = try dupe(name),
        .summary = try .init(testing.allocator, &.{.{ .text = text }}),
    } });
    const list = try testing.allocator.alloc(protocol.Action, offered.len);
    for (offered, list) |action, *dst| dst.* = .{ .name = try dupe(action), .label = try dupe(action) };
    try harness.apply(.{ .tool_started = .{ .call_id = try dupe(id), .started_ms = 1000, .actions = list } });
}

test "a call action key acts on the only running call that offers it" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    var harness: Harness = undefined;
    try harness.init(testing.io);
    defer harness.deinit();
    const stop_key: Event = .{ .key_press = .{ .codepoint = 'x', .mods = .{ .alt = true } } };
    const background_key: Event = .{ .key_press = .{ .codepoint = 'b', .mods = .{ .alt = true } } };

    try harness.tui.pane.editor.insert("one two");
    try testing.expect(try harness.tui.handle(background_key));
    try harness.tui.pane.editor.insert("X");
    try testing.expectEqualStrings("one Xtwo", harness.tui.pane.editor.slice());
    try testing.expect(try harness.tui.handle(stop_key));
    try testing.expectEqual(@as(usize, 0), harness.sent.count(.action_run));

    try startCall(&harness, "c1", "bash", "sleep 10", &.{ "tool_stop", "tool_background" });
    try testing.expect(try harness.tui.handle(background_key));
    const sent = lastMethod(&harness).action_run;
    try testing.expectEqualStrings("tool_background", sent.name);
    try testing.expectEqualStrings("c1", sent.call_id);
    try harness.respond(.ok);
    try testing.expectEqualStrings("one Xtwo", harness.tui.pane.editor.slice());
}

test "a call action key that several running calls offer opens a picker of those calls" {
    var harness: Harness = undefined;
    try harness.init(testing.io);
    defer harness.deinit();
    const tui = harness.tui;
    const stop_key: Event = .{ .key_press = .{ .codepoint = 'x', .mods = .{ .alt = true } } };
    const background_key: Event = .{ .key_press = .{ .codepoint = 'b', .mods = .{ .alt = true } } };

    try startCall(&harness, "c1", "bash", "sleep 10", &.{ "tool_stop", "tool_background" });
    try startCall(&harness, "c2", "read", "slow.txt", &.{"tool_stop"});

    try testing.expect(try tui.handle(stop_key));
    try testing.expectEqual(@as(usize, 0), harness.sent.count(.action_run));
    try testing.expectEqual(dialog_view.Source.command_palette, tui.dialogs.focused().?.source);
    const picked = tui.dialogs.top().?.dialog.questions[0].options;
    try testing.expectEqual(@as(usize, 3), picked.len);
    try testing.expectEqualStrings("tool_stop \u{b7} bash sleep 10", picked[0].label);
    try testing.expectEqualStrings("tool_stop \u{b7} read slow.txt", picked[1].label);
    try testing.expectEqualStrings("tool_stop \u{b7} all calls", picked[2].label);
    try harness.key(vaxis.Key.down);
    try harness.key(vaxis.Key.enter);
    try testing.expectEqualStrings("c2", lastMethod(&harness).action_run.call_id);
    try harness.respond(.ok);

    try testing.expect(try tui.handle(stop_key));
    try harness.key(vaxis.Key.down);
    try harness.key(vaxis.Key.down);
    try harness.key(vaxis.Key.enter);
    try testing.expectEqual(@as(usize, 3), harness.sent.count(.action_run));
    const requests = harness.sent.requests.items;
    try testing.expectEqualStrings("c1", requests[requests.len - 2].method.action_run.call_id);
    try testing.expectEqualStrings("c2", requests[requests.len - 1].method.action_run.call_id);

    try testing.expect(try tui.handle(background_key));
    try testing.expectEqual(@as(usize, 4), harness.sent.count(.action_run));
    try testing.expectEqualStrings("tool_background", lastMethod(&harness).action_run.name);
}

/// Shows a reply of two paragraphs and selects both.
fn selectReply(tui: *Tui, screen: *Fixture) !void {
    const md = "First **bold** line\r\n\r\nSecond `code` line";
    try tui.pane.feed.transcript.appendItem(
        .{ .assistant = .{ .text = .fromOwnedSlice(try testing.allocator.dupe(u8, md)) } },
    );
    try tui.draw(screen.win);
    _ = try tui.handle(.{ .mouse = .{ .col = 2, .row = 0, .button = .left, .mods = .{}, .type = .press } });
    _ = try tui.handle(.{ .mouse = .{ .col = 30, .row = 2, .button = .left, .mods = .{}, .type = .drag } });
    _ = try tui.handle(.{ .mouse = .{ .col = 30, .row = 2, .button = .left, .mods = .{}, .type = .release } });
    try tui.draw(screen.win);
}

test "copy_to_prompt quotes the selection at the cursor" {
    var harness: Harness = undefined;
    try harness.init(testing.io);
    defer harness.deinit();
    const tui = harness.tui;
    var screen: Fixture = undefined;
    try screen.init(14, 50);
    defer screen.deinit();
    try selectReply(tui, &screen);
    const quoted = "> First **bold** line\n>\n> Second `code` line\n\n";

    _ = try tui.handle(ctrl('y'));
    try testing.expectEqualStrings(quoted, tui.pane.editor.slice());
    try testing.expectEqual(0, tui.pane.editor.pasteCount());
    try testing.expect(tui.pane.view.selection != null);

    tui.pane.editor.clear();
    try tui.pane.editor.insert("check this:");
    _ = try tui.handle(ctrl('y'));
    try testing.expectEqualStrings("check this:\n" ++ quoted, tui.pane.editor.slice());

    tui.pane.editor.clear();
    try tui.pane.editor.insert("intro\n");
    _ = try tui.handle(ctrl('y'));
    try testing.expectEqualStrings("intro\n" ++ quoted, tui.pane.editor.slice());

    tui.pane.editor.clear();
    try tui.pane.editor.insert("before after");
    tui.pane.editor.cursor = "before".len;
    _ = try tui.handle(ctrl('y'));
    try testing.expectEqualStrings("before\n" ++ quoted ++ " after", tui.pane.editor.slice());
}

test "copy_to_prompt passes the key to an older binding without a selection" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    var harness: Harness = undefined;
    try harness.init(testing.io);
    defer harness.deinit();
    try harness.withKey(true, "ctrl+y", "recall", "");
    try harness.allow(&.{"recall"});
    var screen: Fixture = undefined;
    try screen.init(14, 50);
    defer screen.deinit();
    try harness.tui.draw(screen.win);

    _ = try harness.tui.handle(ctrl('y'));
    try testing.expectEqualDeep(@as([]const []const u8, &.{"recall"}), try harness.ran(arena_state.allocator()));

    try selectReply(harness.tui, &screen);
    _ = try harness.tui.handle(ctrl('y'));
    try testing.expectEqual(1, (try harness.ran(arena_state.allocator())).len);
    try testing.expect(!harness.tui.pane.editor.isEmpty());
}

test "copy_to_prompt expands tabs in quoted text" {
    var harness: Harness = undefined;
    try harness.init(testing.io);
    defer harness.deinit();
    const tui = harness.tui;
    var screen: Fixture = undefined;
    try screen.init(14, 50);
    defer screen.deinit();
    const md = "```go\n\tfmt.Println()\n```";
    try tui.pane.feed.transcript.appendItem(
        .{ .assistant = .{ .text = .fromOwnedSlice(try testing.allocator.dupe(u8, md)) } },
    );
    try tui.draw(screen.win);
    _ = try tui.handle(.{ .mouse = .{ .col = 2, .row = 0, .button = .left, .mods = .{}, .type = .press } });
    _ = try tui.handle(.{ .mouse = .{ .col = 30, .row = 1, .button = .left, .mods = .{}, .type = .drag } });
    _ = try tui.handle(.{ .mouse = .{ .col = 30, .row = 1, .button = .left, .mods = .{}, .type = .release } });
    try tui.draw(screen.win);

    _ = try tui.handle(ctrl('y'));
    try testing.expectEqualStrings("> ```go\n>     fmt.Println()\n> ```\n\n", tui.pane.editor.slice());
}

test "copy_to_prompt with as rendered quotes the text as displayed" {
    var harness: Harness = undefined;
    try harness.init(testing.io);
    defer harness.deinit();
    try harness.withKey(false, "ctrl+y", "tui.copy_to_prompt", "{\"as\":\"rendered\"}");
    var screen: Fixture = undefined;
    try screen.init(14, 50);
    defer screen.deinit();
    try selectReply(harness.tui, &screen);

    _ = try harness.tui.handle(ctrl('y'));
    try testing.expectEqualStrings("> First bold line\n> Second code line\n\n", harness.tui.pane.editor.slice());
}

test "copy_to_prompt with unknown arguments says so" {
    var harness: Harness = undefined;
    try harness.init(testing.io);
    defer harness.deinit();
    try harness.withKey(false, "ctrl+y", "tui.copy_to_prompt", "{\"as\":\"renderd\"}");
    var screen: Fixture = undefined;
    try screen.init(14, 50);
    defer screen.deinit();
    try harness.tui.draw(screen.win);

    // Without a selection the binding passes and emits no notice.
    _ = try harness.tui.handle(ctrl('y'));
    try testing.expectEqual(0, harness.tui.pane.feed.transcript.items.items.len);

    try selectReply(harness.tui, &screen);
    _ = try harness.tui.handle(ctrl('y'));
    try testing.expect(harness.tui.pane.editor.isEmpty());
    const items = harness.tui.pane.feed.transcript.items.items;
    try testing.expectStringStartsWith(items[items.len - 1].notice.text(), "tui.copy_to_prompt takes");
}

test "mouse click after stream_discarded before redraw skips stale frame surface" {
    var harness: Harness = undefined;
    try harness.init(testing.io);
    defer harness.deinit();
    const tui = harness.tui;
    var screen: Fixture = undefined;
    try screen.init(14, 50);
    defer screen.deinit();

    try harness.apply(.{ .thinking_delta = try dupe("draft") });
    try harness.apply(.{ .text_delta = try dupe("partial") });
    try tui.draw(screen.win);
    try testing.expect(tui.pane.view.last != null);

    try harness.apply(.{ .stream_discarded = .{ .thinking = 5, .text = 7 } });
    try testing.expect(tui.pane.view.last == null);
    try testing.expectEqual(0, tui.pane.feed.transcript.items.items.len);

    _ = try tui.handle(.{ .mouse = .{ .col = 2, .row = 0, .button = .left, .mods = .{}, .type = .release } });
}

test "mouse motion after an earlier page or syntax ready before redraw skips stale frame surface" {
    var harness: Harness = undefined;
    try harness.init(testing.io);
    defer harness.deinit();
    const tui = harness.tui;
    var screen: Fixture = undefined;
    try screen.init(14, 50);
    defer screen.deinit();

    try harness.apply(.{ .text_delta = try dupe("hello world") });
    try tui.draw(screen.win);

    var hits: std.ArrayList(vxfw.HitResult) = .empty;
    defer hits.deinit(testing.allocator);
    try tui.screen.hitTest(testing.allocator, .{ .row = 0, .col = 2 }, &hits);
    try testing.expect(hits.items.len > 0);

    try tui.pane.feed.transcript.addGapsBefore(42);
    tui.pane.feed.loading = .{ .id = 0, .range = .{ .to = 41 } };
    try harness.apply(.{ .replay_started = .{ .from = 0, .to = 41, .last = 60 } });
    try harness.apply(.{ .user_message = .{ .text = try dupe("earlier prompt"), .time = 1 } });
    try harness.apply(.{ .replay_ended = .{ .from = 0, .to = 41, .last = 60 } });
    hits.clearRetainingCapacity();
    try tui.screen.hitTest(testing.allocator, .{ .row = 0, .col = 2 }, &hits);
    try testing.expectEqual(@as(usize, 0), hits.items.len);
    _ = try tui.handle(.{ .mouse = .{ .col = 2, .row = 0, .button = .none, .mods = .{}, .type = .motion } });

    try tui.draw(screen.win);
    tui.onSyntaxReady();
    hits.clearRetainingCapacity();
    try tui.screen.hitTest(testing.allocator, .{ .row = 0, .col = 2 }, &hits);
    try testing.expectEqual(@as(usize, 0), hits.items.len);
    _ = try tui.handle(.{ .mouse = .{ .col = 2, .row = 0, .button = .none, .mods = .{}, .type = .motion } });
}

test "useOptions updates syntax styles and reloads grammar directories" {
    var harness: Harness = undefined;
    try harness.init(testing.io);
    defer harness.deinit();
    const tui = harness.tui;

    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const json = try std.json.Stringify.valueAlloc(arena, .{
        .syntax = .{
            .grammars = &.{helpers.grammars_dir},
        },
        .theme = .{
            .syntax = .{ .keyword = .{ .fg = 1, .bold = true } },
        },
    }, .{});
    try tui.useOptions(json);

    const kw = tui.pane.view.theme.syntaxStyle(.keyword);
    try testing.expectEqual(vaxis.Color{ .index = 1 }, kw.fg);
    try testing.expect(kw.bold);
    const ranges = try tui.languages.highlight(arena, "lua", "return 1");
    try testing.expect(ranges.len > 0);
}

test "useOptions reports invalid keys and unknown TUI actions as notices" {
    var harness: Harness = undefined;
    try harness.init(testing.io);
    defer harness.deinit();
    const tui = harness.tui;

    try harness.setKeys(&.{
        .{ .key = "not-a-key", .action = "tui.quit" },
        .{ .key = "f1", .action = "tui.fly" },
        .{ .key = "f2", .action = "tui.toggle_timestamps" },
    });
    const items = tui.pane.feed.transcript.items.items;
    try testing.expectEqual(@as(usize, 2), items.len);
    try testing.expectEqualStrings("The TUI cannot read the key not-a-key", items[0].notice.text());
    try testing.expectEqualStrings("The TUI has no action fly", items[1].notice.text());
    // Valid entries still apply.
    try testing.expect(try tui.handle(.{ .key_press = .{ .codepoint = vaxis.Key.f2 } }));
    try testing.expect(tui.pane.view.timestamps);
}

test "useOptions reports unknown modes and supports blocking entries" {
    var harness: Harness = undefined;
    try harness.init(testing.io);
    defer harness.deinit();
    const tui = harness.tui;

    try harness.setKeys(&.{
        .{ .key = "missing/j", .action = "tui.toggle_timestamps" },
        .{ .key = "f1", .action = "tui.toggle_timestamps" },
        .{ .key = "f1", .action = null },
    });
    try testing.expectEqual(@as(usize, 1), tui.pane.feed.transcript.items.items.len);
    try testing.expectEqualStrings(
        "The TUI has no mode missing",
        tui.pane.feed.transcript.items.items[0].notice.text(),
    );
    // Blocking entry prevents older f1 binding from running.
    try testing.expect(try tui.handle(.{ .key_press = .{ .codepoint = vaxis.Key.f1 } }));
    try testing.expect(!tui.pane.view.timestamps);
}

test "key sequences match, drop unmatched keys, cancel on esc and obey newest-available" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var harness: Harness = undefined;
    try harness.init(testing.io);
    defer harness.deinit();
    const tui = harness.tui;

    try harness.setKeys(&.{
        .{ .key = "ctrl+s>t", .action = "tui.toggle_timestamps" },
        .{ .key = "ctrl+s>a>b", .action = "mine.deep" },
        .{ .key = "ctrl+s", .action = "mine.plain" },
    });

    // When mine.plain is unavailable, ctrl+s falls through to the older prefix.
    try testing.expect(try tui.handle(ctrl('s')));
    try testing.expectEqual(@as(u8, 1), tui.keymap.pending_keys_len);
    try testing.expect(try tui.handle(.{ .key_press = .{ .codepoint = 't', .text = "t" } }));
    try testing.expect(tui.pane.view.timestamps);
    try testing.expectEqual(@as(u8, 0), tui.keymap.pending_keys_len);
    try testing.expectEqualStrings("", tui.pane.editor.slice());

    // Unmatched key after prefix cancels the sequence and does not type into the editor.
    try testing.expect(try tui.handle(ctrl('s')));
    try testing.expect(try tui.handle(.{ .key_press = .{ .codepoint = 'q', .text = "q" } }));
    try testing.expectEqual(@as(u8, 0), tui.keymap.pending_keys_len);
    try testing.expectEqualStrings("", tui.pane.editor.slice());

    // Escape cancels a pending prefix.
    try testing.expect(try tui.handle(ctrl('s')));
    try testing.expectEqual(@as(u8, 1), tui.keymap.pending_keys_len);
    try harness.key(vaxis.Key.escape);
    try testing.expectEqual(@as(u8, 0), tui.keymap.pending_keys_len);

    // Three-key sequence advances through intermediate steps and runs its action.
    try harness.allow(&.{"mine.deep"});
    try testing.expect(try tui.handle(ctrl('s')));
    try testing.expect(try tui.handle(.{ .key_press = .{ .codepoint = 'a', .text = "a" } }));
    try testing.expectEqual(@as(u8, 2), tui.keymap.pending_keys_len);
    try testing.expect(try tui.handle(.{ .key_press = .{ .codepoint = 'b', .text = "b" } }));
    try testing.expectEqual(@as(u8, 0), tui.keymap.pending_keys_len);
    try testing.expectEqualDeep(@as([]const []const u8, &.{"mine.deep"}), try harness.ran(arena));

    // When mine.plain becomes available, the newer plain ctrl+s wins over the older prefix.
    try harness.allow(&.{ "mine.plain", "mine.deep" });
    try testing.expect(try tui.handle(ctrl('s')));
    try testing.expectEqual(@as(u8, 0), tui.keymap.pending_keys_len);
    try testing.expectEqualDeep(@as([]const []const u8, &.{ "mine.deep", "mine.plain" }), try harness.ran(arena));

    // A newer prefix always counts as available and wins over an older plain binding.
    try harness.setKeys(&.{
        .{ .key = "ctrl+s", .action = "mine.plain" },
        .{ .key = "ctrl+s>t", .action = "tui.toggle_timestamps" },
    });
    try testing.expect(try tui.handle(ctrl('s')));
    try testing.expectEqual(@as(u8, 1), tui.keymap.pending_keys_len);
    try testing.expect(try tui.handle(.{ .key_press = .{ .codepoint = 't', .text = "t" } }));
    try testing.expect(!tui.pane.view.timestamps);
    try testing.expectEqual(@as(u8, 0), tui.keymap.pending_keys_len);
}

test "opening a dialog, messages_dropped, or session switch cancels a pending key sequence" {
    var harness: Harness = undefined;
    try harness.init(testing.io);
    defer harness.deinit();
    const tui = harness.tui;

    try harness.setKeys(&.{
        .{ .key = "ctrl+s>t", .action = "tui.toggle_timestamps" },
    });

    try testing.expect(try tui.handle(ctrl('s')));
    try testing.expectEqual(@as(u8, 1), tui.keymap.pending_keys_len);
    try harness.apply(try dialogOpen(.{ .id = 5, .questions = textQuestion("") }));
    try testing.expectEqual(@as(u8, 0), tui.keymap.pending_keys_len);
    try harness.apply(.{ .dialog_closed = 5 });

    try testing.expect(try tui.handle(ctrl('s')));
    try testing.expectEqual(@as(u8, 1), tui.keymap.pending_keys_len);
    try harness.apply(.{ .replay_started = .{ .from = 0, .to = 60, .last = 60 } });
    try testing.expectEqual(@as(u8, 0), tui.keymap.pending_keys_len);
    try harness.apply(.{ .replay_ended = .{} });

    try testing.expect(try tui.handle(ctrl('s')));
    try testing.expectEqual(@as(u8, 1), tui.keymap.pending_keys_len);
    try harness.setSession("s2", "/tmp");
    try testing.expectEqual(@as(u8, 0), tui.keymap.pending_keys_len);
}

test "modes shadow outside keys, enforce exclusive, support once and nested stacks, and keep stack over dialogs" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var harness: Harness = undefined;
    try harness.init(testing.io);
    defer harness.deinit();
    const tui = harness.tui;

    try harness.setOptions(
        \\{
        \\  "modes": {
        \\    "nav": { "exclusive": true },
        \\    "soft": { "exclusive": false },
        \\    "sub": { "exclusive": false }
        \\  },
        \\  "keys": [
        \\    { "key": "f1", "action": "tui.toggle_timestamps" },
        \\    { "key": "f2", "action": "tui.enter_mode", "args": { "name": "nav" } },
        \\    { "key": "f3", "action": "tui.enter_mode", "args": { "name": "soft" } },
        \\    { "key": "f4", "action": "tui.enter_mode", "args": { "name": "nav", "once": true } },
        \\    { "key": "f5", "action": "tui.enter_mode", "args": { "name": "ghost" } },
        \\    { "key": "nav/f1", "action": "mine.nav" },
        \\    { "key": "nav/x", "action": null },
        \\    { "key": "nav/s", "action": "tui.enter_mode", "args": { "name": "sub" } },
        \\    { "key": "nav/q", "action": "tui.exit_all_modes" },
        \\    { "key": "sub/f1", "action": "mine.sub" },
        \\    { "key": "soft/j", "action": "tui.toggle_timestamps" }
        \\  ]
        \\}
    );
    try harness.allow(&.{ "mine.nav", "mine.sub" });

    // Entering an unknown mode shows a notice.
    try harness.key(vaxis.Key.f5);
    try testing.expectEqual(@as(usize, 1), tui.pane.feed.transcript.items.items.len);
    try testing.expectEqualStrings("The TUI has no mode ghost", tui.pane.feed.transcript.items.items[0].notice.text());

    // Non-exclusive mode lets unbound keys type into the editor and shadows bound keys.
    try harness.key(vaxis.Key.f3);
    try testing.expectEqual(@as(u8, 1), tui.keymap.mode_depth);
    try testing.expect(try tui.handle(.{ .key_press = .{ .codepoint = 'a', .text = "a" } }));
    try testing.expectEqualStrings("a", tui.pane.editor.slice());
    try testing.expect(try tui.handle(.{ .key_press = .{ .codepoint = 'j', .text = "j" } }));
    try testing.expect(tui.pane.view.timestamps);
    try harness.key(vaxis.Key.escape);
    try testing.expectEqual(@as(u8, 0), tui.keymap.mode_depth);

    // Exclusive mode blocks editor typing and outside bindings, and mode binding shadows global f1.
    try harness.key(vaxis.Key.f2);
    try testing.expect(try tui.handle(.{ .key_press = .{ .codepoint = 'b', .text = "b" } }));
    try testing.expectEqualStrings("a", tui.pane.editor.slice());
    try harness.key(vaxis.Key.f1);
    try testing.expectEqualDeep(@as([]const []const u8, &.{"mine.nav"}), try harness.ran(arena));

    // Nested mode checks top mode first, falls through to lower mode, and esc pops only one mode.
    try testing.expect(try tui.handle(.{ .key_press = .{ .codepoint = 's', .text = "s" } }));
    try testing.expectEqual(@as(u8, 2), tui.keymap.mode_depth);
    try harness.key(vaxis.Key.f1);
    try testing.expectEqualDeep(@as([]const []const u8, &.{ "mine.nav", "mine.sub" }), try harness.ran(arena));
    // Dialog takes keys first while keeping mode stack intact.
    try harness.apply(try dialogOpen(.{ .id = 7, .questions = textQuestion("") }));
    try harness.key(vaxis.Key.escape);
    try testing.expectEqual(@as(u8, 2), tui.keymap.mode_depth);
    // Esc pops top mode ("sub"), leaving "nav".
    try harness.key(vaxis.Key.escape);
    try testing.expectEqual(@as(u8, 1), tui.keymap.mode_depth);
    try testing.expectEqualStrings("nav", tui.keymap.mode_stack[0].name);
    // exit_all_modes clears the stack.
    try testing.expect(try tui.handle(.{ .key_press = .{ .codepoint = 'q', .text = "q" } }));
    try testing.expectEqual(@as(u8, 0), tui.keymap.mode_depth);

    // `once` leaves after one action runs.
    try harness.key(vaxis.Key.f4);
    try testing.expectEqual(@as(u8, 1), tui.keymap.mode_depth);
    try harness.key(vaxis.Key.f1);
    try testing.expectEqual(@as(u8, 0), tui.keymap.mode_depth);
}

test "editor bottom border displays pending $keys and active $mode" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var harness: Harness = undefined;
    try harness.init(testing.io);
    defer harness.deinit();
    const tui = harness.tui;

    try harness.setOptions(
        \\{
        \\  "editor": {
        \\    "bottom": [
        \\      ["( $mode )", { "role": "accent", "bold": true }],
        \\      ["( $keys )", { "role": "hint" }]
        \\    ]
        \\  },
        \\  "modes": { "transcript": { "exclusive": true } },
        \\  "keys": [
        \\    { "key": "ctrl+s>t", "action": "tui.enter_mode", "args": { "name": "transcript" } },
        \\    { "key": "transcript/g>g", "action": "tui.toggle_timestamps" }
        \\  ]
        \\}
    );

    try testing.expectEqualStrings("", try row_view.plain(arena, tui.pane.view.borders[1][0]));
    try testing.expectEqualStrings("", try row_view.plain(arena, tui.pane.view.borders[1][1]));

    // Pending prefix shows in bottom-right border.
    try testing.expect(try tui.handle(ctrl('s')));
    try testing.expectEqualStrings("", try row_view.plain(arena, tui.pane.view.borders[1][0]));
    try testing.expectEqualStrings(" ctrl+s ", try row_view.plain(arena, tui.pane.view.borders[1][1]));

    // Completing the sequence clears $keys and enters transcript mode ($mode).
    try testing.expect(try tui.handle(.{ .key_press = .{ .codepoint = 't', .text = "t" } }));
    try testing.expectEqualStrings(" transcript ", try row_view.plain(arena, tui.pane.view.borders[1][0]));
    try testing.expectEqualStrings("", try row_view.plain(arena, tui.pane.view.borders[1][1]));

    // Pending prefix inside a mode shows both $mode and $keys.
    try testing.expect(try tui.handle(.{ .key_press = .{ .codepoint = 'g', .text = "g" } }));
    try testing.expectEqualStrings(" transcript ", try row_view.plain(arena, tui.pane.view.borders[1][0]));
    try testing.expectEqualStrings(" g ", try row_view.plain(arena, tui.pane.view.borders[1][1]));

    // Finishing the sequence clears $keys while keeping $mode.
    try testing.expect(try tui.handle(.{ .key_press = .{ .codepoint = 'g', .text = "g" } }));
    try testing.expect(tui.pane.view.timestamps);
    try testing.expectEqualStrings(" transcript ", try row_view.plain(arena, tui.pane.view.borders[1][0]));
    try testing.expectEqualStrings("", try row_view.plain(arena, tui.pane.view.borders[1][1]));

    // Esc exits the mode and clears $mode.
    try harness.key(vaxis.Key.escape);
    try testing.expectEqualStrings("", try row_view.plain(arena, tui.pane.view.borders[1][0]));
}

test "the prompt's border has the theme's color for the active mode" {
    var harness: Harness = undefined;
    try harness.init(testing.io);
    defer harness.deinit();
    var screen: Fixture = undefined;
    try screen.init(40, 12);
    defer screen.deinit();
    try harness.setOptions(
        \\{ "theme": { "modes": { "transcript": 4 } },
        \\  "keys": [
        \\    { "key": "f1", "action": "tui.enter_mode", "args": { "name": "transcript" } },
        \\    { "key": "f2", "action": "tui.enter_mode", "args": { "name": "jobs" } }
        \\  ] }
    );
    const plain = view_theme.default.editor_border.fg;
    const cases = [_]struct { u21, vaxis.Color }{
        .{ vaxis.Key.f1, .{ .index = 4 } },
        .{ vaxis.Key.escape, plain },
        .{ vaxis.Key.f2, plain },
    };
    for (cases) |case| {
        try harness.key(case[0]);
        try harness.tui.draw(screen.win);
        const cell = for (0..screen.win.height) |row| {
            const cell = screen.win.readCell(0, @intCast(row)) orelse continue;
            if (std.mem.eql(u8, cell.char.grapheme, "─")) break cell;
        } else return error.NoBorder;
        try testing.expectEqual(case[1], cell.style.fg);
    }
}

test "default transcript mode navigates, toggles, scrolls open calls, copies, and survives new items" {
    var harness: Harness = undefined;
    try harness.init(testing.io);
    defer harness.deinit();
    const tui = harness.tui;
    var screen: Fixture = undefined;
    try screen.init(60, 20);
    defer screen.deinit();

    // Populate a prompt, two coalesced tool calls, and a reply.
    tui.pane.feed.transcript.setToolGroupMin(2);
    try tui.pane.feed.transcript.appendItem(.{
        .user = .{ .text = try testing.allocator.dupe(u8, "run checks"), .time = 0 },
    });
    var big_body: std.ArrayList(u8) = .empty;
    for (0..30) |i| try big_body.print(testing.allocator, "line {d}\n", .{i});
    try tui.pane.feed.transcript.appendTool(.{
        .id = try testing.allocator.dupe(u8, "c1"),
        .name = try testing.allocator.dupe(u8, "bash"),
        .call = .{},
        .state = .ok,
        .expanded = .{ .text = try big_body.toOwnedSlice(testing.allocator) },
    });
    try tui.pane.feed.transcript.appendTool(.{
        .id = try testing.allocator.dupe(u8, "c2"),
        .name = try testing.allocator.dupe(u8, "read"),
        .call = .{},
        .state = .ok,
    });
    try tui.pane.feed.transcript.appendItem(.{ .assistant = .{
        .text = .fromOwnedSlice(try testing.allocator.dupe(u8, "All **done**")),
    } });

    try tui.draw(screen.win);

    // Enter default transcript mode with ctrl+s>t.
    try testing.expect(try tui.handle(ctrl('s')));
    try testing.expect(try tui.handle(.{ .key_press = .{ .codepoint = 't', .text = "t" } }));
    try testing.expectEqual(@as(u8, 1), tui.keymap.mode_depth);
    try testing.expectEqualStrings("transcript", tui.keymap.mode_stack[0].name);
    // Focus starts on the last item (the assistant reply at index 3) and stops following.
    try testing.expectEqualDeep(@as(?transcript_view.Focus, .{ .index = 3, .group = false }), tui.pane.view.focus);
    try testing.expect(!tui.pane.view.follow);

    // Drawing shows the focus mark in column 1 of the focused item.
    try tui.draw(screen.win);
    var saw_focus_mark = false;
    for (0..screen.win.height) |row| {
        if (screen.win.readCell(1, @intCast(row))) |cell| {
            if (std.mem.eql(u8, cell.char.grapheme, tui.pane.view.look.focus.glyph)) saw_focus_mark = true;
        }
    }
    try testing.expect(saw_focus_mark);

    // `y` copies the focused reply into the editor as a blockquote.
    try testing.expect(try tui.handle(.{ .key_press = .{ .codepoint = 'y', .text = "y" } }));
    try testing.expectEqualStrings("> All **done**\n\n", tui.pane.editor.slice());

    // `k` moves up to the coalesced group row (index 1, group = true).
    try testing.expect(try tui.handle(.{ .key_press = .{ .codepoint = 'k', .text = "k" } }));
    try testing.expectEqualDeep(@as(?transcript_view.Focus, .{ .index = 1, .group = true }), tui.pane.view.focus);
    // `enter` opens the coalesced group (same state as clicking the group row).
    try harness.key(vaxis.Key.enter);
    try testing.expect(tui.pane.feed.transcript.items.items[1].tool.group_open);

    // `j` steps into the first call inside the open group (index 1, group = false).
    try testing.expect(try tui.handle(.{ .key_press = .{ .codepoint = 'j', .text = "j" } }));
    try testing.expectEqualDeep(@as(?transcript_view.Focus, .{ .index = 1, .group = false }), tui.pane.view.focus);
    // `space` opens that tool call.
    try testing.expect(try tui.handle(.{ .key_press = .{ .codepoint = vaxis.Key.space, .text = " " } }));
    try testing.expect(tui.pane.feed.transcript.items.items[1].tool.open);
    try tui.draw(screen.win);

    // `ctrl+d` scrolls the focused open tool call down, `ctrl+u` scrolls it back up.
    try testing.expectEqual(@as(u32, 0), tui.pane.feed.transcript.items.items[1].tool.scroll);
    try testing.expect(try tui.handle(ctrl('d')));
    try testing.expectEqual(@as(u32, 5), tui.pane.feed.transcript.items.items[1].tool.scroll);
    try testing.expect(try tui.handle(ctrl('u')));
    try testing.expectEqual(@as(u32, 0), tui.pane.feed.transcript.items.items[1].tool.scroll);

    // Focus survives new items arriving.
    try tui.pane.feed.transcript.appendItem(.{ .assistant = .{
        .text = .fromOwnedSlice(try testing.allocator.dupe(u8, "more")),
    } });
    try tui.draw(screen.win);
    try testing.expectEqualDeep(@as(?transcript_view.Focus, .{ .index = 1, .group = false }), tui.pane.view.focus);

    // `g` jumps to first item, `G` jumps to last item.
    try testing.expect(try tui.handle(.{ .key_press = .{ .codepoint = 'g', .text = "g" } }));
    try testing.expectEqualDeep(@as(?transcript_view.Focus, .{ .index = 0, .group = false }), tui.pane.view.focus);
    try testing.expect(try tui.handle(.{
        .key_press = .{ .codepoint = 'g', .shifted_codepoint = 'G', .text = "G", .mods = .{ .shift = true } },
    }));
    try testing.expectEqualDeep(@as(?transcript_view.Focus, .{ .index = 4, .group = false }), tui.pane.view.focus);

    // Leaving transcript mode with `esc` clears focus while keeping the call and group open.
    try harness.key(vaxis.Key.escape);
    try testing.expectEqual(@as(u8, 0), tui.keymap.mode_depth);
    try testing.expectEqual(@as(?transcript_view.Focus, null), tui.pane.view.focus);
    try testing.expect(tui.pane.feed.transcript.items.items[1].tool.group_open);
    try testing.expect(tui.pane.feed.transcript.items.items[1].tool.open);
}

test "editor keys work via default TUI actions and can be rebound or unbound" {
    var harness: Harness = undefined;
    try harness.init(testing.io);
    defer harness.deinit();
    const tui = harness.tui;

    try tui.pane.editor.insert("one two three");
    // Default ctrl+a jumps to start, ctrl+f moves right, ctrl+e jumps to end.
    try testing.expect(try tui.handle(ctrl('a')));
    try testing.expectEqual(@as(usize, 0), tui.pane.editor.cursor);
    try testing.expect(try tui.handle(ctrl('f')));
    try testing.expectEqual(@as(usize, 1), tui.pane.editor.cursor);
    try testing.expect(try tui.handle(ctrl('d')));
    try testing.expectEqualStrings("oe two three", tui.pane.editor.slice());
    try testing.expect(try tui.handle(ctrl('e')));
    try testing.expectEqual(@as(usize, "oe two three".len), tui.pane.editor.cursor);
    // Default ctrl+w deletes last word, ctrl+b moves left, alt+b moves word left, alt+d deletes word forward.
    try testing.expect(try tui.handle(ctrl('w')));
    try testing.expectEqualStrings("oe two ", tui.pane.editor.slice());
    try testing.expect(try tui.handle(.{ .key_press = .{ .codepoint = 'b', .mods = .{ .alt = true } } }));
    try testing.expect(try tui.handle(.{ .key_press = .{ .codepoint = 'd', .mods = .{ .alt = true } } }));
    try testing.expectEqualStrings("oe  ", tui.pane.editor.slice());
    // Default ctrl+k kills to end of line, ctrl+u kills to start.
    try testing.expect(try tui.handle(ctrl('a')));
    try testing.expect(try tui.handle(ctrl('f')));
    try testing.expect(try tui.handle(ctrl('k')));
    try testing.expectEqualStrings("o", tui.pane.editor.slice());
    try testing.expect(try tui.handle(ctrl('u')));
    try testing.expectEqualStrings("", tui.pane.editor.slice());

    // Rebinding ctrl+a moves cursor_home to f1; blocking ctrl+k makes ctrl+k do nothing.
    try harness.setKeys(&.{
        .{ .key = "f1", .action = "tui.cursor_home" },
        .{ .key = "ctrl+k", .action = null },
    });
    try tui.pane.editor.insert("hello");
    try testing.expect(try tui.handle(ctrl('a')));
    try testing.expectEqual(@as(usize, 5), tui.pane.editor.cursor);
    try harness.key(vaxis.Key.f1);
    try testing.expectEqual(@as(usize, 0), tui.pane.editor.cursor);
    try testing.expect(try tui.handle(ctrl('k')));
    try testing.expectEqualStrings("hello", tui.pane.editor.slice());
}

test "pending key sequence shows next-key popup after delay, closes on finish, and can be disabled" {
    var harness: Harness = undefined;
    try harness.init(testing.io);
    defer harness.deinit();
    const tui = harness.tui;
    var screen: Fixture = undefined;
    try screen.init(60, 20);
    defer screen.deinit();

    try harness.setOptions(
        \\{
        \\  "modes": { "transcript": { "exclusive": true } },
        \\  "keys": [
        \\    { "key": "ctrl+s>t", "action": "tui.enter_mode", "args": { "name": "transcript" } },
        \\    { "key": "ctrl+s>a>b", "action": "tui.toggle_timestamps" },
        \\    { "key": "ctrl+s>q", "action": "tui.quit" }
        \\  ]
        \\}
    );

    // Pressing prefix arms the popup timer without showing immediately.
    try testing.expect(try tui.handle(ctrl('s')));
    try testing.expectEqual(@as(usize, 0), tui.screen.key_hints.len);
    try testing.expect(tui.keymap.hints_due_ms != null);

    // Delivering the tick once due opens the non-modal popup listing next keys and "more".
    tui.keymap.hints_due_ms = 0;
    try testing.expect(try tui.handle(.{ .tick = tui.timerWidget(Tui.onKeyHintsTick) }));
    try testing.expect(tui.keymap.hints_visible);
    try testing.expectEqualStrings("ctrl+s", tui.screen.key_hints_prefix);
    try testing.expectEqual(@as(usize, 3), tui.screen.key_hints.len);
    try testing.expectEqualStrings("q", tui.screen.key_hints[0].key);
    try testing.expectEqualStrings("Quit", tui.screen.key_hints[0].label);
    try testing.expectEqualStrings("a", tui.screen.key_hints[1].key);
    try testing.expectEqualStrings("more", tui.screen.key_hints[1].label);
    try testing.expect(tui.screen.key_hints[1].more);
    try testing.expectEqualStrings("t", tui.screen.key_hints[2].key);
    try testing.expectEqualStrings("transcript mode", tui.screen.key_hints[2].label);
    try tui.draw(screen.win);

    // Popup takes no keys: pressing `a` advances the sequence and updates the popup.
    try testing.expect(try tui.handle(.{ .key_press = .{ .codepoint = 'a', .text = "a" } }));
    try testing.expectEqualStrings("ctrl+s>a", tui.screen.key_hints_prefix);
    try testing.expectEqual(@as(usize, 1), tui.screen.key_hints.len);
    try testing.expectEqualStrings("b", tui.screen.key_hints[0].key);

    // Completing the sequence closes the popup.
    try testing.expect(try tui.handle(.{ .key_press = .{ .codepoint = 'b', .text = "b" } }));
    try testing.expect(tui.pane.view.timestamps);
    try testing.expect(!tui.keymap.hints_visible);
    try testing.expectEqual(@as(usize, 0), tui.screen.key_hints.len);

    // Setting key_hints = 0 disables the popup completely.
    try harness.setOptions(
        \\{
        \\  "key_hints": 0,
        \\  "keys": [
        \\    { "key": "ctrl+s>t", "action": "tui.toggle_timestamps" }
        \\  ]
        \\}
    );
    try testing.expect(try tui.handle(ctrl('s')));
    try testing.expectEqual(@as(?i64, null), tui.keymap.hints_due_ms);
    try testing.expectEqual(@as(usize, 0), tui.screen.key_hints.len);
}

test "pressing ? shows active bindings in exclusive modes and pending prefixes, and tui.show_keys toggles globally" {
    var harness: Harness = undefined;
    try harness.init(testing.io);
    defer harness.deinit();
    const tui = harness.tui;
    var screen: Fixture = undefined;
    try screen.init(80, 14);
    defer screen.deinit();

    // 1. Pressing ? while a prefix is pending opens its hints immediately without cancelling the prefix.
    try testing.expect(try tui.handle(ctrl('s')));
    try testing.expectEqual(@as(usize, 0), tui.screen.key_hints.len);
    try testing.expect(try tui.handle(.{ .key_press = .{ .codepoint = '?', .text = "?" } }));
    try testing.expect(tui.keymap.hints_visible);
    try testing.expectEqual(@as(u8, 1), tui.keymap.pending_keys_len);
    try testing.expectEqualStrings("ctrl+s", tui.screen.key_hints_prefix);
    try testing.expectEqual(@as(usize, 7), tui.screen.key_hints.len);
    try testing.expectEqualStrings("c", tui.screen.key_hints[0].key);
    try testing.expectEqualStrings("s", tui.screen.key_hints[1].key);
    try testing.expectEqualStrings("v", tui.screen.key_hints[2].key);
    try testing.expectEqualStrings("b", tui.screen.key_hints[3].key);
    try testing.expectEqualStrings("t", tui.screen.key_hints[4].key);
    try testing.expectEqualStrings("e", tui.screen.key_hints[5].key);
    try testing.expectEqualStrings("d", tui.screen.key_hints[6].key);

    // Completing the sequence enters transcript mode and closes the popup.
    try testing.expect(try tui.handle(.{ .key_press = .{ .codepoint = 't', .text = "t" } }));
    try testing.expectEqual(@as(u8, 1), tui.keymap.mode_depth);
    try testing.expect(!tui.keymap.hints_visible);

    // 2. Pressing ? in transcript mode (exclusive) opens the mode's bindings popup (multi-column on short screen).
    try testing.expect(try tui.handle(.{ .key_press = .{ .codepoint = '?', .text = "?" } }));
    try testing.expect(tui.keymap.hints_visible);
    try testing.expectEqualStrings("transcript", tui.screen.key_hints_prefix);
    try testing.expect(tui.screen.key_hints.len >= 10);
    try tui.draw(screen.win);

    // First esc closes the help popup without leaving transcript mode; second esc exits the mode.
    try harness.key(vaxis.Key.escape);
    try testing.expect(!tui.keymap.hints_visible);
    try testing.expectEqual(@as(u8, 1), tui.keymap.mode_depth);

    // Opening help again and pressing a bound key runs the key and closes the popup.
    try testing.expect(try tui.handle(.{ .key_press = .{ .codepoint = '?', .text = "?" } }));
    try testing.expect(tui.keymap.hints_visible);
    try testing.expect(try tui.handle(.{ .key_press = .{ .codepoint = 'j', .text = "j" } }));
    try testing.expect(!tui.keymap.hints_visible);
    try testing.expectEqual(@as(u8, 1), tui.keymap.mode_depth);

    // Second esc leaves transcript mode.
    try harness.key(vaxis.Key.escape);
    try testing.expectEqual(@as(u8, 0), tui.keymap.mode_depth);

    try harness.setOptions(
        \\{ "keys": [
        \\  { "key": "ctrl+/", "action": "tui.show_keys" },
        \\  { "key": "f2", "action": "tui.enter_mode", "args": { "name": "transcript" } },
        \\  { "key": "transcript/j", "action": "tui.focus_next" }
        \\] }
    );
    for ([_][]const u8{ "keys", "transcript" }) |prefix| {
        try testing.expect(try tui.handle(ctrl('/')));
        try testing.expect(tui.keymap.hints_visible);
        try testing.expectEqualStrings(prefix, tui.screen.key_hints_prefix);
        try testing.expect(try tui.handle(ctrl('/')));
        try testing.expect(!tui.keymap.hints_visible);
        try harness.key(vaxis.Key.f2);
    }
    try harness.key(vaxis.Key.escape);

    // 3. Non-exclusive mode still types ? into the editor, while global tui.show_keys shows "keys".
    try harness.setOptions(
        \\{
        \\  "modes": { "soft": { "exclusive": false } },
        \\  "keys": [
        \\    { "key": "f1", "action": "tui.show_keys" },
        \\    { "key": "f2", "action": "tui.enter_mode", "args": { "name": "soft" } }
        \\  ]
        \\}
    );
    try harness.key(vaxis.Key.f2);
    try testing.expect(try tui.handle(.{ .key_press = .{ .codepoint = '?', .text = "?" } }));
    try testing.expectEqualStrings("?", tui.pane.editor.slice());
    try testing.expect(!tui.keymap.hints_visible);
    try harness.key(vaxis.Key.escape);

    try harness.key(vaxis.Key.f1);
    try testing.expect(tui.keymap.hints_visible);
    try testing.expectEqualStrings("keys", tui.screen.key_hints_prefix);
    try testing.expectEqual(@as(usize, 2), tui.screen.key_hints.len);
    try harness.key(vaxis.Key.f1);
    try testing.expect(!tui.keymap.hints_visible);
}

fn makeJob(
    gpa: std.mem.Allocator,
    id: []const u8,
    call: []const u8,
    tool: []const u8,
    summary: []const u8,
    started_ms: i64,
) !protocol.Job {
    return makeAgentJob(gpa, "s1", id, call, tool, summary, started_ms);
}

fn makeAgentJob(
    gpa: std.mem.Allocator,
    agent: []const u8,
    id: []const u8,
    call: []const u8,
    tool: []const u8,
    summary: []const u8,
    started_ms: i64,
) !protocol.Job {
    return .{
        .id = try gpa.dupe(u8, id),
        .agent = try gpa.dupe(u8, agent),
        .call_id = try gpa.dupe(u8, call),
        .tool = try gpa.dupe(u8, tool),
        .summary = try gpa.dupe(u8, summary),
        .started_ms = started_ms,
    };
}

test "each pane's jobs strip lists the jobs that its agent started" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var harness: Harness = undefined;
    try harness.init(testing.io);
    defer harness.deinit();
    const tui = harness.tui;
    try harness.setSession("s", "/tmp");
    const root = tui.pane;
    try tui.openPane("s/1", .vertical);
    const child = tui.pane;

    const old_ms = std.Io.Clock.real.now(testing.io).toMilliseconds() - 500;
    const gpa = testing.allocator;
    try harness.apply(.{ .job_started = try makeAgentJob(gpa, "s", "s/7", "c1", "bash", "root work", old_ms) });
    try harness.apply(.{ .job_started = try makeAgentJob(gpa, "s/1", "s/8", "c2", "bash", "child work", old_ms) });
    try testing.expectEqual(1, root.view.job_rows.len);
    const root_text = try row_view.plain(arena, root.view.job_rows[0].segments[0]);
    try testing.expect(std.mem.find(u8, root_text, "root work") != null);
    try testing.expectEqual(1, child.view.job_rows.len);
    const child_text = try row_view.plain(arena, child.view.job_rows[0].segments[0]);
    try testing.expect(std.mem.find(u8, child_text, "child work") != null);
    try testing.expectEqual(1, (try tui.feedStatus(arena, root.feed)).jobs);
    try testing.expectEqual(1, (try tui.feedStatus(arena, child.feed)).jobs);
}

test "a job marks its call row in the transcript of its agent, whichever pane has focus" {
    var harness: Harness = undefined;
    try harness.init(testing.io);
    defer harness.deinit();
    const tui = harness.tui;
    try harness.setSession("s", "/tmp");
    const root = tui.pane;
    try harness.apply(.{ .tool_call = .{
        .call_id = try dupe("c1"),
        .name = try dupe("bash"),
        .summary = try content.Block.init(testing.allocator, &.{.{ .text = "run server" }}),
    } });
    const now_ms = std.Io.Clock.real.now(testing.io).toMilliseconds();
    try harness.apply(.{ .tool_result = .{
        .call_id = try dupe("c1"),
        .is_error = false,
        .summary = try content.Block.init(testing.allocator, &.{.{ .text = "started job 1" }}),
        .time = now_ms,
    } });
    try tui.openPane("s/1", .vertical);
    try testing.expect(tui.pane != root);

    const gpa = testing.allocator;
    try harness.apply(.{ .job_started = try makeAgentJob(gpa, "s", "s/7", "c1", "bash", "run server", now_ms) });
    try testing.expect(root.feed.transcript.items.items[0].tool.job_running);
    try harness.apply(.{ .job_ended = .{
        .id = try dupe("s/7"),
        .status = .completed,
        .ended_ms = now_ms,
    } });
    try testing.expect(!root.feed.transcript.items.items[0].tool.job_running);
    try testing.expectEqual(protocol.Job.Status.completed, root.feed.transcript.items.items[0].tool.job_status.?);
}

test "background jobs strip debounces reveal, collapses with click-to-expand, and honors max_rows" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var harness: Harness = undefined;
    try harness.init(testing.io);
    defer harness.deinit();
    const tui = harness.tui;
    try harness.setSession("s1", "/tmp");
    var screen: Fixture = undefined;
    try screen.init(24, 80);
    defer screen.deinit();

    const now_ms = std.Io.Clock.real.now(testing.io).toMilliseconds();
    // Fresh job (started now) is hidden until jobs_delay_ms has elapsed.
    try harness.apply(.{ .job_started = try makeJob(testing.allocator, "s1/1", "c1", "bash", "sleep 10", now_ms) });
    try testing.expectEqual(@as(usize, 0), tui.pane.view.job_rows.len);

    // One revealed job renders directly as a single non-collapsible row.
    tui.jobs.items[0].started_ms = now_ms - 500;
    try tui.showChrome();
    try testing.expectEqual(@as(usize, 1), tui.pane.view.job_rows.len);
    try testing.expect(tui.pane.view.job_rows[0].kind == .job);
    const job_span = tui.pane.view.job_rows[0].segments[0][0];
    const default_job = tui_options.Look.default.background;
    try testing.expectEqualStrings(default_job.text, job_span.text);
    try testing.expectEqual(default_job.animation, job_span.animation);
    try testing.expectEqual(null, try harness.redrawDelay());
    const row0 = try row_view.plain(arena, tui.pane.view.job_rows[0].segments[0]);
    try testing.expect(std.mem.find(u8, row0, "#1") != null);

    for ([_]struct { []const u8, []const u8 }{
        .{ "s1/2", "c2" },
        .{ "s1/3", "c3" },
        .{ "s1/4", "c4" },
    }) |entry| {
        const job = try makeJob(testing.allocator, entry[0], entry[1], "bash", "work", now_ms - 500);
        try harness.apply(.{ .job_started = job });
    }
    try testing.expectEqual(@as(usize, 1), tui.pane.view.job_rows.len);
    try testing.expect(tui.pane.view.job_rows[0].kind == .toggle);
    const summary_span = tui.pane.view.job_rows[0].segments[0][0];
    try testing.expectEqualStrings(default_job.text, summary_span.text);
    try testing.expectEqual(default_job.animation, summary_span.animation);
    try testing.expectEqualStrings(
        "\u{25d4} 4 background jobs running \u{25b8}",
        try row_view.plain(arena, tui.pane.view.job_rows[0].segments[0]),
    );

    try tui.draw(screen.win);
    var summary_y: ?u16 = null;
    for (0..24) |idx| {
        const y: u16 = @intCast(idx);
        const line = try screen.row(y, arena);
        if (std.mem.find(u8, line, "4 background jobs running") != null) {
            summary_y = y;
            break;
        }
    }
    const y0: i16 = @intCast(summary_y orelse return error.TestUnexpectedResult);
    _ = try tui.handle(.{ .mouse = .{ .col = 4, .row = y0, .button = .none, .mods = .{}, .type = .motion } });
    try testing.expectEqual(vaxis.Mouse.Shape.pointer, tui.mouse_shape);
    _ = try tui.handle(.{ .mouse = .{ .col = 4, .row = y0, .button = .left, .mods = .{}, .type = .press } });
    _ = try tui.handle(.{ .mouse = .{ .col = 4, .row = y0, .button = .left, .mods = .{}, .type = .release } });
    try testing.expectEqual(@as(usize, 5), tui.pane.view.job_rows.len);
    try testing.expect(tui.pane.view.job_rows[0].kind == .toggle);
    try testing.expectEqualStrings(
        "\u{25d4} 4 background jobs running \u{25be}",
        try row_view.plain(arena, tui.pane.view.job_rows[0].segments[0]),
    );
    try testing.expectStringStartsWith(try row_view.plain(arena, tui.pane.view.job_rows[1].segments[0]), "  #1 ");
    const row4 = try row_view.plain(arena, tui.pane.view.job_rows[4].segments[0]);
    try testing.expect(std.mem.find(u8, row4, "#4") != null);

    try tui.draw(screen.win);
    const expanded_y = y0 - 4;
    const child_y = expanded_y + 1;
    _ = try tui.handle(.{ .mouse = .{ .col = 4, .row = child_y, .button = .left, .mods = .{}, .type = .press } });
    _ = try tui.handle(.{ .mouse = .{ .col = 4, .row = child_y, .button = .left, .mods = .{}, .type = .release } });
    try testing.expectEqual(@as(usize, 5), tui.pane.view.job_rows.len);

    _ = try tui.handle(.{ .mouse = .{ .col = 60, .row = expanded_y, .button = .left, .mods = .{}, .type = .press } });
    _ = try tui.handle(.{ .mouse = .{ .col = 60, .row = expanded_y, .button = .left, .mods = .{}, .type = .release } });
    try testing.expectEqual(@as(usize, 1), tui.pane.view.job_rows.len);
    try testing.expectEqualStrings(
        "\u{25d4} 4 background jobs running \u{25b8}",
        try row_view.plain(arena, tui.pane.view.job_rows[0].segments[0]),
    );

    try tui.draw(screen.win);
    _ = try tui.handle(.{ .mouse = .{ .col = 4, .row = y0, .button = .left, .mods = .{}, .type = .press } });
    _ = try tui.handle(.{ .mouse = .{ .col = 4, .row = y0, .button = .left, .mods = .{}, .type = .release } });
    try testing.expectEqual(@as(usize, 5), tui.pane.view.job_rows.len);
    for ([_][]const u8{ "s1/4", "s1/3", "s1/2" }) |id| {
        try harness.apply(.{ .job_ended = .{
            .id = try testing.allocator.dupe(u8, id),
            .status = .completed,
            .ended_ms = now_ms,
        } });
    }
    try testing.expectEqual(@as(usize, 1), tui.pane.view.job_rows.len);
    try testing.expect(tui.pane.view.job_rows[0].kind == .job);
    const back0 = try row_view.plain(arena, tui.pane.view.job_rows[0].segments[0]);
    try testing.expect(std.mem.find(u8, back0, "#1") != null);

    try harness.apply(.{ .job_started = try makeJob(testing.allocator, "s1/5", "c5", "bash", "work", now_ms - 500) });
    try testing.expectEqual(@as(usize, 1), tui.pane.view.job_rows.len);
    try testing.expectEqualStrings(
        "\u{25d4} 2 background jobs running \u{25b8}",
        try row_view.plain(arena, tui.pane.view.job_rows[0].segments[0]),
    );

    try harness.setOptions("{\"jobs\": {\"max_rows\": 3}}");
    try testing.expectEqual(@as(usize, 2), tui.pane.view.job_rows.len);
    try testing.expect(tui.pane.view.job_rows[0].kind == .job);

    // Setting jobs.max_rows = 0 disables the automatic strip.
    try harness.setOptions("{\"jobs\": {\"max_rows\": 0}}");
    try testing.expectEqual(@as(usize, 0), tui.pane.view.job_rows.len);
}

test "tool_progress updates foreground tool row and background job strip and clears on finish" {
    var harness: Harness = undefined;
    try harness.init(testing.io);
    defer harness.deinit();
    const tui = harness.tui;
    try harness.setSession("s1", "/tmp");

    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const now_ms = std.Io.Clock.real.now(testing.io).toMilliseconds();

    // Foreground call: tool_progress updates transcript row, tool_result clears it.
    try harness.apply(.{ .tool_call = .{
        .call_id = try testing.allocator.dupe(u8, "c-fg"),
        .name = try testing.allocator.dupe(u8, "lua"),
        .summary = .{ .text = try testing.allocator.dupe(u8, "poll") },
    } });
    try harness.apply(.{ .tool_started = .{
        .call_id = try testing.allocator.dupe(u8, "c-fg"),
        .started_ms = now_ms - 1000,
        .actions = &.{},
    } });
    try harness.apply(.{ .tool_progress = .{
        .call_id = try testing.allocator.dupe(u8, "c-fg"),
        .text = try testing.allocator.dupe(u8, "step 2/5"),
    } });
    try testing.expectEqualStrings("step 2/5", tui.pane.feed.transcript.items.items[0].tool.progress);

    try harness.apply(.{ .tool_result = .{
        .call_id = try testing.allocator.dupe(u8, "c-fg"),
        .summary = .{ .text = try testing.allocator.dupe(u8, "ok") },
        .is_error = false,
        .time = now_ms,
    } });
    try testing.expectEqualStrings("", tui.pane.feed.transcript.items.items[0].tool.progress);
    try testing.expectEqualStrings("", tui.pane.feed.transcript.items.items[0].tool.progress_display.text);

    // Background job: tool_progress updates both default strip rendering and custom display, then clears on job_ended.
    const bg_job = try makeJob(testing.allocator, "s1/1", "c-bg", "lua", "poll CI", now_ms - 5000);
    try harness.apply(.{ .job_started = bg_job });
    try harness.apply(.{ .tool_progress = .{
        .call_id = try testing.allocator.dupe(u8, "c-bg"),
        .text = try testing.allocator.dupe(u8, "waiting on build"),
    } });
    try testing.expectEqual(@as(usize, 1), tui.pane.view.job_rows.len);
    const default_row = try row_view.plain(arena, tui.pane.view.job_rows[0].segments[0]);
    try testing.expect(std.mem.find(u8, default_row, "poll CI \u{b7} waiting on build") != null);

    try harness.apply(.{ .tool_progress = .{
        .call_id = try testing.allocator.dupe(u8, "c-bg"),
        .text = try testing.allocator.dupe(u8, "2/5"),
        .display = .{ .text = try testing.allocator.dupe(u8, "[##---] 2/5") },
    } });
    const custom_row = try row_view.plain(arena, tui.pane.view.job_rows[0].segments[0]);
    try testing.expect(std.mem.find(u8, custom_row, "[##---] 2/5") != null);
    try testing.expect(std.mem.find(u8, custom_row, "poll CI") == null);

    // Ending the job clears live progress and display.
    try harness.apply(.{ .job_ended = .{
        .id = try testing.allocator.dupe(u8, "s1/1"),
        .status = .completed,
        .ended_ms = now_ms,
    } });
    try testing.expectEqualStrings("", tui.jobs.items[0].progress);
    try testing.expectEqualStrings("", tui.jobs.items[0].display.text);
}

test "core_ended clears job_rows so redrawing before reattach does not read freed job memory" {
    var harness: Harness = undefined;
    try harness.init(testing.io);
    defer harness.deinit();
    const tui = harness.tui;
    try harness.setSession("s1", "/tmp");
    var screen: Fixture = undefined;
    try screen.init(80, 24);
    defer screen.deinit();

    const now_ms = std.Io.Clock.real.now(testing.io).toMilliseconds();
    try harness.apply(.{
        .job_started = try makeJob(testing.allocator, "s1/1", "c1", "bash", "sleep 10", now_ms - 500),
    });
    try testing.expectEqual(@as(usize, 1), tui.pane.view.job_rows.len);

    const alive = try tui.handle(.{ .core_ended = try testing.allocator.dupe(u8, "boom") });
    try testing.expect(!alive);
    try tui.draw(screen.win);
    try testing.expectEqual(@as(usize, 0), tui.pane.view.job_rows.len);
}

test "showChrome output survives freeing jobs, available actions, vars, and connection state" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var harness: Harness = undefined;
    try harness.init(testing.io);
    defer harness.deinit();
    const tui = harness.tui;
    try harness.setSession("s1", "/tmp");
    var screen: Fixture = undefined;
    try screen.init(80, 24);
    defer screen.deinit();

    try harness.setOptions(
        \\{
        \\  "footer": [["$var.badge $var.plain"]],
        \\  "keys": [
        \\    { "key": "ctrl+s>x", "action": "ext.ping" }
        \\  ]
        \\}
    );
    try harness.apply(.{ .vars = .{ .text = try testing.allocator.dupe(
        u8,
        "{\"badge\":[\"READY\",{\"role\":\"accent\"}],\"plain\":\"ok\"}",
    ) } });
    const action_list = try testing.allocator.alloc(protocol.Action, 1);
    action_list[0] = .{
        .name = try testing.allocator.dupe(u8, "ext.ping"),
        .label = try testing.allocator.dupe(u8, "Ping extension"),
        .description = try testing.allocator.dupe(u8, ""),
    };
    try harness.apply(.{ .actions = action_list });
    const now_ms = std.Io.Clock.real.now(testing.io).toMilliseconds();
    try harness.apply(.{ .job_started = try makeJob(testing.allocator, "s1/1", "c1", "bash", "build", now_ms - 500) });

    try testing.expect(try tui.handle(ctrl('s')));
    tui.keymap.hints_visible = true;
    try tui.showChrome();

    const saved_job_rows = tui.pane.view.job_rows;
    try testing.expectEqual(@as(usize, 1), saved_job_rows.len);
    try testing.expectEqual(@as(usize, 1), tui.screen.key_hints.len);
    try testing.expectEqual(@as(usize, 1), tui.screen.footer_rows.len);

    // Free all source containers without re-running showChrome; every slice in
    // chrome_arena must remain intact and unpoisoned.
    tui.clearJobs();
    tui.clearVars();
    if (tui.pane.feed.available) |old| old.deinit(testing.allocator);
    tui.pane.feed.available = null;
    tui.resetConnection();

    const job_text = try row_view.plain(arena, saved_job_rows[0].segments[0]);
    try testing.expect(std.mem.find(u8, job_text, "bash") != null);
    try testing.expectEqualStrings("Ping extension", tui.screen.key_hints[0].label);
    const footer_text = try row_view.plain(arena, tui.screen.footer_rows[0][0]);
    try testing.expectEqualStrings("READY ok", footer_text);
    try tui.draw(screen.win);
}

test "jobs mode lists running and ended jobs, stops a job, opens its call row, and streams tool_output" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var harness: Harness = undefined;
    try harness.init(testing.io);
    defer harness.deinit();
    const tui = harness.tui;
    try harness.setSession("s1", "/tmp");

    // Entering jobs mode with no jobs notifies and stays out of mode.
    try testing.expect(try tui.handle(ctrl('s')));
    try testing.expect(try tui.handle(.{ .key_press = .{ .codepoint = 'b', .text = "b" } }));
    try testing.expectEqual(@as(u8, 0), tui.keymap.mode_depth);

    // Start a tool call that returns a background handle, then receives live tool_output.
    try harness.apply(.{ .tool_call = .{
        .call_id = try testing.allocator.dupe(u8, "c1"),
        .name = try testing.allocator.dupe(u8, "bash"),
        .summary = try content.Block.init(testing.allocator, &.{.{ .text = "run server" }}),
    } });
    const now_ms = std.Io.Clock.real.now(testing.io).toMilliseconds();
    try harness.apply(.{ .tool_started = .{
        .call_id = try testing.allocator.dupe(u8, "c1"),
        .started_ms = now_ms,
        .actions = &.{},
    } });
    try harness.apply(.{ .job_started = try makeJob(testing.allocator, "s1/1", "c1", "bash", "run server", now_ms) });
    try harness.apply(.{ .tool_result = .{
        .call_id = try testing.allocator.dupe(u8, "c1"),
        .is_error = false,
        .summary = try content.Block.init(testing.allocator, &.{.{ .text = "started job 1" }}),
        .time = now_ms,
    } });
    try harness.apply(.{ .tool_output = .{
        .call_id = try testing.allocator.dupe(u8, "c1"),
        .text = try testing.allocator.dupe(u8, "listening on :8080\n"),
    } });
    try testing.expectEqualStrings("No background jobs", (tui.toast orelse return error.TestUnexpectedResult).text);
    try testing.expect(tui.pane.feed.transcript.items.items[0].tool.job_running);
    try testing.expectEqualStrings("listening on :8080\n", tui.pane.feed.transcript.items.items[0].tool.output.items);

    // Add a second job and end it immediately; jobs mode shows running first, then ended, with no debounce.
    try harness.apply(.{ .job_started = try makeJob(testing.allocator, "s1/2", "c2", "bash", "quick check", now_ms) });
    try harness.apply(.{ .job_ended = .{
        .id = try testing.allocator.dupe(u8, "s1/2"),
        .status = .failed,
        .ended_ms = now_ms,
    } });

    try testing.expect(try tui.handle(ctrl('s')));
    try testing.expect(try tui.handle(.{ .key_press = .{ .codepoint = 'b', .text = "b" } }));
    try testing.expectEqual(@as(u8, 1), tui.keymap.mode_depth);
    try testing.expect(tui.hasActiveMode("jobs"));
    try testing.expectEqual(@as(usize, 2), tui.pane.view.job_rows.len);
    const first_left = try row_view.plain(arena, tui.pane.view.job_rows[0].segments[0]);
    const first_right = try row_view.plain(arena, tui.pane.view.job_rows[0].segments[1]);
    const second_right = try row_view.plain(arena, tui.pane.view.job_rows[1].segments[1]);
    try testing.expect(std.mem.find(u8, first_left, "#1") != null);
    try testing.expectStringStartsWith(first_right, "enter Open \u{b7} x Stop \u{b7} ");
    try testing.expect(std.mem.find(u8, second_right, "failed") != null);
    try testing.expect(std.mem.find(u8, second_right, "Stop") == null);

    // Pressing x on running job 1 sends job_stop.
    try testing.expect(try tui.handle(.{ .key_press = .{ .codepoint = 'x', .text = "x" } }));
    const sent = harness.sent.requests.last().?;
    try testing.expectEqualStrings("s1/1", sent.method.job_stop);

    // Moving down selects job 2, moving up returns to job 1, enter opens call row in transcript mode.
    try testing.expect(try tui.handle(.{ .key_press = .{ .codepoint = 'j', .text = "j" } }));
    try testing.expectEqual(@as(usize, 1), tui.jobs_selected);
    try testing.expect(try tui.handle(.{ .key_press = .{ .codepoint = 'k', .text = "k" } }));
    try testing.expectEqual(@as(usize, 0), tui.jobs_selected);
    try testing.expect(try tui.handle(.{ .key_press = .{ .codepoint = vaxis.Key.enter } }));
    try testing.expect(!tui.hasActiveMode("jobs"));
    try testing.expect(tui.hasActiveMode("transcript"));
    try testing.expect(tui.pane.feed.transcript.items.items[0].tool.open);
    try testing.expectEqual(@as(?usize, 0), if (tui.pane.view.focus) |f| f.index else null);

    // Ending job 1 settles the call row status.
    try harness.apply(.{ .job_ended = .{
        .id = try testing.allocator.dupe(u8, "s1/1"),
        .status = .stopped,
        .ended_ms = now_ms + 1000,
    } });
    const call = tui.pane.feed.transcript.items.items[0].tool;
    try testing.expect(!call.job_running);
    try testing.expectEqual(@as(?protocol.Job.Status, .stopped), call.job_status);

    try harness.apply(.{ .job_removed = try testing.allocator.dupe(u8, "s1/1") });
    try harness.apply(.{ .job_removed = try testing.allocator.dupe(u8, "s1/2") });
    try testing.expectEqual(@as(usize, 0), tui.jobs.items.len);
}

test "jobs mode ends when the jobs of the session are cleared" {
    var harness: Harness = undefined;
    try harness.init(testing.io);
    defer harness.deinit();
    const tui = harness.tui;
    try harness.setSession("s1", "/tmp");
    try harness.apply(.{ .job_started = try makeJob(testing.allocator, "s1/1", "c1", "bash", "run server", 0) });
    try testing.expect(try tui.handle(ctrl('s')));
    try testing.expect(try tui.handle(.{ .key_press = .{ .codepoint = 'b', .text = "b" } }));
    try testing.expect(tui.hasActiveMode("jobs"));

    try harness.apply(.messages_dropped);
    try testing.expect(!tui.hasActiveMode("jobs"));
}

test "searches that found no room for a request are sent once a response arrives" {
    var harness: Harness = undefined;
    try harness.init(testing.io);
    defer harness.deinit();
    const tui = harness.tui;
    while (tui.canRequest()) try tui.enqueue(.{ .job_stop = try testing.allocator.dupe(u8, "s1/1") });
    const sent = harness.sent.requests.items.len;

    try tui.openSearch();
    try tui.search.editor.insert("needle");
    try tui.runSearch(false);
    try tui.findCompactions(tui.pane.feed, null);
    try testing.expectEqual(sent, harness.sent.requests.items.len);

    for (0..2) |_| try harness.apply(.{ .response = .{
        .id = tui.pending.items[0].id,
        .outcome = .{ .err = .{ .code = .busy, .message = try testing.allocator.dupe(u8, "busy") } },
    } });
    try testing.expectEqualStrings("needle", harness.sent.requests.items[sent].method.search.text);
    try testing.expectEqualSlices(
        protocol.SearchRequest.Kind,
        &.{.compaction},
        harness.sent.requests.items[sent + 1].method.search.kinds.?,
    );
}

test "job row stop and open buttons work via mouse outside jobs mode" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var harness: Harness = undefined;
    try harness.init(testing.io);
    defer harness.deinit();
    const tui = harness.tui;
    try harness.setSession("s1", "/tmp");
    var screen: Fixture = undefined;
    try screen.init(24, 80);
    defer screen.deinit();

    const now_ms = std.Io.Clock.real.now(testing.io).toMilliseconds();
    try harness.apply(.{ .tool_call = .{
        .call_id = try dupe("c1"),
        .name = try dupe("bash"),
        .summary = try content.Block.init(testing.allocator, &.{.{ .text = "sleep 10" }}),
    } });
    try harness.apply(.{
        .job_started = try makeJob(testing.allocator, "s1/1", "c1", "bash", "sleep 10", now_ms - 500),
    });
    try tui.draw(screen.win);

    var job_y: ?u16 = null;
    for (0..24) |idx| {
        const y: u16 = @intCast(idx);
        const line = try screen.row(y, arena);
        if (std.mem.find(u8, line, "#1") != null) {
            try testing.expect(std.mem.find(u8, line, "\u{2197}") != null);
            try testing.expect(std.mem.find(u8, line, "\u{25a0}") != null);
            job_y = y;
            break;
        }
    }
    const y0: i16 = @intCast(job_y orelse return error.TestUnexpectedResult);

    _ = try tui.handle(.{ .mouse = .{ .col = 77, .row = y0, .button = .none, .mods = .{}, .type = .motion } });
    try testing.expectEqual(vaxis.Mouse.Shape.pointer, tui.mouse_shape);
    try testing.expectEqual(@as(?View.JobHover, .{ .row = 0, .action = .stop }), tui.pane.view.job_hover);
    try tui.draw(screen.win);
    const hovered_line = try screen.row(@intCast(y0), arena);
    try testing.expect(std.mem.find(u8, hovered_line, "\u{00b7}\u{00b7}\u{00b7}") != null);
    try testing.expect(screen.win.readCell(2, @intCast(y0)).?.style.bold);

    _ = try tui.handle(.{ .mouse = .{ .col = 4, .row = y0, .button = .none, .mods = .{}, .type = .motion } });
    try testing.expectEqual(@as(?View.JobHover, null), tui.pane.view.job_hover);
    try tui.draw(screen.win);
    const unhovered_line = try screen.row(@intCast(y0), arena);
    try testing.expect(std.mem.find(u8, unhovered_line, "\u{00b7}\u{00b7}\u{00b7}") == null);
    try testing.expect(!screen.win.readCell(2, @intCast(y0)).?.style.bold);

    _ = try tui.handle(.{ .mouse = .{ .col = 77, .row = y0, .button = .left, .mods = .{}, .type = .press } });
    _ = try tui.handle(.{ .mouse = .{ .col = 77, .row = y0, .button = .left, .mods = .{}, .type = .release } });
    try testing.expectEqualStrings("s1/1", harness.sent.requests.last().?.method.job_stop);

    _ = try tui.handle(.{ .mouse = .{ .col = 74, .row = y0, .button = .left, .mods = .{}, .type = .press } });
    _ = try tui.handle(.{ .mouse = .{ .col = 74, .row = y0, .button = .left, .mods = .{}, .type = .release } });
    try testing.expect(tui.hasActiveMode("transcript"));
    try testing.expect(tui.pane.feed.transcript.items.items[0].tool.open);
}

test "tool action icon hover clears when the pointer moves away" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var harness: Harness = undefined;
    try harness.init(testing.io);
    defer harness.deinit();
    const tui = harness.tui;
    try harness.setSession("s1", "/tmp");
    var screen: Fixture = undefined;
    try screen.init(24, 80);
    defer screen.deinit();

    const now_ms = std.Io.Clock.real.now(testing.io).toMilliseconds();
    try harness.apply(.{ .tool_call = .{
        .call_id = try dupe("c1"),
        .name = try dupe("bash"),
        .summary = try content.Block.init(testing.allocator, &.{.{ .text = "sleep 10" }}),
    } });
    const actions_slice = try testing.allocator.alloc(protocol.Available, 2);
    actions_slice[0] = .{
        .name = try dupe("tool_stop"),
        .label = try dupe("Stop"),
        .description = try dupe("Stop"),
    };
    actions_slice[1] = .{
        .name = try dupe("tool_background"),
        .label = try dupe("Background"),
        .description = try dupe("Background"),
    };
    try harness.apply(.{ .tool_started = .{
        .call_id = try dupe("c1"),
        .started_ms = now_ms - 5000,
        .actions = actions_slice,
    } });
    try tui.pane.feed.transcript.setActionHints(tui.pane.feed.transcript.items.items[0].tool, &.{
        .{ .name = "tool_stop", .label = "Stop", .key = "alt+x" },
        .{ .name = "tool_background", .label = "Background", .key = "alt+b" },
    });
    try harness.showTools();
    try tui.draw(screen.win);

    var icon_y: ?u16 = null;
    var icon_x: ?u16 = null;
    for (0..24) |idx| {
        const y: u16 = @intCast(idx);
        for (0..77) |col_idx| {
            const x: u16 = @intCast(col_idx);
            const c0 = screen.win.readCell(x, y) orelse continue;
            const c1 = screen.win.readCell(x + 1, y) orelse continue;
            const c2 = screen.win.readCell(x + 2, y) orelse continue;
            const c3 = screen.win.readCell(x + 3, y) orelse continue;
            if (std.mem.eql(u8, c0.char.grapheme, "S") and
                std.mem.eql(u8, c1.char.grapheme, "t") and
                std.mem.eql(u8, c2.char.grapheme, "o") and
                std.mem.eql(u8, c3.char.grapheme, "p"))
            {
                icon_y = y;
                icon_x = x;
                break;
            }
        }
        if (icon_y != null) break;
    }
    const y0 = icon_y orelse return error.TestUnexpectedResult;
    const x0 = icon_x orelse return error.TestUnexpectedResult;
    _ = arena;

    const over: vaxis.Mouse = .{
        .col = @intCast(x0),
        .row = @intCast(y0),
        .button = .none,
        .mods = .{},
        .type = .motion,
    };
    _ = try tui.handle(.{ .mouse = over });
    try testing.expectEqual(vaxis.Mouse.Shape.pointer, tui.mouse_shape);
    try testing.expectEqual(
        @as(?transcripts.Transcript.ToolActionHover, .{ .index = 0, .action_index = 0 }),
        tui.pane.feed.transcript.tool_action_hover,
    );
    try tui.draw(screen.win);
    try testing.expect(screen.win.readCell(x0, y0).?.style.bold);

    tui.dirty = false;
    const away: vaxis.Mouse = .{ .col = 0, .row = 0, .button = .none, .mods = .{}, .type = .motion };
    _ = try tui.handle(.{ .mouse = away });
    try testing.expectEqual(
        @as(?transcripts.Transcript.ToolActionHover, null),
        tui.pane.feed.transcript.tool_action_hover,
    );
    try testing.expect(tui.dirty);
    try tui.draw(screen.win);
    try testing.expect(!screen.win.readCell(x0, y0).?.style.bold);
}

test "job rows respect tool_presentation across icon availability" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var icons: ui_icons.Icons = .init(testing.allocator);
    defer icons.deinit();
    var look = tui_options.Look.default;
    var changes_at: ?i64 = null;
    const job: protocol.Job = .{
        .id = "s/1",
        .agent = "s",
        .call_id = "c1",
        .tool = "lua",
        .icon = "code",
        .summary = "Check alarm",
        .started_ms = 1_000,
    };

    look.tool_presentation = .icon;
    const compact_icon = try Tui.formatJobRow(
        arena,
        &view_theme.default,
        &look,
        &icons,
        &job,
        3_000,
        false,
        false,
        false,
        0,
        "",
        &changes_at,
    );
    try testing.expectEqualStrings("code", compact_icon[0][2].icon.?);
    try testing.expectEqualStrings("", compact_icon[0][2].text);

    const compact_plain = try Tui.formatJobRow(
        arena,
        &view_theme.default,
        &look,
        null,
        &job,
        3_000,
        false,
        false,
        false,
        0,
        "",
        &changes_at,
    );
    try testing.expectEqual(@as(?[]const u8, null), compact_plain[0][2].icon);
    try testing.expectEqualStrings("lua", compact_plain[0][2].text);

    look.tool_presentation = .both;
    const both = try Tui.formatJobRow(
        arena,
        &view_theme.default,
        &look,
        &icons,
        &job,
        3_000,
        false,
        false,
        false,
        0,
        "",
        &changes_at,
    );
    try testing.expectEqualStrings("code", both[0][2].icon.?);
    try testing.expectEqualStrings("", both[0][2].text);
    try testing.expectEqual(view_theme.default.tool_running_icon, both[0][2].resolved.?);
    try testing.expectEqualStrings(" lua", both[0][3].text);
    try testing.expectEqual(view_theme.default.tool_running_name, both[0][3].resolved.?);

    look.tool_presentation = .name;
    const name_only = try Tui.formatJobRow(
        arena,
        &view_theme.default,
        &look,
        &icons,
        &job,
        3_000,
        false,
        false,
        false,
        0,
        "",
        &changes_at,
    );
    try testing.expectEqual(@as(?[]const u8, null), name_only[0][2].icon);
    try testing.expectEqualStrings("lua", name_only[0][2].text);

    look.tool_presentation = .neither;
    const neither = try Tui.formatJobRow(
        arena,
        &view_theme.default,
        &look,
        &icons,
        &job,
        3_000,
        false,
        false,
        false,
        0,
        "",
        &changes_at,
    );
    try testing.expectEqualStrings("Check alarm", neither[0][2].text);

    const padded = try Tui.formatJobRow(
        arena,
        &view_theme.default,
        &look,
        null,
        &job,
        3_000,
        false,
        false,
        true,
        2,
        "",
        &changes_at,
    );
    try testing.expectEqualStrings("#1  ", padded[0][1].text);
}

test "Tui.init, submit, and runCoreAction clean up without double free on tripwire errors" {
    const io = testing.io;
    {
        defer Tui.init_tw.reset();
        Tui.init_tw.errorAlways(.apply_bindings, error.OutOfMemory);
        try testing.expectError(error.OutOfMemory, Tui.init(testing.allocator, io));
        try Tui.init_tw.end(.reset);
    }

    const tui = try Tui.init(testing.allocator, io);
    defer tui.deinit();
    const Refuse = struct {
        fn send(_: *anyopaque, _: protocol.Request) bool {
            return false;
        }
    };
    tui.core = .{ .ctx = undefined, .sendFn = Refuse.send };
    tui.session = .{
        .id = try testing.allocator.dupe(u8, "s1"),
        .cwd = try testing.allocator.dupe(u8, "/tmp"),
        .model = try testing.allocator.dupe(u8, "m1"),
        .level = .off,
    };
    try tui.pane.editor.insert("hello");

    {
        defer Tui.submit_tw.reset();
        Tui.submit_tw.errorAlways(.notify_busy, error.OutOfMemory);
        try testing.expectError(error.OutOfMemory, tui.submit(.normal));
        try Tui.submit_tw.end(.reset);
    }
    {
        defer Tui.run_action_tw.reset();
        Tui.run_action_tw.errorAlways(.notify_busy, error.OutOfMemory);
        try testing.expectError(error.OutOfMemory, tui.runCoreAction("demo.action", "{}"));
        try Tui.run_action_tw.end(.reset);
    }
}

test "an action flow that runs out of memory at any point is freed once" {
    var failing: testing.FailingAllocator = .init(testing.allocator, .{});
    const tui = try Tui.init(failing.allocator(), testing.io);
    defer tui.deinit();
    const Refuse = struct {
        fn send(_: *anyopaque, _: protocol.Request) bool {
            return false;
        }
    };
    tui.core = .{ .ctx = undefined, .sendFn = Refuse.send };
    const params = [_]actions.Param{.{ .name = "id" }};
    tui.pane.feed.available = .{ .actions = try owned.dupe(failing.allocator(), @as([]const protocol.Available, &.{.{
        .name = "demo.action",
        .label = "Demo",
        .params = &params,
    }})) };

    for ([_]enum { core, tui }{ .core, .tui }) |target| {
        const finished = for (0..500) |offset| {
            failing.fail_index = failing.alloc_index + offset;
            defer failing.fail_index = std.math.maxInt(usize);
            const started = switch (target) {
                .core => tui.startCoreAction("demo.action", "{\"other\":1}", true),
                .tui => tui.startTuiParamFlow(.remove_surface, null, &params, "{\"other\":1}", null),
            };
            if (started) |_| break true else |err| try testing.expectEqual(error.OutOfMemory, err);
        } else false;
        try testing.expect(finished);
    }
}

test "useOptions updates look across all live and saved panes without dangling pointers" {
    var harness: Harness = undefined;
    try harness.init(testing.io);
    defer harness.deinit();
    const tui = harness.tui;
    try harness.setSession("s1", "/tmp");
    try tui.openPane("s1/1", .vertical);
    try tui.useOptions(
        "{\"theme\":{\"name\":\"tokyo-night\"},\"thinking\":\"hidden\",\"tools\":\"expanded\",\"timestamps\":true}",
    );
    for (tui.workspace.panes.items) |pane| {
        try testing.expect(pane.view.look.eql(tui.screen.look));
        try testing.expect(pane.view.timestamps);
    }
    for (tui.workspace.feeds.items) |feed| {
        try testing.expectEqual(transcripts.ThinkingDisplay.hidden, feed.transcript.thinking);
        try testing.expectEqual(transcripts.ToolsDisplay.expanded, feed.transcript.tools);
    }
    try tui.showSession("s2");
    try tui.useOptions("{\"theme\":{\"name\":\"catppuccin-mocha\"}}");
    for (tui.workspace.saved.items) |saved| {
        for (saved.panes.items) |pane| {
            try testing.expect(pane.view.look.eql(tui.screen.look));
        }
    }
}

test "zoom hides unfocused panes and jobs mode checks the focused pane's agent" {
    var harness: Harness = undefined;
    try harness.init(testing.io);
    defer harness.deinit();
    const tui = harness.tui;
    try harness.setSession("s", "/tmp");
    const root = tui.pane;
    try tui.openPane("s/1", .vertical);
    const child = tui.pane;

    try testing.expect(tui.shows(root));
    try testing.expect(tui.shows(child));
    tui.currentTab().zoomed = true;
    try testing.expect(!tui.shows(root));
    try testing.expect(tui.shows(child));

    try harness.apply(.{ .job_started = .{
        .id = try dupe("s/j1"),
        .agent = try dupe("s"),
        .call_id = try dupe("c1"),
        .tool = try dupe("bash"),
        .summary = try dupe("sleep 1"),
        .started_ms = 1,
    } });
    // Child pane has no jobs of its own, so entering jobs mode refuses.
    try tui.enterMode("{\"name\":\"jobs\"}");
    try testing.expect(!tui.hasActiveMode("jobs"));
    // Root pane has the job, so entering jobs mode succeeds, and switching to child pops it.
    try tui.focusPane(root);
    try tui.enterMode("{\"name\":\"jobs\"}");
    try testing.expect(tui.hasActiveMode("jobs"));
    try tui.focusPane(child);
    try testing.expect(!tui.hasActiveMode("jobs"));
}

test "openAgentPicker falls back to agent name when title is empty" {
    var harness: Harness = undefined;
    try harness.init(testing.io);
    defer harness.deinit();
    const tui = harness.tui;
    try harness.setSession("s", "/tmp");
    try harness.apply(.{ .agent_started = .{
        .agent = .{
            .id = try dupe("s/1"),
            .parent = try dupe("s"),
            .call_id = try dupe("c1"),
            .name = try dupe("researcher"),
            .title = try dupe(""),
            .cwd = try dupe("/tmp"),
        },
    } });
    try tui.openAgentPicker();
    const open = tui.dialogs.open.items[tui.dialogs.open.items.len - 1];
    try testing.expectEqualStrings("researcher", open.dialog.questions[0].options[0].label);
}

test "openAgentPicker lists hidden agents on demand and leaves out removed agents" {
    var harness: Harness = undefined;
    try harness.init(testing.io);
    defer harness.deinit();
    const tui = harness.tui;
    try harness.setSession("s", "/tmp");
    for ([_][]const u8{ "s", "s/1", "s/2", "s/3" }) |id| {
        try harness.apply(.{ .agent_started = .{
            .agent = .{
                .id = try dupe(id),
                .parent = try dupe(if (id.len > 1) "s" else ""),
                .call_id = try dupe(""),
                .name = try dupe("default"),
                .title = try dupe(id),
                .cwd = try dupe("/tmp"),
                .hidden = std.mem.eql(u8, id, "s/2"),
            },
        } });
    }
    try harness.apply(.{ .agent_removed = try dupe("s/3") });
    try testing.expectEqual(3, tui.agents.items.len);
    try testing.expect(!tui.turns.contains("s/3"));
    try tui.openAgentPicker();
    const first = tui.dialogs.top().?.dialog.questions[0].options;
    try testing.expectEqual(3, first.len);
    try testing.expectEqualStrings("s", first[0].label);
    try testing.expectEqualStrings("s/1", first[1].label);
    try testing.expectEqualStrings("Show 1 hidden agent\u{2026}", first[2].label);

    try typeFilter(tui, "hidden");
    try harness.key(vaxis.Key.enter);
    try testing.expectEqual(dialog_view.Source.agent_picker, tui.dialogs.focused().?.source);
    const expanded = tui.dialogs.top().?.dialog.questions[0];
    try testing.expectEqualStrings("Hidden agents", expanded.header);
    try testing.expectEqual(1, expanded.options.len);
    try testing.expectEqualStrings("s/2", expanded.options[0].label);

    try harness.key(vaxis.Key.enter);
    try testing.expectEqualStrings("s/2", tui.agentOf(tui.pane.feed));
    try tui.openAgentPicker();
    const viewed = tui.dialogs.top().?.dialog.questions[0].options;
    try testing.expectEqual(3, viewed.len);
    for (viewed) |option| try testing.expect(std.mem.find(u8, option.label, "hidden") == null);
}

test "a running hidden agent does not make liveState running or label root dialogs" {
    var harness: Harness = undefined;
    try harness.init(testing.io);
    defer harness.deinit();
    const tui = harness.tui;
    try harness.setSession("s", "/tmp");
    try harness.apply(.{ .agent_started = .{
        .agent = .{
            .id = try dupe("s"),
            .parent = try dupe(""),
            .call_id = try dupe(""),
            .name = try dupe("default"),
            .title = try dupe("s"),
            .cwd = try dupe("/tmp"),
        },
    } });
    try harness.apply(.{ .agent_started = .{
        .agent = .{
            .id = try dupe("s/1"),
            .parent = try dupe("s"),
            .call_id = try dupe(""),
            .name = try dupe("default"),
            .title = try dupe("triage"),
            .cwd = try dupe("/tmp"),
            .hidden = true,
        },
    } });
    try testing.expect(tui.hasChildren());
    try testing.expectEqualStrings("", tui.askerLabel("s"));
    try testing.expectEqualStrings("triage", tui.askerLabel("s/1"));
    try harness.apply(.{ .agent_updated = .{
        .agent = .{
            .id = try dupe("s/1"),
            .parent = try dupe("s"),
            .call_id = try dupe(""),
            .name = try dupe("default"),
            .title = try dupe("triage"),
            .cwd = try dupe("/tmp"),
            .hidden = true,
        },
        .state = .{ .started_ms = 1234 },
    } });
    try testing.expectEqual(session_list.LiveState.idle, tui.liveState());
    try harness.apply(.{ .dialog_opened = try (protocol.Dialog{
        .id = 7,
        .agent = "s/1",
        .activity = "Needs approval",
        .questions = &.{.{
            .header = "Approve",
            .options = &.{.{ .label = "Yes" }},
        }},
    }).dupe(testing.allocator) });
    try testing.expectEqual(session_list.LiveState.blocked, tui.liveState());
}

test "a hidden agent chosen from the new tab picker opens in a new tab" {
    var harness: Harness = undefined;
    try harness.init(testing.io);
    defer harness.deinit();
    const tui = harness.tui;
    try harness.setSession("s", "/tmp");
    try harness.apply(.{ .agent_started = .{
        .agent = .{
            .id = try dupe("s/1"),
            .parent = try dupe("s"),
            .call_id = try dupe(""),
            .name = try dupe("default"),
            .title = try dupe("triage"),
            .cwd = try dupe("/tmp"),
            .hidden = true,
        },
    } });
    try testing.expectEqual(1, tui.workspace.tabs.items.len);
    try tui.openNewTabPicker();
    try typeFilter(tui, "hidden");
    try harness.key(vaxis.Key.enter);
    try harness.key(vaxis.Key.enter);
    try testing.expectEqual(2, tui.workspace.tabs.items.len);
    try testing.expectEqualStrings("s/1", tui.agentOf(tui.pane.feed));
}

test "openAgentPicker caps finished child agents and expands them on selection" {
    var harness: Harness = undefined;
    try harness.init(testing.io);
    defer harness.deinit();
    const tui = harness.tui;
    try harness.setSession("s", "/tmp");
    try harness.apply(.{ .agent_started = .{
        .agent = .{
            .id = try dupe("s"),
            .parent = try dupe(""),
            .call_id = try dupe(""),
            .name = try dupe("default"),
            .title = try dupe("main"),
            .cwd = try dupe("/tmp"),
        },
    } });
    for (1..8) |n| {
        const id = try testing.allocator.print("s/{d}", .{n});
        const title = try testing.allocator.print("task {d}", .{n});
        try harness.apply(.{ .agent_started = .{
            .agent = .{
                .id = id,
                .parent = try dupe("s"),
                .call_id = try dupe("c"),
                .name = try dupe("default"),
                .title = title,
                .cwd = try dupe("/tmp"),
            },
            .state = .{ .active_ms = @intCast(n * 1_000) },
        } });
    }
    try tui.openAgentPicker();
    const first = tui.dialogs.top().?.dialog.questions[0].options;
    try testing.expectEqual(@as(usize, 7), first.len);
    try testing.expectEqualStrings("main", first[0].label);
    try testing.expectEqualStrings("task 7", first[1].label);
    try testing.expectEqualStrings("task 3", first[5].label);
    try testing.expectEqualStrings("Show all 7 finished agents\u{2026}", first[6].label);

    try typeFilter(tui, "show all");
    try harness.key(vaxis.Key.enter);
    try testing.expectEqual(dialog_view.Source.agent_picker, tui.dialogs.focused().?.source);
    const expanded = tui.dialogs.top().?.dialog.questions[0];
    try testing.expectEqualStrings("Finished agents", expanded.header);
    try testing.expectEqual(@as(usize, 7), expanded.options.len);
    try testing.expectEqualStrings("task 7", expanded.options[0].label);
    try testing.expectEqualStrings("task 1", expanded.options[6].label);
}

test "the pill's arrows and the prompt keys jump between prompts" {
    var harness: Harness = undefined;
    try harness.init(testing.io);
    defer harness.deinit();
    const tui = harness.tui;
    const view = &tui.pane.view;
    for (&[_][]const u8{ "one", "two", "three" }) |msg| {
        try harness.apply(.{ .user_message = .{ .text = try dupe(msg), .time = 1 } });
        try harness.apply(.{ .reply_started = .{ .time = 1 } });
        try harness.apply(.{ .text_delta = try dupe("a\n\nb\n\nc\n\nd\n\ne\n\nf") });
    }
    var screen: Fixture = undefined;
    try screen.init(12, 40);
    defer screen.deinit();
    try tui.draw(screen.win);

    try testing.expectEqual(.passed, try tui.runUiAction("next_prompt", ""));
    try testing.expect(view.follow);

    const scroll = &view.bars.scroll_view.scroll;
    try testing.expect(try tui.handle(.{ .key_press = .{ .codepoint = vaxis.Key.up, .mods = .{ .shift = true } } }));
    try tui.draw(screen.win);
    try testing.expectEqual(4, scroll.top);

    const Click = struct {
        fn at(target: *Tui, col: u16, row: u16) !void {
            for ([_]vaxis.Mouse.Type{ .press, .release }) |kind| {
                _ = try target.handle(.{ .mouse = .{
                    .col = @intCast(col),
                    .row = @intCast(row),
                    .button = .left,
                    .mods = .{},
                    .type = kind,
                } });
            }
        }
    };
    const up = view.pill orelse return error.TestUnexpectedResult;
    try Click.at(tui, up.col + 1, up.row);
    try tui.draw(screen.win);
    try testing.expectEqual(2, scroll.top);

    const down = view.pill orelse return error.TestUnexpectedResult;
    try Click.at(tui, down.col + down.width - 2, down.row);
    try tui.draw(screen.win);
    try testing.expectEqual(4, scroll.top);

    try testing.expect(try tui.handle(.{ .key_press = .{ .codepoint = vaxis.Key.down, .mods = .{ .shift = true } } }));
    try tui.draw(screen.win);
    try testing.expect(view.follow);

    try tui.enterMode("{\"name\":\"transcript\"}");
    try testing.expect(tui.hasActiveMode("transcript"));
    _ = try tui.runUiAction("prev_prompt", "");
    try tui.draw(screen.win);
    try testing.expect(tui.hasActiveMode("transcript"));
    try testing.expectEqual(4, view.focus.?.index);
    _ = try tui.runUiAction("next_prompt", "");
    try tui.draw(screen.win);
    try testing.expect(view.follow);
    try testing.expect(!tui.hasActiveMode("transcript"));
}

test "a prompt jump works before a new pane is drawn" {
    var harness: Harness = undefined;
    try harness.init(testing.io);
    defer harness.deinit();
    const tui = harness.tui;
    try harness.setSession("s1", "/tmp");
    try harness.apply(.{ .user_message = .{ .text = try dupe("one"), .time = 1 } });
    tui.width = 120;
    tui.height = 40;
    try tui.openPane("s1/0", .vertical);
    _ = try tui.runUiAction("prev_prompt", "");
    try testing.expect(!tui.pane.view.follow);
    try testing.expectEqual(0, tui.pane.view.bars.scroll_view.scroll.top);
}

test "a jump to the bottom cancels a prompt jump that waits for earlier pages" {
    var harness: Harness = undefined;
    try harness.init(testing.io);
    defer harness.deinit();
    const tui = harness.tui;
    try harness.setSession("s1", "/tmp");
    try harness.apply(.{ .replay_started = .{ .from = 40, .to = 60, .last = 60 } });
    for (0..25) |_| {
        try harness.apply(.{ .reply_started = .{ .time = 1 } });
        try harness.apply(.{ .text_delta = try dupe("reply") });
    }
    try harness.apply(.{ .replay_ended = .{ .from = 40, .to = 60, .last = 60 } });
    var screen: Fixture = undefined;
    try screen.init(12, 40);
    defer screen.deinit();
    try tui.draw(screen.win);

    const scroll = &tui.pane.view.bars.scroll_view.scroll;
    _ = try tui.runUiAction("prev_prompt", "");
    try tui.draw(screen.win);
    _ = try tui.runUiAction("scroll_bottom", "");
    try tui.draw(screen.win);
    for (0..20) |_| {
        _ = try tui.runUiAction("page_up", "");
        try tui.draw(screen.win);
    }
    try testing.expectEqual(0, scroll.top);

    try harness.apply(.{ .replay_started = .{ .from = 0, .to = 39, .last = 60 } });
    try harness.apply(.{ .reply = .{ .id = 0, .time = 1, .thinking = "", .text = try dupe("oldest reply") } });
    try harness.apply(.{ .user_message = .{ .id = 1, .text = try dupe("question"), .time = 1 } });
    try harness.apply(.{ .reply = .{ .id = 2, .time = 1, .thinking = "", .text = try dupe("answer") } });
    try harness.apply(.{ .replay_ended = .{ .from = 0, .to = 39, .last = 60 } });
    try testing.expectEqual(0, scroll.top);
}

test "a jump to the previous prompt loads earlier pages until it finds one" {
    var harness: Harness = undefined;
    try harness.init(testing.io);
    defer harness.deinit();
    const tui = harness.tui;
    try harness.setSession("s1", "/tmp");
    try harness.apply(.{ .replay_started = .{ .from = 40, .to = 60, .last = 60 } });
    for (0..25) |_| {
        try harness.apply(.{ .reply_started = .{ .time = 1 } });
        try harness.apply(.{ .text_delta = try dupe("reply") });
    }
    try harness.apply(.{ .replay_ended = .{ .from = 40, .to = 60, .last = 60 } });
    var screen: Fixture = undefined;
    try screen.init(12, 40);
    defer screen.deinit();
    try tui.draw(screen.win);

    const scroll = &tui.pane.view.bars.scroll_view.scroll;
    const requests = harness.sent.count(.replay);
    _ = try tui.runUiAction("prev_prompt", "");
    try tui.draw(screen.win);
    try testing.expectEqual(requests + 1, harness.sent.count(.replay));

    try harness.apply(.{ .replay_started = .{ .from = 20, .to = 39, .last = 60 } });
    try harness.apply(.{ .reply_started = .{ .time = 1 } });
    try harness.apply(.{ .text_delta = try dupe("older reply") });
    try harness.apply(.{ .replay_ended = .{ .from = 20, .to = 39, .last = 60 } });
    try tui.draw(screen.win);
    try testing.expectEqual(requests + 2, harness.sent.count(.replay));

    try harness.apply(.{ .replay_started = .{ .from = 0, .to = 19, .last = 60 } });
    try harness.apply(.{ .reply_started = .{ .time = 1 } });
    try harness.apply(.{ .text_delta = try dupe("oldest reply") });
    try harness.apply(.{ .user_message = .{ .text = try dupe("question"), .time = 1 } });
    try harness.apply(.{ .reply_started = .{ .time = 1 } });
    try harness.apply(.{ .text_delta = try dupe("answer") });
    try harness.apply(.{ .replay_ended = .{ .from = 0, .to = 19, .last = 60 } });
    try tui.draw(screen.win);
    const items = tui.pane.feed.transcript.items.items;
    try testing.expectEqualStrings("question", items[scroll.top].user.text);
}

test "openJob loads earlier replay pages until the job's tool call is found and syncs job state" {
    var harness: Harness = undefined;
    try harness.init(testing.io);
    defer harness.deinit();
    const tui = harness.tui;
    const gpa = testing.allocator;
    try harness.setSession("s1", "/tmp");

    try harness.apply(.{ .replay_started = .{ .from = 40, .to = 60, .last = 60 } });
    for (0..25) |i| {
        const msg = try gpa.print("latest {d}", .{i});
        try harness.apply(.{ .user_message = .{ .text = msg, .time = @intCast(100 + i) } });
    }
    try harness.apply(.{ .replay_ended = .{ .from = 40, .to = 60, .last = 60 } });

    const now_ms = std.Io.Clock.real.now(testing.io).toMilliseconds();
    var job = try makeJob(gpa, "j1", "old-call", "bash", "sleep 60", now_ms);
    job.progress = try dupe("running step 2");
    try harness.apply(.{ .job_started = job });
    tui.jobs.items[0].started_ms = now_ms - 500;
    try tui.showChrome();
    try testing.expectEqual(@as(usize, 1), tui.pane.view.job_rows.len);
    try testing.expect(tui.pane.view.job_rows[0].kind.job.openable);

    const replays_before = harness.sent.count(.replay);
    try tui.enterMode("{\"name\":\"jobs\"}");
    try harness.key(vaxis.Key.enter);
    try testing.expect(!tui.hasActiveMode("jobs"));
    try testing.expectEqual(replays_before + 1, harness.sent.count(.replay));
    const page1_req = harness.sent.requests.items[harness.sent.requests.items.len - 1].method.replay;
    try testing.expectEqual(39, page1_req.to);

    try harness.apply(.{ .replay_started = .{ .from = 20, .to = 39, .last = 60 } });
    try harness.apply(.{ .user_message = .{ .text = try dupe("mid"), .time = 50 } });
    try harness.apply(.{ .replay_ended = .{ .from = 20, .to = 39, .last = 60 } });
    try testing.expectEqual(replays_before + 2, harness.sent.count(.replay));
    const page2_req = harness.sent.requests.items[harness.sent.requests.items.len - 1].method.replay;
    try testing.expectEqual(19, page2_req.to);

    try harness.apply(.{ .replay_started = .{ .from = 0, .to = 19, .last = 60 } });
    try harness.apply(.{ .tool_call = .{
        .call_id = try dupe("old-call"),
        .name = try dupe("bash"),
        .summary = try .init(gpa, &.{.{ .text = "sleep 60" }}),
    } });
    try harness.apply(.{ .tool_result = .{
        .call_id = try dupe("old-call"),
        .is_error = false,
        .summary = try .init(gpa, &.{}),
        .time = 10,
    } });
    try harness.apply(.{ .replay_ended = .{ .from = 0, .to = 19, .last = 60 } });

    try testing.expect(tui.hasActiveMode("transcript"));
    const focused_idx = tui.pane.view.focus.?.index;
    const opened = tui.pane.feed.transcript.items.items[focused_idx].tool;
    try testing.expectEqualStrings("old-call", opened.id);
    try testing.expect(opened.open);
    try testing.expect(opened.job_running);
    try testing.expectEqualStrings("running step 2", opened.progress);

    try harness.apply(.{ .replay_started = .{ .from = 10, .to = 60, .last = 60 } });
    try harness.apply(.{ .replay_ended = .{ .from = 10, .to = 60, .last = 60 } });
    var missing = try makeJob(gpa, "j2", "absent-call", "bash", "echo x", now_ms);
    missing.started_ms = now_ms - 500;
    try harness.apply(.{ .job_started = missing });
    try tui.openJob(tui.pane, "j2");
    try harness.apply(.{ .replay_started = .{ .from = 0, .to = 9, .last = 60 } });
    try harness.apply(.{ .replay_ended = .{ .from = 0, .to = 9, .last = 60 } });
    try testing.expectEqual(@as(?[]u8, null), tui.pane.feed.pending_open_call);
    try harness.expectToast(.err, "Job call is not in this transcript");
}

test "an earlier page during an active turn preserves running state and active tool grouping" {
    var harness: Harness = undefined;
    try harness.init(testing.io);
    defer harness.deinit();
    const tui = harness.tui;
    const gpa = testing.allocator;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    try harness.setSession("s", "/tmp");
    try harness.startRun();
    try testing.expect(tui.pane.feed.transcript.running);

    for ([_][]const u8{ "c1", "c2" }) |id| {
        try harness.apply(.{ .tool_call = .{
            .call_id = try dupe(id),
            .name = try dupe("edit"),
            .summary = try .init(gpa, &.{.{ .text = id }}),
        } });
        try harness.apply(.{ .tool_result = .{
            .call_id = try dupe(id),
            .is_error = false,
            .summary = try .init(gpa, &.{.{ .text = "ok" }}),
            .time = 10,
        } });
    }
    try harness.apply(.{ .tool_call = .{
        .call_id = try dupe("c3"),
        .name = try dupe("bash"),
        .summary = try .init(gpa, &.{.{ .text = "check" }}),
    } });
    try harness.showTools();

    try tui.pane.feed.transcript.addGapsBefore(42);
    tui.pane.feed.loading = .{ .id = 0, .range = .{ .to = 41 } };
    try harness.apply(.{ .replay_started = .{ .from = 0, .to = 41, .last = 60 } });
    try harness.apply(.{ .user_message = .{ .text = try dupe("earlier"), .time = 1 } });
    try harness.apply(.{ .replay_ended = .{ .from = 0, .to = 41, .last = 60 } });

    try testing.expect(tui.pane.feed.transcript.running);
    const places = try tui.pane.feed.transcript.places(arena);
    try testing.expectEqual(@as(?transcripts.Group, null), places[1].group);
    try testing.expect(!places[1].hidden);
    try testing.expect(!places[2].hidden);
    try testing.expect(!places[3].hidden);
}

test "transcript mode o opens an agent pane and exits transcript mode across agent call shapes" {
    var harness: Harness = undefined;
    try harness.init(testing.io);
    defer harness.deinit();
    const tui = harness.tui;
    const gpa = testing.allocator;
    try harness.setSession("s", "/tmp");
    tui.width = 120;
    tui.height = 40;

    try harness.apply(.{ .agent_started = .{
        .agent = .{
            .id = try dupe("s/1"),
            .parent = try dupe("s"),
            .call_id = try dupe("spawn-1"),
            .name = try dupe("researcher"),
            .title = try dupe("Direct spawn"),
            .cwd = try dupe("/tmp"),
        },
    } });
    try harness.apply(.{ .agent_started = .{
        .agent = .{
            .id = try dupe("s/2"),
            .parent = try dupe("s"),
            .call_id = try dupe("lua-1/1"),
            .name = try dupe("reviewer"),
            .title = try dupe("Lua spawn"),
            .cwd = try dupe("/tmp"),
        },
    } });
    try harness.apply(.{ .tool_call = .{
        .call_id = try dupe("spawn-1"),
        .name = try dupe("agent__spawn"),
        .summary = try .init(gpa, &.{.{ .text = "researcher: Direct spawn" }}),
    } });
    try harness.apply(.{ .tool_result = .{
        .call_id = try dupe("spawn-1"),
        .is_error = false,
        .summary = try .init(gpa, &.{}),
        .time = 1,
    } });
    try harness.apply(.{ .tool_call = .{
        .call_id = try dupe("lua-1"),
        .name = try dupe("lua"),
        .summary = try .init(gpa, &.{.{ .text = "Spawn reviewer" }}),
    } });
    try harness.apply(.{ .tool_result = .{
        .call_id = try dupe("lua-1"),
        .is_error = false,
        .summary = try .init(gpa, &.{}),
        .time = 2,
    } });
    try harness.apply(.{ .tool_call = .{
        .call_id = try dupe("msg-1"),
        .name = try dupe("agent__message"),
        .summary = try .init(gpa, &.{.{ .text = "to s/2" }}),
    } });
    try harness.apply(.{ .tool_result = .{
        .call_id = try dupe("msg-1"),
        .is_error = false,
        .summary = try .init(gpa, &.{}),
        .time = 3,
    } });
    try harness.apply(.{ .post = .{
        .text = try dupe("reply"),
        .origin = .agent,
        .from_agent = try dupe("s/2"),
        .time = 4,
    } });

    const root = tui.pane;
    try testing.expectEqualStrings("s/2", tui.messageRecipientAgentId("to /2").?);
    try testing.expectEqualStrings("s", tui.messageRecipientAgentId("to /0").?);
    const cases = [_]struct { idx: usize, expected: []const u8 }{
        .{ .idx = 0, .expected = "s/1" },
        .{ .idx = 1, .expected = "s/2" },
        .{ .idx = 2, .expected = "s/2" },
        .{ .idx = 3, .expected = "s/2" },
    };
    for (cases) |c| {
        try tui.focusPane(root);
        try tui.enterMode("{\"name\":\"transcript\"}");
        root.view.focusItem(c.idx);
        if (c.idx == 3) {
            const item = &root.feed.transcript.items.items[c.idx];
            try testing.expectEqual(@as(?bool, false), transcript_view.openState(item));
            try harness.key(vaxis.Key.enter);
            try testing.expectEqual(@as(?bool, true), transcript_view.openState(item));
            try harness.key(' ');
            try testing.expectEqual(@as(?bool, false), transcript_view.openState(item));
        }
        try harness.key('o');
        try testing.expect(!tui.hasActiveMode("transcript"));
        try testing.expectEqual(@as(?@TypeOf(root.view.focus.?), null), root.view.focus);
        try testing.expectEqualStrings(c.expected, tui.agentOf(tui.pane.feed));
        try tui.closePane(tui.pane);
    }

    try tui.focusPane(root);
    root.feed.transcript.setToolGroupMin(2);
    try tui.enterMode("{\"name\":\"transcript\"}");
    root.view.focus = .{ .index = 0, .group = true };
    try harness.key('o');
    try testing.expect(!tui.hasActiveMode("transcript"));
    try testing.expectEqualStrings("s/1", tui.agentOf(tui.pane.feed));
    try tui.closePane(tui.pane);
}

test "Tui.run keeps its event queue open after IncompatibleCore so fallback can attach again" {
    const io = testing.io;
    const tui = try Tui.init(testing.allocator, io);
    defer tui.deinit();

    var bad: Sent = .{};
    defer bad.deinit();
    try tui.loop.postEvent(.{ .core = .{ .message = .{ .response = .{
        .id = 0,
        .outcome = .{ .err = .{ .code = .incompatible } },
    } } } });
    try testing.expectError(error.IncompatibleCore, tui.run(bad.sink()));
    try testing.expectEqual(1, bad.count(.attach));

    var good: Sent = .{};
    defer good.deinit();
    try tui.loop.postEvent(.{ .core_ended = try dupe("bye") });
    const outcome = try tui.run(good.sink());
    try testing.expectEqual(.core_failed, outcome);
    try testing.expectEqual(1, good.count(.attach));
}

test "steady-state Tui.draw makes zero heap allocations" {
    const CountingAllocator = @import("../base/CountingAllocator.zig");
    var counting: CountingAllocator = .init(testing.allocator);
    const gpa = counting.allocator();
    const tui = try Tui.init(gpa, testing.io);
    defer tui.deinit();
    tui.width = 80;
    tui.height = 24;
    tui.pane.feed.transcript.apply(.{
        .reply = .{
            .time = 1,
            .thinking = "",
            .text = try gpa.dupe(
                u8,
                "world\n\n| Group | Fields | Owner |\n| --- | --- | --- |\n" ++
                    "| Env | `cwd`, `env`, `home` | Process lifetime after startup |",
            ),
        },
    });

    var screen = try vaxis.Screen.init(testing.allocator, .{ .rows = 24, .cols = 80, .x_pixel = 0, .y_pixel = 0 });
    defer screen.deinit(testing.allocator);
    const win: vaxis.Window = .{
        .x_off = 0,
        .y_off = 0,
        .parent_x_off = 0,
        .parent_y_off = 0,
        .width = 80,
        .height = 24,
        .screen = &screen,
    };

    try tui.draw(win);
    try tui.draw(win);
    const before = counting.counts();
    try tui.draw(win);
    const after = counting.counts();
    try testing.expectEqual(@as(u64, 0), after.allocations - before.allocations);
}

test "tui.session_info requests the agent's status and shows its details with copy buttons" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var harness: Harness = undefined;
    try harness.init(testing.io);
    defer harness.deinit();
    const tui = harness.tui;
    try harness.setSession("s1", "/tmp/work");

    try testing.expectEqual(.handled, try tui.runUiAction("session_info", ""));
    const req = harness.sent.requests.items[harness.sent.requests.items.len - 1];
    try testing.expect(req.method == .status);
    try testing.expectEqualStrings("s1", req.method.status.agent.?);
    try testing.expect(req.method.status.details);
    try testing.expect(req.method.status.usage);
    try testing.expect(!req.method.status.models);

    try harness.apply(.{ .response = .{
        .id = req.id,
        .outcome = .{ .result = .{ .status = .{ .session = .{}, .details = .{
            .session_id = try dupe("s1"),
            .agent_id = try dupe("s1"),
            .title = try dupe("Demo"),
            .cwd = try dupe("/tmp/work"),
            .journal_path = try dupe("/tmp/s1.jsonl"),
            .journal_bytes = 2048,
            .pid = 42,
            .model = try dupe("fake/fake"),
            .clients = 1,
            .agents = 1,
            .user_messages = 3,
            .assistant_messages = 3,
            .tool_calls = 5,
            .cache = .{ .warming = .{
                .state = .waiting,
                .interval_s = 270,
                .next_in_s = 125,
                .pings = 2,
                .cost_usd = 0.04,
            } },
        }, .usage = .{
            .model = try dupe("fake/fake"),
            .request = .{ .input = 3 },
            .session = used: {
                var used: protocol.Used = .{};
                try used.map.put(testing.allocator, try dupe("fake/fake"), .{
                    .input = 1_000,
                    .output = 200,
                    .cache_read = 3_000,
                });
                try used.map.put(testing.allocator, try dupe("fake/cheap"), .{
                    .input = 500,
                    .output = 50,
                    .cache_read = 400,
                    .cache_write = 100,
                });
                break :used used;
            },
            .cost = .{ .usd = 0.0123, .unpriced = 1 },
            .costs = costs: {
                var costs: std.json.ArrayHashMap(f64) = .{};
                try costs.map.put(testing.allocator, try dupe("fake/fake"), 0.0123);
                break :costs costs;
            },
            .context_tokens = 500,
            .context_window = 1000,
        } } } },
    } });
    try testing.expect(tui.info.isOpen());

    var screen: Fixture = undefined;
    try screen.init(40, 100);
    defer screen.deinit();
    try tui.draw(screen.win);
    try testing.expect(try screenHas(&screen, arena, "Session:       s1"));
    try testing.expect(!try screenHas(&screen, arena, "Copy session ID"));
    try testing.expect(try screenHas(&screen, arena, "Esc close"));
    try testing.expect(!try screenHas(&screen, arena, "Enter"));
    try testing.expect(try screenHas(&screen, arena, "Directory:     /tmp/work"));
    try testing.expect(try screenHas(&screen, arena, "/tmp/s1.jsonl (2.0 KiB)"));
    try testing.expect(try screenHas(&screen, arena, "3 prompts"));
    try testing.expect(try screenHas(&screen, arena, "Context:       500 / 1000 (50.0%)"));
    try testing.expect(try screenHas(&screen, arena, "Cost:          $0.0123+"));
    try testing.expect(try screenHas(&screen, arena, "Cache hit:     68.0%"));
    try testing.expect(try screenHas(
        &screen,
        arena,
        "Cache warming: waiting (next in 2m 5s · every 4m 30s) · 2 pings ($0.0400)",
    ));
    try testing.expect(try screenHas(&screen, arena, "Model         In  Out  Cache    Hit     Cost"));
    try testing.expect(try screenHas(&screen, arena, "fake/fake   1000  200   3000  75.0%  $0.0123"));
    try testing.expect(try screenHas(&screen, arena, "fake/cheap   500   50    400  40.0%        \u{2014}"));

    for ([_][]const u8{ "Session:", "Directory:", "Journal:" }) |label| {
        const at = try screenFind(&screen, arena, label) orelse return error.TestUnexpectedResult;
        const row = try screen.row(at.row, arena);
        try testing.expect(std.mem.find(u8, row, "Copy") != null);
    }
    const title = try screenFind(&screen, arena, "Title:") orelse return error.TestUnexpectedResult;
    try testing.expect(std.mem.find(u8, try screen.row(title.row, arena), "Copy") == null);

    const session = try screenFind(&screen, arena, "Session:") orelse return error.TestUnexpectedResult;
    const button = try screenFindIn(&screen, arena, session.row, "Copy") orelse return error.TestUnexpectedResult;
    _ = try tui.handle(.{ .mouse = .{
        .col = @intCast(button),
        .row = @intCast(session.row),
        .button = .none,
        .mods = .{},
        .type = .motion,
    } });
    try testing.expectEqual(vaxis.Mouse.Shape.pointer, tui.mouse_shape);
    _ = try tui.handle(.{ .mouse = .{
        .col = @intCast(session.col),
        .row = @intCast(session.row),
        .button = .none,
        .mods = .{},
        .type = .motion,
    } });
    try testing.expectEqual(vaxis.Mouse.Shape.default, tui.mouse_shape);
    try testing.expect(try tui.handle(.{ .mouse = .{
        .col = @intCast(button),
        .row = @intCast(session.row),
        .button = .left,
        .mods = .{},
        .type = .press,
    } }));
    try testing.expect(tui.info.isOpen());
    try testing.expectEqualStrings("Copied session ID", (tui.toast orelse return error.TestUnexpectedResult).text);

    try testing.expect(try tui.handle(.{ .key_press = .{ .codepoint = vaxis.Key.escape } }));
    try testing.expect(!tui.info.isOpen());
}

test "info box blocks paste, wheel, and docked core dialog keys, and closes on disconnect" {
    var harness: Harness = undefined;
    try harness.init(testing.io);
    defer harness.deinit();
    const tui = harness.tui;
    tui.width = 80;
    tui.height = 24;

    try harness.apply(try dialogOpen(.{ .id = 7, .questions = textQuestion("") }));
    try tui.info.show("Session info", &.{
        .{ .label = "Session:", .value = "s1", .copy = .{ .name = "session ID", .value = "s1" } },
    }, &.{});

    try tui.applyPaste("should not paste");
    try testing.expectEqualStrings("", tui.pane.editor.text.items);

    tui.showShape(.pointer);
    try testing.expect(try tui.handle(.{ .key_press = .{ .codepoint = vaxis.Key.escape } }));
    try testing.expect(!tui.info.isOpen());
    try testing.expect(!tui.dialogs.isEmpty());
    try testing.expectEqual(vaxis.Mouse.Shape.default, tui.mouse_shape);

    try tui.info.show("Session info", &.{.{ .label = "Session:", .value = "s1" }}, &.{});
    tui.resetConnection();
    try testing.expect(!tui.info.isOpen());
}

test "surface_updated opens a companion split only when open is true, reuses it, and re-opens when requested" {
    var harness: Harness = undefined;
    try harness.init(testing.io);
    defer harness.deinit();
    const tui = harness.tui;
    tui.width = 120;
    tui.height = 40;
    const agent_pane = tui.pane;

    const makeSurface = struct {
        fn build(id: []const u8, title: []const u8, body_text: []const u8, version: u64, open: bool) !protocol.Surface {
            const parts = try content.dupeBody(testing.allocator, &.{.{
                .title = .{ .text = title },
                .bundle = .{ .entries = &.{.{ .mime = content.mime_plain, .value = .{ .text = body_text } }} },
            }});
            errdefer content.deinitBody(testing.allocator, parts);
            return .{
                .id = try testing.allocator.dupe(u8, id),
                .agent = try testing.allocator.dupe(u8, "s1"),
                .title = try testing.allocator.dupe(u8, title),
                .parts = parts,
                .version = version,
                .updated_ms = 1000,
                .open = open,
            };
        }
    }.build;

    try harness.apply(.{ .surface_updated = try makeSurface("quiet", "Quiet", "bg", 1, false) });
    try testing.expectEqual(@as(usize, 1), tui.workspace.panes.items.len);
    try testing.expectEqualStrings("Quiet", tui.findSurface("quiet").?.title);

    try harness.apply(.{ .surface_updated = try makeSurface("walkthrough", "Loop.zig", "step 1", 1, true) });
    try testing.expectEqual(@as(usize, 2), tui.workspace.panes.items.len);
    try testing.expectEqual(agent_pane, tui.pane);
    const surf_pane = tui.workspace.firstPaneOnSurface("walkthrough") orelse return error.TestUnexpectedResult;
    try testing.expectEqualStrings("walkthrough", surf_pane.feed.surface.?);
    try testing.expectEqual(@as(usize, 1), surf_pane.feed.transcript.items.items.len);

    try harness.apply(.{ .surface_updated = try makeSurface("walkthrough", "core.zig", "step 2", 2, false) });
    try testing.expectEqual(@as(usize, 2), tui.workspace.panes.items.len);
    try testing.expectEqualStrings("core.zig", tui.findSurface("walkthrough").?.title);

    try harness.apply(.{ .surface_updated = try makeSurface("diagram", "Arch", "boxes", 1, true) });
    try testing.expectEqual(@as(usize, 2), tui.workspace.panes.items.len);
    try testing.expectEqualStrings("diagram", surf_pane.feed.surface.?);

    try harness.apply(.{ .surface_updated = try makeSurface("walkthrough", "core.zig v3", "step 3", 3, false) });
    try testing.expectEqual(@as(usize, 2), tui.workspace.panes.items.len);
    try testing.expectEqualStrings("diagram", surf_pane.feed.surface.?);
    try testing.expectEqualStrings("core.zig v3", tui.findSurface("walkthrough").?.title);

    try tui.closePane(surf_pane);
    try testing.expectEqual(@as(usize, 1), tui.workspace.panes.items.len);
    try harness.apply(.{ .surface_updated = try makeSurface("diagram", "Arch v2", "boxes 2", 2, false) });
    try testing.expectEqual(@as(usize, 1), tui.workspace.panes.items.len);
    try harness.apply(.{ .surface_updated = try makeSurface("walkthrough", "core.zig v4", "step 4", 4, false) });
    try testing.expectEqual(@as(usize, 1), tui.workspace.panes.items.len);

    try harness.apply(.{ .surface_updated = try makeSurface("diagram", "Arch v3", "boxes 3", 3, true) });
    try testing.expectEqual(@as(usize, 2), tui.workspace.panes.items.len);
    try testing.expectEqual(agent_pane, tui.pane);
    const reopened_pane = tui.workspace.firstPaneOnSurface("diagram") orelse return error.TestUnexpectedResult;
    try tui.closePane(reopened_pane);
    try testing.expectEqual(@as(usize, 1), tui.workspace.panes.items.len);

    try harness.apply(.{ .surface_updated = try makeSurface("existing-board", "Board", "rows", 5, false) });
    try testing.expectEqual(@as(usize, 1), tui.workspace.panes.items.len);
    try testing.expectEqualStrings("Board", tui.findSurface("existing-board").?.title);

    try tui.openSurface("diagram", .vertical);
    try testing.expectEqual(@as(usize, 2), tui.workspace.panes.items.len);
    try testing.expectEqualStrings("diagram", tui.pane.feed.surface.?);
}

test "a click on a part's title opens it and an update keeps it open" {
    var harness: Harness = undefined;
    try harness.init(testing.io);
    defer harness.deinit();
    const tui = harness.tui;
    var screen: Fixture = undefined;
    try screen.init(30, 100);
    defer screen.deinit();
    tui.width = 100;
    tui.height = 30;

    const update = struct {
        fn apply(target: *Harness, version: u64, text: []const u8) !void {
            const gpa = testing.allocator;
            try target.apply(.{ .surface_updated = .{
                .id = try gpa.dupe(u8, "diff"),
                .agent = try gpa.dupe(u8, "s1"),
                .title = try gpa.dupe(u8, "Changes"),
                .parts = try content.dupeBody(gpa, &.{.{
                    .title = .{ .text = "a.txt" },
                    .fold = .collapsed,
                    .id = "a",
                    .bundle = .{ .entries = &.{.{ .mime = content.mime_plain, .value = .{ .text = text } }} },
                }}),
                .version = version,
                .updated_ms = 1000,
                .open = version == 1,
            } });
        }
    }.apply;

    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const find = struct {
        fn find(fixture: *Fixture, scratch: std.mem.Allocator, needle: []const u8) !?struct { row: u16, col: u16 } {
            for (0..fixture.win.height) |line| {
                const text = try fixture.row(@intCast(line), scratch);
                const at = std.mem.find(u8, text, needle) orelse continue;
                return .{ .row = @intCast(line), .col = @intCast(try std.unicode.utf8CountCodepoints(text[0..at])) };
            }
            return null;
        }
    }.find;

    try update(&harness, 1, "alpha");
    try tui.draw(screen.win);
    try testing.expectEqual(null, try find(&screen, arena, "alpha"));
    const title = (try find(&screen, arena, "a.txt")).?;
    for ([_]vaxis.Mouse.Type{ .press, .release }) |kind| {
        _ = try tui.handle(.{ .mouse = .{
            .col = @intCast(title.col),
            .row = @intCast(title.row),
            .button = .left,
            .mods = .{},
            .type = kind,
        } });
    }
    try tui.draw(screen.win);
    try testing.expect(try find(&screen, arena, "alpha") != null);

    try update(&harness, 2, "gamma");
    try tui.draw(screen.win);
    try testing.expect(try find(&screen, arena, "gamma") != null);
}

test "Part.actions chips render on titled and untitled parts and dispatch action_run without toggling folds" {
    var harness: Harness = undefined;
    try harness.init(testing.io);
    defer harness.deinit();
    const tui = harness.tui;
    try harness.setSession("s1", "/tmp");
    var screen: Fixture = undefined;
    try screen.init(30, 100);
    defer screen.deinit();
    tui.width = 100;
    tui.height = 30;

    const gpa = testing.allocator;
    try harness.apply(.{ .surface_updated = .{
        .id = try gpa.dupe(u8, "board"),
        .agent = try gpa.dupe(u8, "s1/2"),
        .title = try gpa.dupe(u8, "Board"),
        .parts = try content.dupeBody(gpa, &.{
            .{
                .title = .{ .text = "item.zig" },
                .fold = .collapsed,
                .id = "item",
                .actions = &.{
                    .{
                        .name = "board.open",
                        .label = "Open",
                        .icon = "eye",
                        .args = .{ .text = "{\"id\":42}" },
                    },
                    .{
                        .name = "board.copy",
                        .label = "Copy",
                        .args = .{ .text = "{\"id\":99}" },
                    },
                },
                .bundle = .{ .entries = &.{.{ .mime = content.mime_plain, .value = .{ .text = "hidden-body" } }} },
            },
            .{
                .actions = &.{
                    .{ .name = "board.refresh" },
                    .{ .name = "board.reset", .label = "Reset" },
                },
                .bundle = .{ .entries = &.{.{ .mime = content.mime_plain, .value = .{ .text = "summary-line" } }} },
            },
        }),
        .version = 1,
        .updated_ms = 1000,
        .open = true,
    } });

    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const find = struct {
        fn find(fixture: *Fixture, scratch: std.mem.Allocator, needle: []const u8) !?struct { row: u16, col: u16 } {
            for (0..fixture.win.height) |line| {
                const text = try fixture.row(@intCast(line), scratch);
                const at = std.mem.find(u8, text, needle) orelse continue;
                return .{ .row = @intCast(line), .col = @intCast(try std.unicode.utf8CountCodepoints(text[0..at])) };
            }
            return null;
        }
    }.find;

    try tui.draw(screen.win);
    try testing.expectEqual(null, try find(&screen, arena, "hidden-body"));
    const title_pos = (try find(&screen, arena, "item.zig")).?;
    const open_chip = (try find(&screen, arena, "[Open]")).?;
    const copy_chip = (try find(&screen, arena, "[Copy]")).?;
    try testing.expectEqual(title_pos.row, open_chip.row);
    try testing.expectEqual(title_pos.row, copy_chip.row);
    try testing.expect(open_chip.col > title_pos.col);
    try testing.expect(copy_chip.col > open_chip.col + 6);

    const before_open = harness.sent.count(.action_run);
    for ([_]vaxis.Mouse.Type{ .press, .release }) |kind| {
        _ = try tui.handle(.{ .mouse = .{
            .col = @intCast(open_chip.col + 1),
            .row = @intCast(open_chip.row),
            .button = .left,
            .mods = .{},
            .type = kind,
        } });
    }
    try testing.expectEqual(before_open + 1, harness.sent.count(.action_run));
    const req1 = lastMethod(&harness).action_run;
    try testing.expectEqualStrings("s1/2", req1.agent);
    try testing.expectEqualStrings("board.open", req1.name);
    try testing.expectEqualStrings("{\"id\":42}", req1.args.text);
    try testing.expectEqualStrings("", req1.surface);

    const before_copy = harness.sent.count(.action_run);
    for ([_]vaxis.Mouse.Type{ .press, .release }) |kind| {
        _ = try tui.handle(.{ .mouse = .{
            .col = @intCast(copy_chip.col + 1),
            .row = @intCast(copy_chip.row),
            .button = .left,
            .mods = .{},
            .type = kind,
        } });
    }
    try testing.expectEqual(before_copy + 1, harness.sent.count(.action_run));
    const req_copy = lastMethod(&harness).action_run;
    try testing.expectEqualStrings("s1/2", req_copy.agent);
    try testing.expectEqualStrings("board.copy", req_copy.name);
    try testing.expectEqualStrings("{\"id\":99}", req_copy.args.text);

    try tui.draw(screen.win);
    try testing.expectEqual(null, try find(&screen, arena, "hidden-body"));

    for ([_]vaxis.Mouse.Type{ .press, .release }) |kind| {
        _ = try tui.handle(.{ .mouse = .{
            .col = @intCast(title_pos.col),
            .row = @intCast(title_pos.row),
            .button = .left,
            .mods = .{},
            .type = kind,
        } });
    }
    try tui.draw(screen.win);
    try testing.expect(try find(&screen, arena, "hidden-body") != null);

    const refresh_chip = (try find(&screen, arena, "[board.refresh]")).?;
    const reset_chip = (try find(&screen, arena, "[Reset]")).?;
    const summary_pos = (try find(&screen, arena, "summary-line")).?;
    try testing.expectEqual(refresh_chip.row, reset_chip.row);
    try testing.expect(reset_chip.col > refresh_chip.col + 15);
    try testing.expect(refresh_chip.row < summary_pos.row);

    const before_blank = harness.sent.count(.action_run);
    for ([_]vaxis.Mouse.Type{ .press, .release }) |kind| {
        _ = try tui.handle(.{ .mouse = .{
            .col = @intCast(reset_chip.col + 10),
            .row = @intCast(reset_chip.row),
            .button = .left,
            .mods = .{},
            .type = kind,
        } });
    }
    try testing.expectEqual(before_blank, harness.sent.count(.action_run));

    const before_refresh = harness.sent.count(.action_run);
    for ([_]vaxis.Mouse.Type{ .press, .release }) |kind| {
        _ = try tui.handle(.{ .mouse = .{
            .col = @intCast(refresh_chip.col + 1),
            .row = @intCast(refresh_chip.row),
            .button = .left,
            .mods = .{},
            .type = kind,
        } });
    }
    try testing.expectEqual(before_refresh + 1, harness.sent.count(.action_run));
    const req2 = lastMethod(&harness).action_run;
    try testing.expectEqualStrings("s1/2", req2.agent);
    try testing.expectEqualStrings("board.refresh", req2.name);
    try testing.expectEqualStrings("", req2.args.text);

    const before_reset = harness.sent.count(.action_run);
    for ([_]vaxis.Mouse.Type{ .press, .release }) |kind| {
        _ = try tui.handle(.{ .mouse = .{
            .col = @intCast(reset_chip.col + 1),
            .row = @intCast(reset_chip.row),
            .button = .left,
            .mods = .{},
            .type = kind,
        } });
    }
    try testing.expectEqual(before_reset + 1, harness.sent.count(.action_run));
    const req3 = lastMethod(&harness).action_run;
    try testing.expectEqualStrings("s1/2", req3.agent);
    try testing.expectEqualStrings("board.reset", req3.name);
    try testing.expectEqualStrings("", req3.args.text);
}

test "mime_input part focuses on click, edits UTF-8, dispatches merged action_run on Enter, and blurs on Esc" {
    var harness: Harness = undefined;
    try harness.init(testing.io);
    defer harness.deinit();
    const tui = harness.tui;
    try harness.setSession("s1", "/tmp");
    var screen: Fixture = undefined;
    try screen.init(30, 100);
    defer screen.deinit();
    tui.width = 100;
    tui.height = 30;

    const gpa = testing.allocator;
    const payload =
        "{\"action\":\"review.ask\",\"placeholder\":\"Ask a question...\"," ++
        "\"label\":\"Ask\",\"field\":\"question\"," ++
        "\"args\":{\"surface_id\":\"ask-board\",\"question\":\"base\"}}";
    try harness.apply(.{ .surface_updated = .{
        .id = try gpa.dupe(u8, "ask-board"),
        .agent = try gpa.dupe(u8, "s1/2"),
        .title = try gpa.dupe(u8, "Ask Board"),
        .parts = try content.dupeBody(gpa, &.{
            .{
                .bundle = .{ .entries = &.{
                    .{ .mime = content.mime_input, .value = .{ .json = payload } },
                    .{ .mime = content.mime_plain, .value = .{ .text = "plain fallback" } },
                } },
            },
        }),
        .version = 1,
        .updated_ms = 1000,
        .open = true,
    } });

    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const find = struct {
        fn find(fixture: *Fixture, scratch: std.mem.Allocator, needle: []const u8) !?struct { row: u16, col: u16 } {
            for (0..fixture.win.height) |line| {
                const text = try fixture.row(@intCast(line), scratch);
                const at = std.mem.find(u8, text, needle) orelse continue;
                return .{ .row = @intCast(line), .col = @intCast(try std.unicode.utf8CountCodepoints(text[0..at])) };
            }
            return null;
        }
    }.find;

    try tui.draw(screen.win);
    const placeholder_pos = (try find(&screen, arena, "Ask a question...")).?;
    const ask_chip = (try find(&screen, arena, "[Ask]")).?;
    try testing.expectEqual(placeholder_pos.row, ask_chip.row);
    try testing.expect(ask_chip.col > placeholder_pos.col);

    for ([_]vaxis.Mouse.Type{ .press, .release }) |kind| {
        _ = try tui.handle(.{ .mouse = .{
            .col = @intCast(placeholder_pos.col),
            .row = @intCast(placeholder_pos.row),
            .button = .left,
            .mods = .{},
            .type = kind,
        } });
    }
    try testing.expect(tui.pane.feed.transcript.hasFocusedPartInput());

    const typed = [_]vaxis.Key{
        .{ .codepoint = 'c', .text = "c" },
        .{ .codepoint = 'a', .text = "a" },
        .{ .codepoint = 'f', .text = "f" },
        .{ .codepoint = 0x00e9, .text = "é" },
        .{ .codepoint = 'x', .text = "x" },
        .{ .codepoint = vaxis.Key.backspace },
        .{ .codepoint = '?', .text = "?" },
    };
    for (typed) |key| _ = try tui.handle(.{ .key_press = key });
    try tui.draw(screen.win);
    try testing.expect(try find(&screen, arena, "café?") != null);

    const before_submit = harness.sent.count(.action_run);
    _ = try tui.handle(.{ .key_press = .{ .codepoint = vaxis.Key.enter } });
    try testing.expectEqual(before_submit + 1, harness.sent.count(.action_run));
    const req = lastMethod(&harness).action_run;
    try testing.expectEqualStrings("s1/2", req.agent);
    try testing.expectEqualStrings("review.ask", req.name);
    try testing.expectEqualStrings("{\"surface_id\":\"ask-board\",\"question\":\"café?\"}", req.args.text);
    try testing.expect(!tui.pane.feed.transcript.hasFocusedPartInput());

    try tui.draw(screen.win);
    try testing.expect(try find(&screen, arena, "Ask a question...") != null);

    for ([_]vaxis.Mouse.Type{ .press, .release }) |kind| {
        _ = try tui.handle(.{ .mouse = .{
            .col = @intCast(placeholder_pos.col),
            .row = @intCast(placeholder_pos.row),
            .button = .left,
            .mods = .{},
            .type = kind,
        } });
    }
    try testing.expect(tui.pane.feed.transcript.hasFocusedPartInput());
    _ = try tui.handle(.{ .key_press = .{ .codepoint = 'h', .text = "h" } });
    try tui.applyPaste("i\nthere");
    try harness.apply(.{ .surface_updated = .{
        .id = try gpa.dupe(u8, "ask-board"),
        .agent = try gpa.dupe(u8, "s1/2"),
        .title = try gpa.dupe(u8, "Ask Board"),
        .parts = try content.dupeBody(gpa, &.{
            .{
                .bundle = .{ .entries = &.{
                    .{ .mime = content.mime_input, .value = .{ .json = payload } },
                    .{ .mime = content.mime_plain, .value = .{ .text = "plain fallback" } },
                } },
            },
        }),
        .version = 2,
        .updated_ms = 2000,
        .open = false,
    } });
    try testing.expect(tui.pane.feed.transcript.hasFocusedPartInput());
    try tui.draw(screen.win);
    const line1_pos = (try find(&screen, arena, "hi")).?;
    const line2_pos = (try find(&screen, arena, "there")).?;
    try testing.expectEqual(line1_pos.row + 1, line2_pos.row);
    const ask_chip2 = (try find(&screen, arena, "[Ask]")).?;
    try testing.expectEqual(line2_pos.row, ask_chip2.row);

    _ = try tui.handle(.{ .key_press = .{ .codepoint = vaxis.Key.enter, .mods = .{ .shift = true } } });
    _ = try tui.handle(.{ .key_press = .{ .codepoint = '!', .text = "!" } });
    try tui.draw(screen.win);
    const ask_chip3 = (try find(&screen, arena, "[Ask]")).?;
    try testing.expectEqual(line2_pos.row + 1, ask_chip3.row);

    _ = try tui.handle(.{ .mouse = .{
        .col = @intCast(ask_chip3.col + 1),
        .row = @intCast(ask_chip3.row),
        .button = .none,
        .mods = .{},
        .type = .motion,
    } });
    try testing.expect(tui.pane.feed.transcript.part_input_hover != null);
    try testing.expectEqual(vaxis.Mouse.Shape.pointer, tui.mouse_shape);

    _ = try tui.handle(.{ .key_press = .{ .codepoint = vaxis.Key.escape } });
    try testing.expect(!tui.pane.feed.transcript.hasFocusedPartInput());

    const before_chip = harness.sent.count(.action_run);
    for ([_]vaxis.Mouse.Type{ .press, .release }) |kind| {
        _ = try tui.handle(.{ .mouse = .{
            .col = @intCast(ask_chip3.col + 1),
            .row = @intCast(ask_chip3.row),
            .button = .left,
            .mods = .{},
            .type = kind,
        } });
    }
    try testing.expectEqual(before_chip + 1, harness.sent.count(.action_run));
    const req2 = lastMethod(&harness).action_run;
    try testing.expectEqualStrings("{\"surface_id\":\"ask-board\",\"question\":\"hi\\nthere\\n!\"}", req2.args.text);
    try testing.expect(!tui.pane.feed.transcript.hasFocusedPartInput());
    try testing.expect(tui.pane.feed.transcript.part_input_feedback != null);

    for ([_]vaxis.Mouse.Type{ .press, .release }) |kind| {
        _ = try tui.handle(.{ .mouse = .{
            .col = @intCast(placeholder_pos.col),
            .row = @intCast(placeholder_pos.row),
            .button = .left,
            .mods = .{},
            .type = kind,
        } });
    }
    try testing.expect(tui.pane.feed.transcript.hasFocusedPartInput());
    for ([_]vaxis.Mouse.Type{ .press, .release }) |kind| {
        _ = try tui.handle(.{ .mouse = .{
            .col = 0,
            .row = 0,
            .button = .left,
            .mods = .{},
            .type = kind,
        } });
    }
    try testing.expect(!tui.pane.feed.transcript.hasFocusedPartInput());

    for ([_]vaxis.Mouse.Type{ .press, .release }) |kind| {
        _ = try tui.handle(.{ .mouse = .{
            .col = @intCast(placeholder_pos.col),
            .row = @intCast(placeholder_pos.row),
            .button = .left,
            .mods = .{},
            .type = kind,
        } });
    }
    try testing.expect(tui.pane.feed.transcript.hasFocusedPartInput());
    var osc_out: std.Io.Writer.Allocating = .init(gpa);
    defer osc_out.deinit();
    var env_map: std.process.Environ.Map = .init(gpa);
    defer env_map.deinit();
    tui.vx = try vaxis.init(testing.io, gpa, &env_map, .{});
    defer tui.vx.deinit(gpa, &osc_out.writer);
    tui.vx.setPasteAllocator(gpa);
    tui.vx.caps.clipboard = true;
    try tui.writeClipboardRequest(&osc_out.writer, .{
        .list = "text/plain image/png",
        .location = .clipboard,
        .password = "pw",
    });
    try testing.expect(std.mem.find(u8, osc_out.written(), "dGV4dC9wbGFpbg==") != null);
    try tui.applyPaste("a\"b\\c");
    const before_escape = harness.sent.count(.action_run);
    _ = try tui.handle(.{ .key_press = .{ .codepoint = vaxis.Key.enter } });
    try testing.expectEqual(before_escape + 1, harness.sent.count(.action_run));
    const req_escaped = lastMethod(&harness).action_run;
    try testing.expectEqualStrings(
        "{\"surface_id\":\"ask-board\",\"question\":\"a\\\"b\\\\c\"}",
        req_escaped.args.text,
    );
}

test "tabbed surface switches by click and keys, preserves per-tab scroll, and yields to focused input" {
    var harness: Harness = undefined;
    try harness.init(testing.io);
    defer harness.deinit();
    const tui = harness.tui;
    try harness.setSession("s1", "/tmp");
    const gpa = testing.allocator;
    var screen: Fixture = undefined;
    try screen.init(14, 100);
    defer screen.deinit();
    tui.width = 100;
    tui.height = 14;

    const long_lines =
        "Alpha-01\nAlpha-02\nAlpha-03\nAlpha-04\nAlpha-05\nAlpha-06\nAlpha-07\nAlpha-08\n" ++
        "Alpha-09\nAlpha-10\nAlpha-11\nAlpha-12\nAlpha-13\nAlpha-14\nAlpha-15\nAlpha-16\n" ++
        "Alpha-17\nAlpha-18\nAlpha-19\nAlpha-20\nAlpha-21\nAlpha-22\nAlpha-23\nAlpha-24";
    const input_json = "{\"action\":\"tabs.ask\",\"placeholder\":\"Type here...\"}";
    const nested = [_]content.Part{.{
        .id = "ask",
        .bundle = .{ .entries = &.{
            .{ .mime = content.mime_input, .value = .{ .json = input_json } },
            .{ .mime = content.mime_plain, .value = .{ .text = "fallback" } },
        } },
    }};
    const tab_children = [_]content.Part{
        .{
            .id = "ov",
            .title = .{ .text = "Overview" },
            .bundle = .{ .entries = &.{.{ .mime = content.mime_plain, .value = .{ .text = long_lines } }} },
        },
        .{
            .id = "arch",
            .title = .{ .text = "Architecture" },
            .bundle = .{ .entries = &.{.{ .mime = content.mime_plain, .value = .{ .text = "Beta content" } }} },
            .parts = &nested,
        },
        .{
            .id = "notes",
            .title = .{ .text = "Notes" },
            .bundle = .{ .entries = &.{.{ .mime = content.mime_plain, .value = .{ .text = "Gamma content" } }} },
        },
    };
    const parts = [_]content.Part{.{
        .id = "views",
        .layout = .tabs,
        .parts = &tab_children,
    }};

    try harness.apply(.{ .surface_updated = .{
        .id = try gpa.dupe(u8, "tabs-board"),
        .agent = try gpa.dupe(u8, "s1/0"),
        .title = try gpa.dupe(u8, "Tabs Board"),
        .parts = try content.dupeBody(gpa, &parts),
        .version = 1,
        .updated_ms = 1000,
        .open = true,
    } });
    const surface_pane = blk: {
        for (tui.workspace.panes.items) |p| {
            if (p.feed.surface) |id| {
                if (std.mem.eql(u8, id, "tabs-board")) break :blk p;
            }
        }
        return error.TestUnexpectedResult;
    };
    try tui.focusPane(surface_pane);
    try testing.expectEqualStrings("tabs-board", tui.pane.feed.surface.?);

    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const find = struct {
        fn find(fixture: *Fixture, scratch: std.mem.Allocator, needle: []const u8) !?struct { row: u16, col: u16 } {
            for (0..fixture.win.height) |line| {
                const text = try fixture.row(@intCast(line), scratch);
                const at = std.mem.find(u8, text, needle) orelse continue;
                return .{ .row = @intCast(line), .col = @intCast(try std.unicode.utf8CountCodepoints(text[0..at])) };
            }
            return null;
        }
    }.find;

    try tui.draw(screen.win);
    const arch_pos = (try find(&screen, arena, "Architecture")).?;
    try testing.expect(try find(&screen, arena, "Alpha-01") != null);
    try testing.expect(try find(&screen, arena, "Beta content") == null);

    for ([_]vaxis.Mouse.Type{ .press, .release }) |kind| {
        _ = try tui.handle(.{ .mouse = .{
            .col = @intCast(arch_pos.col + 1),
            .row = @intCast(arch_pos.row),
            .button = .left,
            .mods = .{},
            .type = kind,
        } });
    }
    try tui.draw(screen.win);
    try testing.expect(try find(&screen, arena, "Beta content") != null);
    try testing.expectEqual(@as(u32, 0), tui.pane.view.documentScroll());

    const input_pos = (try find(&screen, arena, "Type here...")).?;
    for ([_]vaxis.Mouse.Type{ .press, .release }) |kind| {
        _ = try tui.handle(.{ .mouse = .{
            .col = @intCast(input_pos.col),
            .row = @intCast(input_pos.row),
            .button = .left,
            .mods = .{},
            .type = kind,
        } });
    }
    try testing.expect(tui.pane.feed.transcript.hasFocusedPartInput());
    for ([_]vaxis.Key{
        .{ .codepoint = '[', .text = "[" },
        .{ .codepoint = ']', .text = "]" },
        .{ .codepoint = '1', .text = "1" },
    }) |key| _ = try tui.handle(.{ .key_press = key });
    try tui.draw(screen.win);
    try testing.expect(try find(&screen, arena, "[]1") != null);
    try testing.expect(try find(&screen, arena, "Beta content") != null);

    _ = try tui.handle(.{ .key_press = .{ .codepoint = vaxis.Key.escape } });
    try testing.expect(!tui.pane.feed.transcript.hasFocusedPartInput());

    _ = try tui.handle(.{ .key_press = .{ .codepoint = '1', .text = "1" } });
    try tui.draw(screen.win);
    try testing.expect(try find(&screen, arena, "Alpha-01") != null);
    tui.pane.view.scrollDown(6);
    try tui.draw(screen.win);
    const scrolled_offset = tui.pane.view.documentScroll();
    try testing.expect(scrolled_offset > 0);

    _ = try tui.handle(.{ .key_press = .{ .codepoint = ']', .text = "]" } });
    try tui.draw(screen.win);
    try testing.expect(try find(&screen, arena, "Beta content") != null);
    try testing.expectEqual(@as(u32, 0), tui.pane.view.documentScroll());

    _ = try tui.handle(.{ .key_press = .{ .codepoint = ']', .text = "]" } });
    try tui.draw(screen.win);
    try testing.expect(try find(&screen, arena, "Gamma content") != null);

    _ = try tui.handle(.{ .key_press = .{ .codepoint = ']', .text = "]" } });
    try tui.draw(screen.win);
    try testing.expectEqual(scrolled_offset, tui.pane.view.documentScroll());

    _ = try tui.handle(.{ .key_press = .{ .codepoint = '[', .text = "[" } });
    try tui.draw(screen.win);
    try testing.expect(try find(&screen, arena, "Gamma content") != null);

    _ = try tui.handle(.{ .key_press = .{ .codepoint = '2', .text = "2" } });
    try tui.draw(screen.win);
    try testing.expect(try find(&screen, arena, "Beta content") != null);

    try testing.expect(tui.keymap.pushMode(.{ .name = "custom_exclusive", .exclusive = true, .once = false }));
    _ = try tui.handle(.{ .key_press = .{ .codepoint = ']', .text = "]" } });
    try tui.draw(screen.win);
    try testing.expect(try find(&screen, arena, "Beta content") != null);
    _ = tui.keymap.popMode();

    try testing.expect(tui.keymap.pushMode(.{ .name = "transcript", .exclusive = true, .once = false }));
    tui.keymap.hints_visible = true;
    _ = try tui.handle(.{ .key_press = .{ .codepoint = ']', .text = "]" } });
    try tui.draw(screen.win);
    try testing.expect(try find(&screen, arena, "Gamma content") != null);
    try testing.expect(!tui.keymap.hints_visible);
    _ = tui.keymap.popMode();
}

/// Shows a display item with a text field, clicks the field, and types `text`.
fn focusField(harness: *Harness, screen: *Fixture, text: []const u8) !void {
    const gpa = testing.allocator;
    const tui = harness.tui;
    tui.width = screen.win.width;
    tui.height = screen.win.height;
    const payload = "{\"action\":\"field.send\",\"placeholder\":\"Type here\"}";
    try harness.apply(.{ .display = .{
        .time = 1000,
        .parts = try content.dupeBody(gpa, &.{.{
            .bundle = .{ .entries = &.{.{ .mime = content.mime_input, .value = .{ .json = payload } }} },
        }}),
    } });
    try tui.draw(screen.win);
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const row, const col = for (0..screen.win.height) |line| {
        const shown = try screen.row(@intCast(line), arena_state.allocator());
        const at = std.mem.find(u8, shown, "Type here") orelse continue;
        break .{ line, try std.unicode.utf8CountCodepoints(shown[0..at]) };
    } else return error.TestUnexpectedResult;
    for ([_]vaxis.Mouse.Type{ .press, .release }) |kind| _ = try tui.handle(.{ .mouse = .{
        .col = @intCast(col),
        .row = @intCast(row),
        .button = .left,
        .mods = .{},
        .type = kind,
    } });
    try testing.expect(tui.pane.feed.transcript.hasFocusedPartInput());
    try tui.applyPaste(text);
}

test "ctrl c in a text field interrupts a turn, else clears the field, else leaves it" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    var harness: Harness = undefined;
    try harness.init(testing.io);
    defer harness.deinit();
    const tui = harness.tui;
    var screen: Fixture = undefined;
    try screen.init(30, 100);
    defer screen.deinit();

    try harness.startRun();
    try harness.allow(&.{"interrupt"});
    try tui.pane.editor.insert("prompt draft");
    try focusField(&harness, &screen, "answer");
    const transcript = &tui.pane.feed.transcript;

    try testing.expect(try tui.handle(ctrl('c')));
    try testing.expectEqualDeep(@as([]const []const u8, &.{"interrupt"}), try harness.ran(arena_state.allocator()));
    try testing.expectEqualStrings("answer", transcript.part_input.?.editor.slice());

    try harness.allow(&.{});
    try testing.expect(try tui.handle(ctrl('c')));
    try testing.expect(transcript.hasFocusedPartInput());
    try testing.expect(transcript.part_input.?.editor.isEmpty());

    try testing.expect(try tui.handle(ctrl('c')));
    try testing.expect(!transcript.hasFocusedPartInput());
    try testing.expectEqualStrings("prompt draft", tui.pane.editor.slice());
}

test "editing keys in a text field follow the key bindings" {
    var harness: Harness = undefined;
    try harness.init(testing.io);
    defer harness.deinit();
    const tui = harness.tui;
    var screen: Fixture = undefined;
    try screen.init(30, 100);
    defer screen.deinit();

    try tui.pane.editor.insert("prompt draft");
    try focusField(&harness, &screen, "one two");
    const field = &tui.pane.feed.transcript.part_input.?.editor;

    try testing.expect(try tui.handle(.{ .key_press = .{ .codepoint = 'b', .mods = .{ .alt = true } } }));
    try testing.expectEqual(@as(usize, 4), field.cursor);
    try testing.expect(try tui.handle(.{ .key_press = .{
        .codepoint = vaxis.Key.left,
        .mods = .{ .ctrl = true },
    } }));
    try testing.expectEqual(@as(usize, 0), field.cursor);
    try testing.expect(try tui.handle(ctrl('d')));
    try testing.expectEqualStrings("ne two", field.slice());
    try testing.expect(try tui.handle(ctrl('j')));
    try testing.expectEqualStrings("\nne two", field.slice());

    try harness.setKeys(&.{
        .{ .key = "f1", .action = "tui.delete_to_end" },
        .{ .key = "ctrl+a", .action = null },
    });
    try testing.expect(try tui.handle(ctrl('a')));
    try testing.expectEqual(@as(usize, 1), field.cursor);
    try harness.key(vaxis.Key.f1);
    try testing.expectEqualStrings("\n", field.slice());
    try testing.expectEqualStrings("prompt draft", tui.pane.editor.slice());
}

test "alt enter submits a text field" {
    var harness: Harness = undefined;
    try harness.init(testing.io);
    defer harness.deinit();
    const tui = harness.tui;
    var screen: Fixture = undefined;
    try screen.init(30, 100);
    defer screen.deinit();

    try tui.pane.editor.insert("prompt draft");
    try focusField(&harness, &screen, "answer");
    try testing.expect(try tui.handle(.{ .key_press = .{
        .codepoint = vaxis.Key.enter,
        .mods = .{ .alt = true },
    } }));
    const sent = lastMethod(&harness).action_run;
    try testing.expectEqualStrings("field.send", sent.name);
    try testing.expectEqualStrings("{\"text\":\"answer\"}", sent.args.text);
    try testing.expect(!tui.pane.feed.transcript.hasFocusedPartInput());
    try testing.expectEqualStrings("prompt draft", tui.pane.editor.slice());
}

test "ctrl c in a surface pane interrupts the surface's agent, else focuses a prompt" {
    const gpa = testing.allocator;
    for ([_][]const u8{ "s1/2", "s1", "s1" }, [_]bool{ false, false, true }) |agent, listed| {
        var harness: Harness = undefined;
        try harness.init(testing.io);
        defer harness.deinit();
        const tui = harness.tui;
        try harness.setSession("s1", "/tmp");
        const prompt_pane = tui.pane;
        try prompt_pane.editor.insert("prompt draft");
        try harness.apply(.{ .surface_updated = .{
            .id = try gpa.dupe(u8, "board"),
            .agent = try gpa.dupe(u8, agent),
            .title = try gpa.dupe(u8, "Board"),
            .parts = try content.dupeBody(gpa, &.{}),
            .version = 1,
            .updated_ms = 1000,
            .open = true,
        } });
        try tui.focusPane(tui.workspace.firstPaneOnSurface("board").?);

        if (listed) try harness.allow(&.{"interrupt"}) else try harness.runAgent(agent, test_started_ms, "");
        try testing.expect(tui.hintContext().available.len == 1);
        try testing.expect(try tui.handle(ctrl('c')));
        const sent = lastMethod(&harness).action_run;
        try testing.expectEqualStrings("interrupt", sent.name);
        try testing.expectEqualStrings(agent, sent.agent);
        try testing.expect(tui.pane != prompt_pane);

        if (listed) try harness.allow(&.{}) else try harness.idleAgent(agent);
        const count = harness.sent.count(.action_run);
        try testing.expect(try tui.handle(ctrl('c')));
        try testing.expectEqual(count, harness.sent.count(.action_run));
        try testing.expect(tui.pane == prompt_pane);
        try testing.expectEqualStrings("prompt draft", tui.pane.editor.slice());
    }
}

test "a layout with only surface panes follows the session and opens a prompt" {
    const gpa = testing.allocator;
    var harness: Harness = undefined;
    try harness.init(testing.io);
    defer harness.deinit();
    const tui = harness.tui;
    try harness.setSession("s1", "/tmp");
    try harness.apply(.{ .surface_updated = .{
        .id = try gpa.dupe(u8, "board"),
        .agent = try gpa.dupe(u8, "s1"),
        .title = try gpa.dupe(u8, "Board"),
        .parts = try content.dupeBody(gpa, &.{}),
        .version = 1,
        .updated_ms = 1000,
        .open = true,
    } });
    const surface_pane = tui.workspace.firstPaneOnSurface("board").?;
    try tui.closePane(tui.pane);
    try testing.expect(tui.pane == surface_pane);
    try testing.expectEqual(1, tui.workspace.panes.items.len);

    const replays = harness.sent.count(.replay);
    try harness.apply(.messages_dropped);
    try testing.expectEqual(replays, harness.sent.count(.replay));

    try tui.quote("text");
    try testing.expectEqualStrings("s1", tui.agentOf(tui.pane.feed));
    try testing.expect(tui.pane.feed.surface == null);
    try testing.expectEqualStrings("> text\n\n", tui.pane.editor.slice());

    try tui.closePane(tui.pane);
    try testing.expect(tui.pane == surface_pane);
    try testing.expect(try tui.handle(ctrl('c')));
    try testing.expect(tui.pane.feed.surface == null);
    try testing.expectEqual(2, tui.workspace.panes.items.len);
}

test "key sequences and modes work from a text field" {
    var harness: Harness = undefined;
    try harness.init(testing.io);
    defer harness.deinit();
    const tui = harness.tui;
    var screen: Fixture = undefined;
    try screen.init(30, 100);
    defer screen.deinit();

    try focusField(&harness, &screen, "draft");
    const transcript = &tui.pane.feed.transcript;

    try testing.expect(try tui.handle(ctrl('s')));
    try harness.key(vaxis.Key.escape);
    try testing.expect(transcript.hasFocusedPartInput());

    try testing.expect(try tui.handle(ctrl('s')));
    try testing.expect(try tui.handle(.{ .key_press = .{ .codepoint = '?', .text = "?" } }));
    try testing.expect(tui.keymap.hints_visible);
    try testing.expectEqualStrings("draft", transcript.part_input.?.editor.slice());
    try harness.key(vaxis.Key.escape);
    try testing.expect(transcript.hasFocusedPartInput());

    try testing.expect(try tui.handle(ctrl('s')));
    try testing.expect(try tui.handle(.{ .key_press = .{ .codepoint = 't', .text = "t" } }));
    try testing.expect(tui.hasActiveMode("transcript"));
    try testing.expect(!transcript.hasFocusedPartInput());
    try testing.expectEqualStrings("draft", transcript.part_input.?.editor.slice());
}

test "search and a new pane content take the focus from a text field" {
    var harness: Harness = undefined;
    try harness.init(testing.io);
    defer harness.deinit();
    const tui = harness.tui;
    var screen: Fixture = undefined;
    try screen.init(30, 100);
    defer screen.deinit();

    try focusField(&harness, &screen, "draft");
    const transcript = &tui.pane.feed.transcript;
    try tui.openSearch();
    try testing.expect(!transcript.hasFocusedPartInput());
    try harness.key(vaxis.Key.escape);
    try testing.expect(!tui.search.open);

    transcript.part_input.?.focused = true;
    const other = tui.pane;
    try tui.openPane(tui.rootId(), .vertical);
    try tui.focusPane(other);
    transcript.part_input.?.focused = true;
    try tui.showAgent(tui.pane, "s1/2");
    try testing.expect(!transcript.hasFocusedPartInput());
    try testing.expectEqualStrings("draft", transcript.part_input.?.editor.slice());
}

test "prompt actions move the focus from a text field to the prompt" {
    var harness: Harness = undefined;
    try harness.init(testing.io);
    defer harness.deinit();
    const tui = harness.tui;
    var screen: Fixture = undefined;
    try screen.init(30, 100);
    defer screen.deinit();

    try focusField(&harness, &screen, "draft");
    const transcript = &tui.pane.feed.transcript;
    try tui.quote("text");
    try testing.expect(!transcript.hasFocusedPartInput());
    try testing.expectEqualStrings("> text\n\n", tui.pane.editor.slice());

    transcript.part_input.?.focused = true;
    try harness.allow(&.{"recall"});
    try testing.expect(try tui.handle(.{ .key_press = .{ .codepoint = vaxis.Key.up, .mods = .{ .alt = true } } }));
    try testing.expectEqualStrings("recall", lastMethod(&harness).action_run.name);
    try testing.expect(!transcript.hasFocusedPartInput());
    try testing.expectEqualStrings("draft", transcript.part_input.?.editor.slice());
}

test "mime_input in transcript item shifts on tool insert, ignores image clipboard, and clears on collapse" {
    var harness: Harness = undefined;
    try harness.init(testing.io);
    defer harness.deinit();
    const tui = harness.tui;
    try harness.setSession("s1", "/tmp");
    var screen: Fixture = undefined;
    try screen.init(30, 100);
    defer screen.deinit();
    tui.width = 100;
    tui.height = 30;

    const gpa = testing.allocator;
    const payload = "{\"action\":\"transcript.ask\",\"placeholder\":\"Type here\",\"label\":\"Send\"}";
    try harness.apply(.{ .display = .{
        .time = 1000,
        .parts = try content.dupeBody(gpa, &.{
            .{
                .title = .{ .text = "Card" },
                .bundle = .{ .entries = &.{
                    .{ .mime = content.mime_input, .value = .{ .json = payload } },
                } },
            },
        }),
    } });
    try tui.draw(screen.win);

    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const find = struct {
        fn find(fixture: *Fixture, scratch: std.mem.Allocator, needle: []const u8) !?struct { row: u16, col: u16 } {
            for (0..fixture.win.height) |line| {
                const text = try fixture.row(@intCast(line), scratch);
                const at = std.mem.find(u8, text, needle) orelse continue;
                return .{ .row = @intCast(line), .col = @intCast(try std.unicode.utf8CountCodepoints(text[0..at])) };
            }
            return null;
        }
    }.find;

    const pos = (try find(&screen, arena, "Type here")).?;
    for ([_]vaxis.Mouse.Type{ .press, .release }) |kind| {
        _ = try tui.handle(.{ .mouse = .{
            .col = @intCast(pos.col),
            .row = @intCast(pos.row),
            .button = .left,
            .mods = .{},
            .type = kind,
        } });
    }
    try testing.expect(tui.pane.feed.transcript.hasFocusedPartInput());

    try tui.pane.feed.transcript.insertTool(0, .{
        .id = try gpa.dupe(u8, "call-shift"),
        .name = try gpa.dupe(u8, "bash"),
        .call = .{},
    });
    try testing.expect(tui.pane.feed.transcript.hasFocusedPartInput());
    try testing.expectEqual(@as(usize, 1), tui.pane.feed.transcript.part_input.?.index);

    var osc_out: std.Io.Writer.Allocating = .init(gpa);
    defer osc_out.deinit();
    try tui.writeClipboardRequest(&osc_out.writer, .{
        .list = "image/png",
        .location = .clipboard,
        .password = "pw",
    });
    try testing.expectEqual(@as(usize, 0), osc_out.written().len);

    const png_stub = [_]u8{ 0x89, 'P', 'N', 'G', 0x0d, 0x0a, 0x1a, 0x0a };
    try tui.applyClipboard(.{ .items = &.{.{ .mime = "image/png", .data = &png_stub }} });
    try testing.expectEqual(@as(usize, 0), tui.pane.editor.text.items.len);
    try testing.expectEqual(@as(usize, 0), tui.pane.editor.pasteCount());

    tui.pane.feed.transcript.toggleItem(1);
    try testing.expect(!tui.pane.feed.transcript.hasFocusedPartInput());
}

test "action-only rendercall and renderresult tool parts open, stay expandable, and dispatch actions" {
    var harness: Harness = undefined;
    try harness.init(testing.io);
    defer harness.deinit();
    const tui = harness.tui;
    try harness.setSession("s1", "/tmp");
    var screen: Fixture = undefined;
    try screen.init(24, 90);
    defer screen.deinit();
    tui.width = 90;
    tui.height = 24;

    const gpa = testing.allocator;
    try harness.apply(.{ .tool_call = .{
        .call_id = try gpa.dupe(u8, "c1"),
        .name = try gpa.dupe(u8, "custom"),
        .summary = try .init(gpa, &.{.{ .text = "run" }}),
        .body = try content.dupeBody(gpa, &.{.{
            .actions = &.{.{ .name = "call.inspect", .label = "Inspect" }},
        }}),
    } });
    try harness.apply(.{ .tool_result = .{
        .call_id = try gpa.dupe(u8, "c1"),
        .is_error = false,
        .summary = try .init(gpa, &.{.{ .text = "ok" }}),
        .body = try content.dupeBody(gpa, &.{.{
            .actions = &.{.{ .name = "result.apply", .label = "Apply", .args = .{ .text = "{\"n\":7}" } }},
        }}),
        .time = 1000,
    } });

    const tr = &tui.pane.feed.transcript;
    const tool_idx: usize = blk: {
        for (tr.items.items, 0..) |item, i| {
            if (item == .tool) break :blk i;
        }
        return error.TestUnexpectedResult;
    };
    const tool = tr.items.items[tool_idx].tool;
    try testing.expect(view_tool.expandable(tool));
    tr.toggleItem(tool_idx);

    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const find = struct {
        fn find(fixture: *Fixture, scratch: std.mem.Allocator, needle: []const u8) !?struct { row: u16, col: u16 } {
            for (0..fixture.win.height) |line| {
                const text = try fixture.row(@intCast(line), scratch);
                const at = std.mem.find(u8, text, needle) orelse continue;
                return .{ .row = @intCast(line), .col = @intCast(try std.unicode.utf8CountCodepoints(text[0..at])) };
            }
            return null;
        }
    }.find;

    try tui.draw(screen.win);
    try testing.expectEqual(@as(usize, 0), tool.call_source.len);
    try testing.expectEqual(@as(usize, 0), tool.source.len);
    try testing.expect(view_tool.expandable(tool));
    const inspect_chip = (try find(&screen, arena, "[Inspect]")).?;
    const apply_chip = (try find(&screen, arena, "[Apply]")).?;
    try testing.expect(apply_chip.row > inspect_chip.row);

    const before_inspect = harness.sent.count(.action_run);
    for ([_]vaxis.Mouse.Type{ .press, .release }) |kind| {
        _ = try tui.handle(.{ .mouse = .{
            .col = @intCast(inspect_chip.col + 1),
            .row = @intCast(inspect_chip.row),
            .button = .left,
            .mods = .{},
            .type = kind,
        } });
    }
    try testing.expectEqual(before_inspect + 1, harness.sent.count(.action_run));
    try testing.expectEqualStrings("call.inspect", lastMethod(&harness).action_run.name);

    const before_apply = harness.sent.count(.action_run);
    for ([_]vaxis.Mouse.Type{ .press, .release }) |kind| {
        _ = try tui.handle(.{ .mouse = .{
            .col = @intCast(apply_chip.col + 1),
            .row = @intCast(apply_chip.row),
            .button = .left,
            .mods = .{},
            .type = kind,
        } });
    }
    try testing.expectEqual(before_apply + 1, harness.sent.count(.action_run));
    const req = lastMethod(&harness).action_run;
    try testing.expectEqualStrings("result.apply", req.name);
    try testing.expectEqualStrings("{\"n\":7}", req.args.text);
}

test "onSyntaxReady re-highlights open surface panes after grammars load" {
    var harness: Harness = undefined;
    try harness.init(testing.io);
    defer harness.deinit();
    const tui = harness.tui;
    tui.width = 120;
    tui.height = 40;

    const parts = try content.dupeBody(testing.allocator, &.{.{
        .title = .{ .text = "demo.zig" },
        .file = .{ .path = "/r/demo.zig", .start = 1 },
        .bundle = .{ .entries = &.{.{ .mime = content.mime_plain, .value = .{ .text = "const x = 1;\n" } }} },
    }});
    errdefer content.deinitBody(testing.allocator, parts);
    try harness.apply(.{ .surface_updated = .{
        .id = try testing.allocator.dupe(u8, "walkthrough"),
        .agent = try testing.allocator.dupe(u8, "s1"),
        .title = try testing.allocator.dupe(u8, "demo.zig"),
        .parts = parts,
        .version = 1,
        .updated_ms = 1000,
        .open = true,
    } });
    const surf_pane = tui.workspace.firstPaneOnSurface("walkthrough") orelse return error.TestUnexpectedResult;
    try testing.expectEqual(@as(usize, 0), surf_pane.feed.transcript.items.items[0].display.tokens.len);

    var loaded: syntax.Languages = try .init(testing.allocator, testing.io, &.{helpers.grammars_dir});
    defer loaded.deinit();
    tui.workspace.setLanguages(&loaded);
    defer tui.workspace.setLanguages(&tui.languages);
    tui.onSyntaxReady();
    try testing.expect(surf_pane.feed.transcript.items.items[0].display.tokens.len > 0);
}

test "tui.pick_surface opens surface picker and switches surface pane in place" {
    var harness: Harness = undefined;
    try harness.init(testing.io);
    defer harness.deinit();
    const tui = harness.tui;
    tui.width = 160;
    tui.height = 40;

    try testing.expectEqualStrings("ctrl+s>shift+s", tui.keyForAction("tui.pick_surface").?);
    try testing.expectEqual(KeyResult.passed, try tui.runUiAction("pick_surface", ""));

    const makeSurface = struct {
        fn build(id: []const u8, title: []const u8, text: []const u8, version: u64, updated_ms: i64) !protocol.Surface {
            const parts = try content.dupeBody(testing.allocator, &.{.{
                .bundle = .{ .entries = &.{.{ .mime = content.mime_plain, .value = .{ .text = text } }} },
            }});
            errdefer content.deinitBody(testing.allocator, parts);
            return .{
                .id = try testing.allocator.dupe(u8, id),
                .agent = try testing.allocator.dupe(u8, "s1"),
                .title = try testing.allocator.dupe(u8, title),
                .parts = parts,
                .version = version,
                .updated_ms = updated_ms,
                .open = true,
            };
        }
    }.build;

    try harness.apply(.{ .surface_updated = try makeSurface("walkthrough", "Loop.zig", "step 1", 1, 1000) });
    try harness.apply(.{ .surface_updated = try makeSurface("diff-demo", "Diff", "patch", 1, 2000) });
    try testing.expectEqual(@as(usize, 2), tui.workspace.panes.items.len);
    const surf_pane = tui.workspace.currentTabSurfacePane() orelse return error.TestUnexpectedResult;
    try testing.expectEqualStrings("diff-demo", surf_pane.feed.surface.?);

    try testing.expect(try tui.handle(ctrl('s')));
    try testing.expectEqual(@as(u8, 1), tui.keymap.pending_keys_len);
    for ([_]vaxis.Key{
        .{ .codepoint = vaxis.Key.left_shift, .mods = .{ .shift = true } },
        .{ .codepoint = vaxis.Key.right_shift, .mods = .{ .shift = true } },
        .{ .codepoint = vaxis.Key.caps_lock, .mods = .{ .caps_lock = true } },
        .{ .codepoint = vaxis.Key.iso_level_3_shift },
    }) |mod_key| {
        try testing.expect(try tui.handle(.{ .key_press = mod_key }));
        try testing.expectEqual(@as(u8, 1), tui.keymap.pending_keys_len);
    }
    try testing.expect(try tui.handle(.{
        .key_press = .{ .codepoint = 's', .shifted_codepoint = 'S', .text = "S", .mods = .{ .shift = true } },
    }));
    try testing.expectEqualStrings("", tui.pane.editor.slice());
    try testing.expectEqual(dialog_view.Source.action_param, tui.dialogs.focused().?.source);
    const surf_opts = tui.action_flow.?.current_options;
    try testing.expectEqual(@as(usize, 2), surf_opts.len);
    try testing.expectEqualStrings("\"diff-demo\"", surf_opts[0].value.text);
    try testing.expectEqualStrings("\"walkthrough\"", surf_opts[1].value.text);

    try harness.key(vaxis.Key.down);
    try harness.key(vaxis.Key.enter);
    try testing.expectEqual(@as(usize, 2), tui.workspace.panes.items.len);
    try testing.expectEqual(surf_pane, tui.pane);
    try testing.expectEqualStrings("walkthrough", surf_pane.feed.surface.?);

    try testing.expectEqual(KeyResult.handled, try tui.runUiAction("pick_surface", "{\"id\":\"diff-demo\"}"));
    try testing.expectEqual(@as(usize, 2), tui.workspace.panes.items.len);
    try testing.expectEqualStrings("diff-demo", surf_pane.feed.surface.?);

    try testing.expectEqual(
        KeyResult.handled,
        try tui.runUiAction("pick_surface", "{\"id\":\"walkthrough\",\"split\":\"vertical\"}"),
    );
    try testing.expectEqual(@as(usize, 3), tui.workspace.panes.items.len);
    try testing.expectEqualStrings("walkthrough", tui.pane.feed.surface.?);

    try readTerminal(tui, &.{"\x1b[115;5u\x1b[57441;2u\x1b[115:83;2u"});
    try testing.expectEqual(dialog_view.Source.action_param, tui.dialogs.focused().?.source);
    try testing.expectEqualStrings("", tui.pane.editor.slice());
}

test "remove_surface asks about the focused surface and then removes it" {
    var harness: Harness = undefined;
    try harness.init(testing.io);
    defer harness.deinit();
    const tui = harness.tui;
    try harness.setSession("s1", "/tmp");
    try testing.expectEqual(KeyResult.passed, try tui.runUiAction("remove_surface", ""));

    try harness.apply(.{ .surface_updated = try testSurface("dash", "Dashboard") });
    try harness.apply(.{ .surface_updated = try testSurface("log", "Log") });
    try tui.showSurface("dash", null);
    const before = harness.sent.requests.items.len;

    try testing.expectEqual(KeyResult.handled, try tui.runUiAction("remove_surface", ""));
    try testing.expectEqualStrings("Remove Dashboard?", tui.action_flow.?.params[0].label);
    try harness.key(vaxis.Key.escape);
    try testing.expectEqual(before, harness.sent.requests.items.len);

    try testing.expectEqual(KeyResult.handled, try tui.runUiAction("remove_surface", ""));
    try harness.key(vaxis.Key.enter);
    try testing.expectEqual(before + 1, harness.sent.requests.items.len);
    try testing.expectEqualStrings("dash", harness.sent.requests.items[before].method.surface_remove);
}

test "remove_surface lists the surfaces when the focused pane shows an agent" {
    var harness: Harness = undefined;
    try harness.init(testing.io);
    defer harness.deinit();
    const tui = harness.tui;
    try harness.setSession("s1", "/tmp");
    try harness.apply(.{ .surface_updated = try testSurface("dash", "Dashboard") });
    try harness.apply(.{ .surface_updated = try testSurface("log", "Log") });
    try testing.expect(tui.pane.feed.surface == null);
    const before = harness.sent.requests.items.len;

    try testing.expectEqual(KeyResult.handled, try tui.runUiAction("remove_surface", ""));
    try testing.expectEqual(2, tui.action_flow.?.current_options.len);
    try harness.key(vaxis.Key.down);
    try harness.key(vaxis.Key.enter);
    try testing.expectEqualStrings("dash", harness.sent.requests.items[before].method.surface_remove);
}

test "a surface's pane bar has buttons to switch and remove the surface" {
    var harness: Harness = undefined;
    try harness.init(testing.io);
    defer harness.deinit();
    const tui = harness.tui;
    try harness.setSession("s1", "/tmp");
    tui.width = 120;
    tui.height = 24;
    var screen: Fixture = undefined;
    try screen.init(24, 120);
    defer screen.deinit();

    try harness.apply(.{ .surface_updated = try testSurface("dash", "Dashboard") });
    try tui.draw(screen.win);
    try testing.expect(paneButton(tui, .switch_surface) == null);
    try testing.expect(paneButton(tui, .remove_surface) != null);

    try harness.apply(.{ .surface_updated = try testSurface("log", "Log") });
    try tui.draw(screen.win);
    try clickButton(tui, paneButton(tui, .switch_surface).?);
    try testing.expectEqualStrings("Switch surface", tui.action_flow.?.params[0].label);
    try harness.key(vaxis.Key.escape);

    try tui.draw(screen.win);
    try clickButton(tui, paneButton(tui, .remove_surface).?);
    try testing.expectEqualStrings("Remove Log?", tui.action_flow.?.params[0].label);

    try harness.apply(.{ .surface_removed = try testing.allocator.dupe(u8, "log") });
    try testing.expect(tui.action_flow == null);
    try testing.expect(tui.dialogs.focused() == null);
}

test "a click on a removed surface's switch button opens no picker" {
    var harness: Harness = undefined;
    try harness.init(testing.io);
    defer harness.deinit();
    const tui = harness.tui;
    try harness.setSession("s1", "/tmp");
    tui.width = 120;
    tui.height = 24;
    var screen: Fixture = undefined;
    try screen.init(24, 120);
    defer screen.deinit();
    try harness.apply(.{ .surface_updated = try testSurface("dash", "Dashboard") });
    try harness.apply(.{ .surface_updated = try testSurface("log", "Log") });
    try tui.draw(screen.win);
    const button = paneButton(tui, .switch_surface).?;
    try tui.closePane(tui.workspace.panes.items[0]);

    try harness.apply(.{ .surface_removed = try testing.allocator.dupe(u8, "dash") });
    try harness.apply(.{ .surface_removed = try testing.allocator.dupe(u8, "log") });
    tui.screen.pane_buttons = &.{.{
        .pane_index = 0,
        .action = .switch_surface,
        .row = button.row,
        .col = button.col,
        .width = button.width,
    }};
    defer tui.screen.pane_buttons = &.{};
    _ = try tui.handle(.{ .mouse = .{
        .col = @intCast(button.col),
        .row = @intCast(button.row),
        .button = .left,
        .type = .press,
        .mods = .{},
    } });
    try testing.expect(tui.action_flow == null);
}

test "a surface's pane-bar buttons stay inside the pane and apart at every width" {
    var harness: Harness = undefined;
    try harness.init(testing.io);
    defer harness.deinit();
    const tui = harness.tui;
    try harness.setSession("s1", "/tmp");
    try harness.apply(.{ .surface_updated = try testSurface("dash", "Dashboard") });
    try harness.apply(.{ .surface_updated = try testSurface("log", "Log") });

    var width: u16 = 12;
    while (width <= 80) : (width += 4) {
        var screen: Fixture = undefined;
        try screen.init(24, width);
        defer screen.deinit();
        tui.width = width;
        tui.height = 24;
        try tui.draw(screen.win);
        const buttons = tui.screen.pane_buttons;
        for (buttons, 0..) |a, i| {
            try testing.expect(a.col + a.width <= width);
            for (buttons[i + 1 ..]) |b| {
                if (a.row != b.row) continue;
                try testing.expect(a.col + a.width <= b.col or b.col + b.width <= a.col);
            }
        }
        tui.screen.pane_buttons = &.{};
    }
}

fn testSurface(id: []const u8, title: []const u8) !protocol.Surface {
    const parts = try content.dupeBody(testing.allocator, &.{.{
        .bundle = .{ .entries = &.{.{ .mime = content.mime_plain, .value = .{ .text = "body" } }} },
    }});
    return .{
        .id = try testing.allocator.dupe(u8, id),
        .agent = try testing.allocator.dupe(u8, "s1"),
        .title = try testing.allocator.dupe(u8, title),
        .parts = parts,
        .version = 1,
        .updated_ms = 1000,
        .open = true,
    };
}

fn paneButton(tui: *const Tui, action: Screen.PaneAction) ?Screen.PaneButton {
    for (tui.screen.pane_buttons) |button| if (button.action == action) return button;
    return null;
}

/// Moves the mouse over `button`, clicks it and checks that the click requests a frame.
fn clickButton(tui: *Tui, button: Screen.PaneButton) !void {
    var mouse: vaxis.Mouse = .{
        .col = @intCast(button.col),
        .row = @intCast(button.row),
        .button = .none,
        .type = .motion,
        .mods = .{},
    };
    try testing.expect(try tui.handle(.{ .mouse = mouse }));
    tui.dirty = false;
    mouse.button = .left;
    mouse.type = .press;
    try testing.expect(try tui.handle(.{ .mouse = mouse }));
    try testing.expect(tui.dirty);
}

test "surface panes do not show background jobs strip" {
    var harness: Harness = undefined;
    try harness.init(testing.io);
    defer harness.deinit();
    const tui = harness.tui;
    tui.width = 160;
    tui.height = 40;
    try harness.setSession("s1", "/tmp");

    const parts = try content.dupeBody(testing.allocator, &.{.{
        .bundle = .{ .entries = &.{.{ .mime = content.mime_plain, .value = .{ .text = "step 1" } }} },
    }});
    try harness.apply(.{ .surface_updated = .{
        .id = try testing.allocator.dupe(u8, "walkthrough"),
        .agent = try testing.allocator.dupe(u8, "s1"),
        .title = try testing.allocator.dupe(u8, "Loop.zig"),
        .parts = parts,
        .version = 1,
        .updated_ms = 1000,
        .open = true,
    } });
    const surf_pane = tui.workspace.currentTabSurfacePane() orelse return error.TestUnexpectedResult;
    const transcript_pane = tui.pane;
    try testing.expect(transcript_pane != surf_pane);

    const now_ms = std.Io.Clock.real.now(testing.io).toMilliseconds();
    try harness.apply(.{ .job_started = try makeJob(testing.allocator, "s1/1", "c1", "lua", "watcher", now_ms - 500) });
    try tui.showChrome();

    try testing.expectEqual(@as(usize, 1), transcript_pane.view.job_rows.len);
    try testing.expectEqual(@as(usize, 0), surf_pane.view.job_rows.len);

    try testing.expectEqual(KeyResult.handled, try tui.runUiAction("enter_mode", "{\"name\":\"jobs\"}"));
    try testing.expect(tui.hasActiveMode("jobs"));

    try tui.focusPane(surf_pane);
    try testing.expect(!tui.hasActiveMode("jobs"));
    const items_before = surf_pane.feed.transcript.items.items.len;
    try testing.expectEqual(KeyResult.handled, try tui.runUiAction("enter_mode", "{\"name\":\"jobs\"}"));
    try testing.expect(!tui.hasActiveMode("jobs"));
    try testing.expectEqual(items_before, surf_pane.feed.transcript.items.items.len);
}

test "surface_removed drops surface, closes panes across tabs, and falls back to root on last pane" {
    var harness: Harness = undefined;
    try harness.init(testing.io);
    defer harness.deinit();
    const tui = harness.tui;
    tui.width = 160;
    tui.height = 40;
    try harness.setSession("s1", "/tmp");

    const makeSurface = struct {
        fn call(id: []const u8, title: []const u8) !protocol.Surface {
            const parts = try content.dupeBody(testing.allocator, &.{.{
                .bundle = .{ .entries = &.{.{ .mime = content.mime_plain, .value = .{ .text = "body" } }} },
            }});
            return .{
                .id = try testing.allocator.dupe(u8, id),
                .agent = try testing.allocator.dupe(u8, "s1"),
                .title = try testing.allocator.dupe(u8, title),
                .parts = parts,
                .version = 1,
                .updated_ms = 1000,
                .open = true,
            };
        }
    }.call;

    try harness.apply(.{ .surface_updated = try makeSurface("dash", "Dashboard") });
    try testing.expectEqual(@as(usize, 1), tui.surfaces.items.len);
    try testing.expectEqual(@as(usize, 2), tui.workspace.panes.items.len);

    try harness.apply(.{ .surface_removed = try testing.allocator.dupe(u8, "dash") });
    try testing.expectEqual(@as(usize, 0), tui.surfaces.items.len);
    try testing.expectEqual(@as(usize, 1), tui.workspace.panes.items.len);
    try testing.expect(tui.pane.feed.surface == null);

    try harness.apply(.{ .surface_updated = try makeSurface("solo", "Solo") });
    const solo_pane = tui.workspace.firstPaneOnSurface("solo") orelse return error.TestUnexpectedResult;
    const root_pane = tui.pane;
    try tui.closePane(root_pane);
    try testing.expectEqual(@as(usize, 1), tui.workspace.panes.items.len);
    try testing.expectEqual(solo_pane, tui.pane);
    try testing.expectEqualStrings("solo", tui.pane.feed.surface.?);

    const before_sent = harness.sent.requests.items.len;
    try harness.apply(.{ .surface_removed = try testing.allocator.dupe(u8, "solo") });
    try testing.expectEqual(@as(usize, 0), tui.surfaces.items.len);
    try testing.expectEqual(@as(usize, 1), tui.workspace.panes.items.len);
    try testing.expect(tui.pane.feed.surface == null);
    for (harness.sent.requests.items[before_sent..]) |req| {
        try testing.expect(req.method != .unsubscribe);
    }
}

test "TUI reports surface_view sizes on open, resize, close, and messages_dropped" {
    var harness: Harness = undefined;
    try harness.init(testing.io);
    defer harness.deinit();
    const tui = harness.tui;
    tui.width = 120;
    tui.height = 40;
    try harness.setSession("s1", "/tmp");

    var vx_screen = try vaxis.Screen.init(testing.allocator, .{
        .rows = 40,
        .cols = 120,
        .x_pixel = 1200,
        .y_pixel = 800,
    });
    defer vx_screen.deinit(testing.allocator);
    tui.vx.screen = vx_screen;
    defer tui.vx.screen = .{};

    const parts = try content.dupeBody(testing.allocator, &.{.{
        .bundle = .{ .entries = &.{.{ .mime = content.mime_plain, .value = .{ .text = "nvim grid" } }} },
    }});
    try harness.apply(.{ .surface_updated = .{
        .id = try testing.allocator.dupe(u8, "nvim"),
        .agent = try testing.allocator.dupe(u8, "s1"),
        .title = try testing.allocator.dupe(u8, "Neovim"),
        .parts = parts,
        .version = 1,
        .open = true,
    } });

    const before_render = harness.sent.count(.surface_view);
    try tui.render(tui.vx.window());
    try testing.expectEqual(before_render + 1, harness.sent.count(.surface_view));
    const first = harness.sent.requests.items[harness.sent.requests.items.len - 1].method.surface_view;
    try testing.expectEqualStrings("nvim", first.surface);
    try testing.expectEqual(@as(usize, 1), first.views.len);
    const first_cols = first.views[0].cols.?;
    const first_rows = first.views[0].rows.?;
    try testing.expect(first_cols > 0 and first_rows > 0);
    try testing.expectEqual(@as(?u32, first_cols * 10), first.views[0].width);
    try testing.expectEqual(@as(?u32, first_rows * 20), first.views[0].height);

    try tui.render(tui.vx.window());
    try testing.expectEqual(before_render + 1, harness.sent.count(.surface_view));

    vx_screen.deinit(testing.allocator);
    vx_screen = try vaxis.Screen.init(testing.allocator, .{
        .rows = 50,
        .cols = 160,
        .x_pixel = 0,
        .y_pixel = 0,
    });
    tui.vx.screen = vx_screen;
    tui.width = 160;
    tui.height = 50;
    try tui.render(tui.vx.window());
    try testing.expectEqual(before_render + 2, harness.sent.count(.surface_view));
    const resized = harness.sent.requests.items[harness.sent.requests.items.len - 1].method.surface_view;
    try testing.expect(resized.views[0].cols.? > first_cols);
    try testing.expect(resized.views[0].rows.? > first_rows);
    try testing.expectEqual(@as(?u32, null), resized.views[0].width);
    try testing.expectEqual(@as(?u32, null), resized.views[0].height);

    try harness.apply(.messages_dropped);
    try tui.render(tui.vx.window());
    try testing.expectEqual(before_render + 3, harness.sent.count(.surface_view));

    const surf_pane = tui.workspace.firstPaneOnSurface("nvim").?;
    try tui.focusPane(surf_pane);
    try testing.expectEqual(KeyResult.handled, try tui.runUiAction("close_pane", ""));
    try tui.render(tui.vx.window());
    try testing.expectEqual(before_render + 4, harness.sent.count(.surface_view));
    const closed = harness.sent.requests.items[harness.sent.requests.items.len - 1].method.surface_view;
    try testing.expectEqualStrings("nvim", closed.surface);
    try testing.expectEqual(@as(usize, 0), closed.views.len);
}

/// Sends a mouse event, then draws the next frame.
fn mouseAndDraw(
    tui: *Tui,
    screen: *Fixture,
    col: i16,
    row: i16,
    button: vaxis.Mouse.Button,
    kind: vaxis.Mouse.Type,
) !void {
    try testing.expect(try tui.handle(.{
        .mouse = .{ .col = col, .row = row, .button = button, .type = kind, .mods = .{} },
    }));
    try tui.draw(screen.win);
}

test "dragging a vertical split divider resizes panes, sets cursor shape, and double-click equalizes" {
    var harness: Harness = undefined;
    try harness.init(testing.io);
    defer harness.deinit();
    const tui = harness.tui;
    var screen: Fixture = undefined;
    try screen.init(30, 101);
    defer screen.deinit();
    tui.width = 101;
    tui.height = 30;
    try harness.setSession("s1", "/tmp");
    try tui.openPane("s1/1", .vertical);

    const before = try tui.placement(testing.allocator);
    defer testing.allocator.free(before);
    try testing.expectEqual(@as(u16, 50), before[0].rect.width);
    try testing.expectEqual(@as(u16, 50), before[1].rect.width);

    try tui.draw(screen.win);
    try mouseAndDraw(tui, &screen, 50, 5, .none, .motion);
    try testing.expectEqual(vaxis.Mouse.Shape.@"ew-resize", tui.mouse_shape);

    try mouseAndDraw(tui, &screen, 50, 5, .left, .press);
    try mouseAndDraw(tui, &screen, 70, 5, .left, .drag);
    try testing.expectEqual(vaxis.Mouse.Shape.@"ew-resize", tui.mouse_shape);
    try mouseAndDraw(tui, &screen, 98, 5, .left, .drag);
    try testing.expectEqual(vaxis.Mouse.Shape.@"ew-resize", tui.mouse_shape);
    try testing.expectEqual(layout.min_pane.width, (try rectOf(tui, tui.pane)).width);
    try mouseAndDraw(tui, &screen, 70, 5, .left, .drag);
    try mouseAndDraw(tui, &screen, 70, 5, .left, .release);

    const after = try tui.placement(testing.allocator);
    defer testing.allocator.free(after);
    try testing.expectEqual(@as(u16, 70), after[0].rect.width);
    try testing.expectEqual(@as(u16, 30), after[1].rect.width);

    try mouseAndDraw(tui, &screen, 70, 5, .left, .press);
    try mouseAndDraw(tui, &screen, 70, 5, .left, .release);
    try mouseAndDraw(tui, &screen, 70, 5, .left, .press);
    const reset = try tui.placement(testing.allocator);
    defer testing.allocator.free(reset);
    try testing.expectEqual(@as(u16, 50), reset[0].rect.width);
    try testing.expectEqual(@as(u16, 50), reset[1].rect.width);
}

test "dragging a horizontal split bar resizes panes while a plain click focuses the pane" {
    var harness: Harness = undefined;
    try harness.init(testing.io);
    defer harness.deinit();
    const tui = harness.tui;
    var screen: Fixture = undefined;
    try screen.init(30, 80);
    defer screen.deinit();
    tui.width = 80;
    tui.height = 30;
    try harness.setSession("s1", "/tmp");
    const top = tui.pane;
    try tui.openPane("s1/1", .horizontal);
    const bottom = tui.pane;
    try tui.focusPane(top);

    const before = try tui.placement(testing.allocator);
    defer testing.allocator.free(before);
    const boundary = before[1].rect.y;
    const row_i16: i16 = @intCast(boundary);
    try testing.expectEqual(before[0].rect.height, boundary);

    try tui.draw(screen.win);
    try mouseAndDraw(tui, &screen, 10, row_i16, .none, .motion);
    try testing.expectEqual(vaxis.Mouse.Shape.@"ns-resize", tui.mouse_shape);

    try mouseAndDraw(tui, &screen, 10, row_i16, .left, .press);
    try mouseAndDraw(tui, &screen, 10, row_i16, .left, .release);
    try testing.expectEqual(bottom, tui.pane);

    tui.split_press = null;
    try mouseAndDraw(tui, &screen, 10, row_i16, .left, .press);
    try mouseAndDraw(tui, &screen, 10, row_i16 + 4, .left, .drag);
    try mouseAndDraw(tui, &screen, 10, row_i16 + 4, .left, .release);

    const after = try tui.placement(testing.allocator);
    defer testing.allocator.free(after);
    try testing.expectEqual(boundary + 4, after[0].rect.height);
    try testing.expectEqual(before[1].rect.height - 4, after[1].rect.height);
}

test "a split separator is highlighted only under the mouse, and pane buttons on a split edge get clicks" {
    var harness: Harness = undefined;
    try harness.init(testing.io);
    defer harness.deinit();
    const tui = harness.tui;
    var screen: Fixture = undefined;
    try screen.init(30, 101);
    defer screen.deinit();
    tui.width = 101;
    tui.height = 30;
    try harness.setSession("s1", "/tmp");
    try tui.openPane("s1/1", .vertical);
    try tui.openPane("s1/2", .horizontal);
    try tui.draw(screen.win);
    const splits = try tui.currentTab().layout.splits(testing.allocator);
    defer testing.allocator.free(splits);
    const close = for (tui.screen.pane_buttons) |button| {
        if (button.pane_index == 2 and button.action == .close) break button;
    } else return error.TestUnexpectedResult;

    try mouseAndDraw(tui, &screen, 50, 5, .none, .motion);
    try testing.expect(splits[0].hovered);
    try mouseAndDraw(tui, &screen, @intCast(close.col), @intCast(close.row), .none, .motion);
    try testing.expect(!splits[0].hovered);
    try testing.expectEqual(vaxis.Mouse.Shape.pointer, tui.mouse_shape);

    try mouseAndDraw(tui, &screen, 50, 5, .left, .press);
    try mouseAndDraw(tui, &screen, 40, 5, .left, .drag);
    try mouseAndDraw(tui, &screen, 40, 29, .left, .release);
    try mouseAndDraw(tui, &screen, 20, 5, .left, .drag);
    try testing.expectEqual(40, (try rectOf(tui, tui.workspace.panes.items[0])).width);

    try mouseAndDraw(tui, &screen, @intCast(close.col), @intCast(close.row), .left, .press);
    try testing.expectEqual(2, tui.currentTab().layout.count());
}

test "a separator drag ends outside the window, and a zoom leaves no separator to press" {
    var harness: Harness = undefined;
    try harness.init(testing.io);
    defer harness.deinit();
    const tui = harness.tui;
    var screen: Fixture = undefined;
    try screen.init(30, 101);
    defer screen.deinit();
    tui.width = 101;
    tui.height = 30;
    try harness.setSession("s1", "/tmp");
    try tui.openPane("s1/1", .vertical);
    try tui.draw(screen.win);
    const splits = try tui.currentTab().layout.splits(testing.allocator);
    defer testing.allocator.free(splits);

    try mouseAndDraw(tui, &screen, 50, 5, .left, .press);
    try mouseAndDraw(tui, &screen, 40, 5, .left, .drag);
    try mouseAndDraw(tui, &screen, -1, 5, .left, .release);
    try testing.expectEqual(.none, splits[0].drag);
    try testing.expectEqual(vaxis.Mouse.Shape.default, tui.mouse_shape);

    try testing.expect(try tui.handle(ctrl('s')));
    try harness.key('z');
    try testing.expect(tui.currentTab().zoomed);
    try mouseAndDraw(tui, &screen, 40, 5, .left, .press);
    try testing.expectEqual(.none, splits[0].drag);
}

test "scaled_text expands tab bar and split pane headers to 2 rows with row-1 hit-testing" {
    var harness: Harness = undefined;
    try splitHarness(testing.io, &harness);
    defer harness.deinit();
    const tui = harness.tui;
    const root = tui.pane;

    tui.screen.scaled_text = true;
    try tui.openPane("s/1", .tab);
    try tui.openPane("s/2", .vertical);

    var screen: Fixture = undefined;
    try screen.init(24, 80);
    defer screen.deinit();
    try tui.draw(screen.win);

    try testing.expectEqual(@as(u16, 2), tui.screen.tab_layout.rows);
    const placed = try tui.placement(testing.allocator);
    defer testing.allocator.free(placed);
    try testing.expectEqual(@as(u16, 2), placed[0].rect.y);

    const bar_button = tui.screen.pane_buttons[0];
    try testing.expectEqual(@as(u16, 2), bar_button.rows);
    try testing.expect(tui.screen.paneButtonAt(bar_button.row + 1, bar_button.col) != null);

    const r0 = tui.screen.tab_layout.rects[0];
    try click(tui, 1, @intCast(r0.col + 2));
    try testing.expectEqual(@as(u16, 0), tui.workspace.tab);
    try testing.expectEqual(root, tui.pane);
}

test "clicking and hovering queued prompt hints runs recall and send_now" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var harness: Harness = undefined;
    try harness.init(testing.io);
    defer harness.deinit();
    var screen: Fixture = undefined;
    try screen.init(20, 60);
    defer screen.deinit();
    harness.tui.width = 60;
    harness.tui.height = 20;

    try harness.apply(.{ .user_message = .{ .queue_ref = 1, .queued = true, .text = try dupe("follow-up") } });
    try harness.allow(&.{ "recall", "send_now" });
    try harness.tui.draw(screen.win);

    var hint_row: u16 = 0;
    var recall_col: ?usize = null;
    var send_col: ?usize = null;
    for (0..20) |row| {
        const text = try screen.row(@intCast(row), arena);
        if (std.mem.find(u8, text, "recall")) |col| {
            hint_row = @intCast(row);
            recall_col = col;
            send_col = std.mem.find(u8, text, "send_now");
            break;
        }
    }
    try testing.expect(recall_col != null);
    try testing.expect(send_col != null);

    try mouseAndDraw(harness.tui, &screen, @intCast(send_col.?), @intCast(hint_row), .none, .motion);
    try testing.expectEqual(@as(?usize, 1), harness.tui.pane.view.queued_hint_hover);
    try testing.expectEqual(vaxis.Mouse.Shape.pointer, harness.tui.mouse_shape);

    try click(harness.tui, @intCast(hint_row), @intCast(send_col.?));
    try click(harness.tui, @intCast(hint_row), @intCast(recall_col.?));
    try testing.expectEqualDeep(
        @as([]const []const u8, &.{ "send_now", "recall" }),
        try harness.ran(arena),
    );
}

test {
    _ = Screen;
    _ = Keymap;
    _ = Workspace;
}

/// Lists a converter for each of `languages`.
fn listConverters(harness: *Harness, languages: []const []const u8) !void {
    const gpa = testing.allocator;
    const options = try gpa.alloc(actions.ParamOption, languages.len);
    for (languages, options) |language, *option| option.* = .{ .label = try dupe(language) };
    const params = try gpa.alloc(actions.Param, 1);
    params[0] = .{ .name = try dupe("lang"), .options = options };
    const list = try gpa.alloc(protocol.Available, 1);
    list[0] = .{ .name = try dupe("convert"), .label = try dupe("Convert"), .params = params };
    try harness.apply(.{ .actions = list });
}

/// Answers the latest `convert` request with `result`, or with an error.
fn answerConvert(harness: *Harness, result: ?[]const u8) !void {
    const sent = harness.sent.requests.items[harness.sent.requests.items.len - 1];
    try testing.expectEqualStrings("convert", sent.method.action_run.name);
    try harness.apply(.{ .response = .{ .id = sent.id, .outcome = if (result) |json|
        .{ .result = .{ .action_run = .{ .text = try dupe(json) } } }
    else
        .{ .err = .{ .code = .busy } } } });
}

fn expectShown(harness: *Harness, text: []const u8, shown: bool) !void {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    var found = false;
    for (try drawnRows(harness, arena_state.allocator())) |row| {
        if (std.mem.find(u8, row, text) != null) found = true;
    }
    try testing.expectEqual(shown, found);
}

fn drawnRows(harness: *Harness, arena: std.mem.Allocator) ![]const []const u8 {
    var fixture: Fixture = undefined;
    try fixture.init(24, 80);
    defer fixture.deinit();
    try harness.tui.draw(fixture.win);
    defer harness.tui.screen.dropFrame();
    const rows = try arena.alloc([]const u8, 24);
    for (rows, 0..) |*row, index| row.* = try fixture.row(@intCast(index), arena);
    return rows;
}

test "a closed code block shows the form that its converter returns" {
    var harness: Harness = undefined;
    try harness.init(testing.io);
    defer harness.deinit();
    harness.tui.palette.bg = .{ 0, 0, 0 };
    try listConverters(&harness, &.{"dot"});
    harness.tui.pane.feed.transcript.setRunning(true);
    try harness.apply(.{ .text_delta = try dupe("```dot\na -> b\n") });
    try expectShown(&harness, "a -> b", true);
    try testing.expectEqual(0, harness.sent.count(.action_run));

    try harness.apply(.{ .text_delta = try dupe("```\n") });
    try expectShown(&harness, "a -> b", true);
    try testing.expectEqual(1, harness.sent.count(.action_run));
    const request = lastMethod(&harness).action_run;
    try testing.expectEqualStrings(
        "{\"lang\":\"dot\",\"data\":\"a -> b\",\"options\":{\"theme_mode\":\"dark\",\"roles\":{}}}",
        request.args.text,
    );
    try answerConvert(&harness, "{\"mime\":\"text/plain\",\"data\":\"[a]-[b]\"}");
    try expectShown(&harness, "[a]-[b]", true);
    try expectShown(&harness, "a -> b", false);
    try testing.expectEqual(1, harness.sent.count(.action_run));
}

test "a code block keeps its converted form while the form for new colors is requested" {
    var harness: Harness = undefined;
    try harness.init(testing.io);
    defer harness.deinit();
    harness.tui.palette.bg = .{ 0, 0, 0 };
    try listConverters(&harness, &.{"dot"});
    try harness.apply(.{ .text_delta = try dupe("```dot\na -> b\n```\n") });
    try expectShown(&harness, "a -> b", true);
    try answerConvert(&harness, "{\"mime\":\"text/plain\",\"data\":\"dark form\"}");

    try testing.expect(try harness.tui.handle(.{ .color_report = .{ .kind = .bg, .value = .{ 255, 255, 255 } } }));
    try expectShown(&harness, "dark form", true);
    try testing.expect(std.mem.find(u8, lastMethod(&harness).action_run.args.text, "\"light\"") != null);
    try answerConvert(&harness, "{\"mime\":\"text/plain\",\"data\":\"light form\"}");
    try expectShown(&harness, "light form", true);
    try testing.expectEqual(2, harness.sent.count(.action_run));
}

test "a conversion request has the color of each role and is sent again when a color changes" {
    var harness: Harness = undefined;
    try harness.init(testing.io);
    defer harness.deinit();
    harness.tui.palette = .{ .fg = .{ 200, 200, 200 }, .bg = .{ 0, 0, 0 } };
    for ([_]u8{ 1, 2, 3, 4, 8 }) |index| harness.tui.palette.ansi[index] = .{ index, 0, 255 };
    harness.tui.screen.look.theme.roles.set(.added, .{ .fg = .{ .index = 7 } });
    harness.tui.screen.look.theme.roles.set(.hint, .{
        .fg = .{ .index = 7 },
        .bg = .{ .rgb = .{ 1, 2, 3 } },
        .reverse = true,
    });
    try listConverters(&harness, &.{"dot"});
    try harness.apply(.{ .text_delta = try dupe("```dot\na -> b\n```\n") });
    try expectShown(&harness, "a -> b", true);
    try testing.expectEqualStrings(
        "{\"lang\":\"dot\",\"data\":\"a -> b\",\"options\":{\"theme_mode\":\"dark\",\"roles\":{" ++
            "\"normal\":\"#c8c8c8\",\"muted\":\"#646464\",\"accent\":\"#0400ff\",\"removed\":\"#0100ff\"," ++
            "\"warning\":\"#0300ff\",\"error\":\"#0100ff\",\"hint\":\"#010203\"}}}",
        lastMethod(&harness).action_run.args.text,
    );
    try answerConvert(&harness, "null");

    const report: vaxis.Color.Report = .{ .kind = .{ .index = 4 }, .value = .{ 9, 9, 9 } };
    try testing.expect(try harness.tui.handle(.{ .color_report = report }));
    try expectShown(&harness, "a -> b", true);
    try testing.expectEqual(2, harness.sent.count(.action_run));
    try testing.expect(std.mem.find(u8, lastMethod(&harness).action_run.args.text, "\"accent\":\"#090909\"") != null);
}

test "an outdated conversion that fails reports no problem" {
    var harness: Harness = undefined;
    try harness.init(testing.io);
    defer harness.deinit();
    harness.tui.palette.bg = .{ 0, 0, 0 };
    try listConverters(&harness, &.{"dot"});
    try harness.apply(.{ .text_delta = try dupe("```dot\na -> b\n```\n") });
    try expectShown(&harness, "a -> b", true);
    harness.tui.palette.bg = .{ 255, 255, 255 };
    try expectShown(&harness, "a -> b", true);
    try testing.expectEqual(1, harness.sent.count(.action_run));
    try answerConvert(&harness, null);
    try testing.expectEqual(null, harness.tui.toast);
    try testing.expectEqual(2, harness.sent.count(.action_run));
    try testing.expect(std.mem.find(u8, lastMethod(&harness).action_run.args.text, "\"light\"") != null);
}

test "a code block whose conversion fails stays as code and reports no problem" {
    var harness: Harness = undefined;
    try harness.init(testing.io);
    defer harness.deinit();
    try listConverters(&harness, &.{ "dot", "mermaid" });
    try harness.apply(.{ .text_delta = try dupe("```dot\na -> b\n```\n") });
    try expectShown(&harness, "a -> b", true);
    try answerConvert(&harness, null);
    try expectShown(&harness, "a -> b", true);
    try testing.expectEqual(null, harness.tui.toast);
    try testing.expectEqual(1, harness.sent.count(.action_run));

    try harness.apply(.{ .text_delta = try dupe("\n```mermaid\nflowchart LR\n  A[Start] --> B\n```\n") });
    try expectShown(&harness, "flowchart", false);
    try answerConvert(&harness, "null");
    try expectShown(&harness, "flowchart", false);
    try expectShown(&harness, "Start", true);
}

test "a theme change requests conversions once the terminal reports its new colors" {
    var harness: Harness = undefined;
    try harness.init(testing.io);
    defer harness.deinit();
    var env_map: std.process.Environ.Map = .init(testing.allocator);
    defer env_map.deinit();
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    harness.tui.vx = try vaxis.init(testing.io, testing.allocator, &env_map, .{});
    defer harness.tui.vx.deinit(testing.allocator, &out.writer);
    harness.tui.vx.caps.rgb = true;
    harness.tui.palette.bg = .{ 0, 0, 0 };
    try listConverters(&harness, &.{"dot"});
    try harness.apply(.{ .text_delta = try dupe("```dot\na -> b\n```\n") });
    try expectShown(&harness, "a -> b", true);
    try answerConvert(&harness, "null");

    try harness.tui.applyTerminalColors(&out.writer);
    harness.tui.conversions.renew();
    try expectShown(&harness, "a -> b", true);
    const background: vaxis.Color.Report = .{ .kind = .bg, .value = .{ 255, 255, 255 } };
    try testing.expect(try harness.tui.handle(.{ .color_report = background }));
    try expectShown(&harness, "a -> b", true);
    try testing.expectEqual(1, harness.sent.count(.action_run));
    const last: vaxis.Color.Report = .{ .kind = .{ .index = 15 }, .value = .{ 1, 1, 1 } };
    try testing.expect(try harness.tui.handle(.{ .color_report = last }));
    try expectShown(&harness, "a -> b", true);
    try testing.expectEqual(2, harness.sent.count(.action_run));
    try testing.expect(std.mem.find(u8, lastMethod(&harness).action_run.args.text, "\"light\"") != null);
}

test "conversions are requested without the colors that the terminal does not report in time" {
    var harness: Harness = undefined;
    try harness.init(testing.io);
    defer harness.deinit();
    try listConverters(&harness, &.{"dot"});
    try harness.apply(.{ .text_delta = try dupe("```dot\na -> b\n```\n") });
    harness.tui.colors_pending = true;
    try expectShown(&harness, "a -> b", true);
    try testing.expectEqual(0, harness.sent.count(.action_run));
    var ctx: vxfw.EventContext = undefined;
    try harness.tui.onColorsLate(&ctx);
    try expectShown(&harness, "a -> b", true);
    try testing.expectEqual(1, harness.sent.count(.action_run));
}

/// A part that shows `fallback` until the content with `id` arrives.
fn deferredPart(
    comptime id: []const u8,
    comptime mime: []const u8,
    comptime fallback: []const u8,
) content.Part {
    return .{
        .bundle = .{ .entries = &.{.{ .mime = content.mime_plain, .value = .{ .text = fallback } }} },
        .deferred = .{ .id = id, .mime = mime, .bytes = 12 },
    };
}

fn applyDisplay(harness: *Harness, parts: content.Body) !void {
    try harness.apply(.{ .display = .{ .parts = try content.dupeBody(testing.allocator, parts), .time = 1 } });
}

fn applyBoard(harness: *Harness, parts: content.Body) !void {
    const gpa = testing.allocator;
    harness.tui.width = 80;
    harness.tui.height = 24;
    try harness.apply(.{ .surface_updated = .{
        .id = try dupe("board"),
        .agent = try dupe("s1"),
        .title = try dupe("Board"),
        .parts = try content.dupeBody(gpa, parts),
        .version = 1,
        .updated_ms = 1000,
        .open = true,
    } });
}

/// Answers the latest `content_read` request.
fn answerContent(harness: *Harness, mime: []const u8, text: []const u8) !void {
    const sent = harness.sent.requests.items[harness.sent.requests.items.len - 1];
    try testing.expect(sent.method == .content_read);
    try harness.apply(.{ .response = .{ .id = sent.id, .outcome = .{ .result = .{ .content_read = .{
        .mime = try dupe(mime),
        .value = .{ .text = try dupe(text) },
        .bytes = text.len,
    } } } } });
}

/// Answers the latest `content_read` request with null, or with an error.
fn refuseContent(harness: *Harness, code: ?protocol.Response.Error.Code) !void {
    const sent = harness.sent.requests.items[harness.sent.requests.items.len - 1];
    try testing.expect(sent.method == .content_read);
    try harness.apply(.{ .response = .{
        .id = sent.id,
        .outcome = if (code) |failure| .{ .err = .{ .code = failure } } else .{ .result = .{ .content_read = null } },
    } });
}

test "a part shows its fallback until its deferred content arrives" {
    var harness: Harness = undefined;
    try harness.init(testing.io);
    defer harness.deinit();
    harness.tui.palette.bg = .{ 0, 0, 0 };
    try applyDisplay(&harness, &.{deferredPart("c1", "text/csv", "[text/csv]")});
    try expectShown(&harness, "[text/csv]", true);
    try testing.expectEqual(1, harness.sent.count(.content_read));
    const request = lastMethod(&harness).content_read;
    try testing.expectEqualStrings("c1", request.id);
    try testing.expectEqualStrings("{\"theme_mode\":\"dark\",\"roles\":{}}", request.options.text);

    try answerContent(&harness, "text/csv", "name,count");
    try expectShown(&harness, "name,count", true);
    try expectShown(&harness, "[text/csv]", false);
    try testing.expectEqual(1, harness.sent.count(.content_read));
}

test "deferred content above the screen is not requested" {
    var harness: Harness = undefined;
    try harness.init(testing.io);
    defer harness.deinit();
    try applyDisplay(&harness, &.{deferredPart("c1", "text/csv", "above the screen")});
    for (0..40) |_| try harness.apply(.{ .text_delta = try dupe("line\n\n") });
    try expectShown(&harness, "above the screen", false);
    try testing.expectEqual(0, harness.sent.count(.content_read));
}

test "parts with the same deferred content share one request" {
    var harness: Harness = undefined;
    try harness.init(testing.io);
    defer harness.deinit();
    const part = deferredPart("c1", "text/csv", "waiting");
    try applyDisplay(&harness, &.{ part, part });
    try expectShown(&harness, "waiting", true);
    try testing.expectEqual(1, harness.sent.count(.content_read));
    try answerContent(&harness, "text/csv", "name,count");
    try expectShown(&harness, "waiting", false);
}

test "deferred content that the core does not return leaves the fallback and reports no problem" {
    var harness: Harness = undefined;
    try harness.init(testing.io);
    defer harness.deinit();
    try applyDisplay(&harness, &.{deferredPart("c1", "text/csv", "first caption")});
    try expectShown(&harness, "first caption", true);
    try refuseContent(&harness, null);
    try applyDisplay(&harness, &.{deferredPart("c2", "text/csv", "second caption")});
    try expectShown(&harness, "second caption", true);
    try refuseContent(&harness, .invalid);
    try expectShown(&harness, "first caption", true);
    try expectShown(&harness, "second caption", true);
    try testing.expectEqual(null, harness.tui.toast);
    try testing.expectEqual(2, harness.sent.count(.content_read));
}

test "a closed part requests its deferred content once it opens" {
    var harness: Harness = undefined;
    try harness.init(testing.io);
    defer harness.deinit();
    var part = deferredPart("c1", "text/csv", "waiting");
    part.title = .{ .text = "Table" };
    part.fold = .collapsed;
    const note: content.Part = .{
        .bundle = .{ .entries = &.{.{ .mime = content.mime_plain, .value = .{ .text = "a note" } }} },
    };
    try applyDisplay(&harness, &.{ part, note });
    try expectShown(&harness, "Table", true);
    try testing.expectEqual(0, harness.sent.count(.content_read));

    const transcript = &harness.tui.pane.feed.transcript;
    const index = transcript.items.items.len - 1;
    transcript.toggleFold(index, transcript.items.items[index].display.sections[0].key);
    try expectShown(&harness, "waiting", true);
    try testing.expectEqual(1, harness.sent.count(.content_read));
}

test "new colors request converted content again but not a source" {
    var harness: Harness = undefined;
    try harness.init(testing.io);
    defer harness.deinit();
    harness.tui.palette.bg = .{ 0, 0, 0 };
    try applyDisplay(&harness, &.{deferredPart("c1", "text/csv", "first")});
    try expectShown(&harness, "first", true);
    try answerContent(&harness, "text/csv", "name,count");
    try applyDisplay(&harness, &.{deferredPart("c2", "text/vnd.graphviz", "second")});
    try expectShown(&harness, "second", true);
    try answerContent(&harness, "text/x-shellscript", "dark form");

    try testing.expect(try harness.tui.handle(.{ .color_report = .{ .kind = .bg, .value = .{ 255, 255, 255 } } }));
    try expectShown(&harness, "dark form", true);
    try testing.expectEqual(3, harness.sent.count(.content_read));
    try testing.expectEqualStrings("c2", lastMethod(&harness).content_read.id);
    try testing.expect(std.mem.find(u8, lastMethod(&harness).content_read.options.text, "\"light\"") != null);
    try answerContent(&harness, "text/x-shellscript", "light form");
    try expectShown(&harness, "light form", true);
    try expectShown(&harness, "name,count", true);
}

test "an updated surface keeps its old content until the new content arrives" {
    var harness: Harness = undefined;
    try harness.init(testing.io);
    defer harness.deinit();
    try harness.setSession("s1", "/tmp");
    try applyBoard(&harness, &.{deferredPart("c1", "text/csv", "waiting")});
    try expectShown(&harness, "waiting", true);
    try answerContent(&harness, "text/csv", "old rows");
    try expectShown(&harness, "old rows", true);

    try applyBoard(&harness, &.{deferredPart("c1", "text/csv", "waiting")});
    try expectShown(&harness, "old rows", true);
    try testing.expectEqual(1, harness.sent.count(.content_read));

    try applyBoard(&harness, &.{deferredPart("c2", "text/csv", "waiting")});
    try applyBoard(&harness, &.{deferredPart("c3", "text/csv", "waiting")});
    try expectShown(&harness, "old rows", true);
    try expectShown(&harness, "waiting", false);
    try testing.expectEqualStrings("c3", lastMethod(&harness).content_read.id);
    try answerContent(&harness, "text/csv", "new rows");
    try expectShown(&harness, "new rows", true);
    try expectShown(&harness, "old rows", false);

    try applyBoard(&harness, &.{deferredPart("c4", "text/csv", "waiting")});
    try expectShown(&harness, "new rows", true);
    try refuseContent(&harness, null);
    try expectShown(&harness, "waiting", true);
    try expectShown(&harness, "new rows", false);
}

test "content that a surface no longer has is not shown when it arrives late" {
    var harness: Harness = undefined;
    try harness.init(testing.io);
    defer harness.deinit();
    try harness.setSession("s1", "/tmp");
    try applyBoard(&harness, &.{deferredPart("c1", "text/csv", "waiting")});
    try expectShown(&harness, "waiting", true);
    var part = deferredPart("c1", "text/csv", "plain now");
    part.deferred = null;
    try applyBoard(&harness, &.{part});
    try answerContent(&harness, "text/csv", "late rows");
    try expectShown(&harness, "plain now", true);
    try expectShown(&harness, "late rows", false);
}

fn deferredImage(comptime id: []const u8, comptime mime: []const u8) content.Part {
    var part = deferredPart(id, mime, "Photo");
    part.deferred = .{ .id = id, .mime = mime, .bytes = 24, .image_size = .{ .width = 200, .height = 100 } };
    return part;
}

/// The row of `text` in a frame for a terminal that shows images.
fn rowOf(harness: *Harness, text: []const u8) !usize {
    harness.tui.opened = true;
    defer harness.tui.opened = false;
    harness.tui.vx.caps.kitty_graphics = true;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    for (try drawnRows(harness, arena_state.allocator()), 0..) |row, index| {
        if (std.mem.find(u8, row, text) != null) return index;
    }
    return error.TestExpectedEqual;
}

test "an image keeps the rows that its size reserved, also when it is converted" {
    inline for (.{ images.mime_png, "image/jpeg" }) |mime| try expectReservedRows(mime, testing.io);
}

fn expectReservedRows(comptime mime: []const u8, io: std.Io) !void {
    var harness: Harness = undefined;
    try harness.init(io);
    defer harness.deinit();
    try applyDisplay(&harness, &.{deferredImage("c1", mime)});
    try harness.apply(.{ .text_delta = try dupe("below\n") });
    const reserved = [_]usize{ try rowOf(&harness, "Photo"), try rowOf(&harness, "below") };

    const header = "\x89PNG\r\n\x1a\n\x00\x00\x00\x0dIHDR\x00\x00\x00\xc8\x00\x00\x00\x64";
    var encoded: [32]u8 = undefined;
    try answerContent(&harness, images.mime_png, std.base64.standard.Encoder.encode(&encoded, header));
    try testing.expectEqual(reserved, [_]usize{ try rowOf(&harness, "Photo"), try rowOf(&harness, "below") });
}

test "an image that the core does not return leaves no empty rows" {
    var harness: Harness = undefined;
    try harness.init(testing.io);
    defer harness.deinit();
    try applyDisplay(&harness, &.{deferredImage("c1", images.mime_png)});
    try harness.apply(.{ .text_delta = try dupe("below\n") });
    const reserved = try rowOf(&harness, "below");
    try refuseContent(&harness, null);
    try testing.expectEqual(reserved - 5, try rowOf(&harness, "below"));
}

test "images of a type that the core could not convert reserve no rows" {
    var harness: Harness = undefined;
    try harness.init(testing.io);
    defer harness.deinit();
    try applyDisplay(&harness, &.{deferredImage("c1", "image/jpeg")});
    try harness.apply(.{ .text_delta = try dupe("below\n") });
    const reserved = try rowOf(&harness, "below");
    try refuseContent(&harness, null);
    const refused = try rowOf(&harness, "below");
    try testing.expectEqual(reserved - 5, refused);

    try applyDisplay(&harness, &.{deferredImage("c2", "image/jpeg")});
    try harness.apply(.{ .text_delta = try dupe("last\n") });
    const before = try rowOf(&harness, "last");
    try refuseContent(&harness, null);
    try testing.expectEqual(before, try rowOf(&harness, "last"));
}

test "a deferred picture shows with its caption but without a placeholder" {
    var harness: Harness = undefined;
    try harness.init(testing.io);
    defer harness.deinit();
    try applyDisplay(&harness, &.{deferredPart("c1", "text/csv", "[text/csv]")});
    try expectShown(&harness, "[text/csv]", true);
    try answerContent(&harness, images.mime_png, images.test_png);
    try expectShown(&harness, "[text/csv]", false);

    try applyDisplay(&harness, &.{deferredPart("c2", "text/csv", "Sales by year")});
    try expectShown(&harness, "Sales by year", true);
    try answerContent(&harness, images.mime_png, images.test_png);
    try expectShown(&harness, "Sales by year", true);
}

fn typeText(tui: *Tui, text: []const u8) !void {
    var iter = vaxis.unicode.graphemeIterator(text);
    while (iter.next()) |g| {
        const bytes = g.bytes(text);
        var view = std.unicode.Utf8View.initUnchecked(bytes).iterator();
        const cp = view.nextCodepoint() orelse continue;
        _ = try tui.handle(.{ .key_press = .{ .codepoint = cp, .text = bytes } });
    }
}

fn respondActionJson(harness: *Harness, json: []const u8) !void {
    const sent = harness.sent.requests.items[harness.answered];
    harness.answered += 1;
    try harness.apply(.{ .response = .{
        .id = sent.id,
        .outcome = .{ .result = .{ .action_run = .{ .text = try dupe(json) } } },
    } });
}

fn respondError(harness: *Harness, code: protocol.Response.Error.Code, message: []const u8) !void {
    const sent = harness.sent.requests.items[harness.answered];
    harness.answered += 1;
    try harness.apply(.{ .response = .{
        .id = sent.id,
        .outcome = .{ .err = .{ .code = code, .message = try dupe(message) } },
    } });
}

test "TUI reference completion navigates, commits, renders without stealing focus, and blocks removed providers" {
    var harness: Harness = undefined;
    try harness.init(testing.io);
    defer harness.deinit();
    const tui = harness.tui;

    const providers = try owned.dupe(testing.allocator, @as([]const attachments.AttachmentProvider, &.{
        .{ .name = "file", .prefix = "@", .description = "Files", .can_complete = true, .can_resolve = true },
        .{ .name = "snip", .prefix = "!", .description = "Snippets", .can_complete = true, .can_resolve = false },
        .{ .name = "ticket", .prefix = "~", .description = "Tickets", .can_complete = false, .can_resolve = true },
    }));
    try harness.apply(.{ .attachment_providers = providers });

    try typeText(tui, "@");
    try testing.expect(tui.pane.completion.session != null);
    try testing.expectEqual(@as(usize, 1), harness.sent.count(.action_run));
    try testing.expectEqualStrings("complete", lastMethod(&harness).action_run.name);

    var fixture: Fixture = undefined;
    try fixture.init(16, 60);
    defer fixture.deinit();
    try tui.draw(fixture.win);
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    for (0..fixture.win.height) |line| {
        const row = try fixture.row(@intCast(line), arena.allocator());
        if (std.mem.find(u8, row, "Loading") != null) break;
    } else return error.MissingCompletionMenu;
    try testing.expect(!tui.pane.view.overlaid);
    try testing.expect(fixture.screen.cursor_vis);

    try respondActionJson(
        &harness,
        "{\"items\":[{\"value\":\"src/\"},{\"value\":\"README.md\"}],\"separators\":[\"/\"]}",
    );
    _ = try tui.handle(.{ .key_press = .{ .codepoint = vaxis.Key.tab } });
    try testing.expectEqualStrings("@src/", tui.pane.editor.slice());
    try testing.expectEqual(@as(usize, 0), tui.pane.editor.annotations.items.len);
    try testing.expectEqual(@as(usize, 2), harness.sent.count(.action_run));

    try respondActionJson(
        &harness,
        "{\"items\":[{\"value\":\"src/main.zig\"}],\"separators\":[\"/\"]}",
    );
    _ = try tui.handle(.{ .key_press = .{ .codepoint = vaxis.Key.enter } });
    try testing.expectEqualStrings("@src/main.zig", tui.pane.editor.slice());
    try testing.expectEqual(@as(usize, 1), tui.pane.editor.annotations.items.len);
    try testing.expect(tui.pane.completion.session == null);

    try typeText(tui, " !");
    try respondActionJson(&harness, "{\"items\":[{\"value\":\"sig\"}]}");
    _ = try tui.handle(.{ .key_press = .{ .codepoint = vaxis.Key.enter } });
    try testing.expectEqualStrings("@src/main.zig !sig", tui.pane.editor.slice());
    try testing.expectEqual(@as(usize, 1), tui.pane.editor.annotations.items.len);

    try typeText(tui, " ~BUG-9");
    try testing.expectEqual(@as(usize, 3), harness.sent.count(.action_run));
    _ = try tui.handle(.{ .key_press = .{ .codepoint = vaxis.Key.enter } });
    try testing.expectEqual(@as(usize, 2), tui.pane.editor.annotations.items.len);
    try testing.expectEqualStrings("ticket", tui.pane.editor.annotations.items[1].provider);

    try typeText(tui, " @esc");
    try respondActionJson(&harness, "{\"items\":[{\"value\":\"escape.zig\"}]}");
    _ = try tui.handle(.{ .key_press = .{ .codepoint = vaxis.Key.escape } });
    try testing.expect(tui.pane.completion.session == null);
    try testing.expectEqual(@as(usize, 2), tui.pane.editor.annotations.items.len);

    try harness.apply(.{ .attachment_providers = &.{} });
    try testing.expect(!tui.pane.editor.annotations.items[0].available);
    _ = try tui.handle(.{ .key_press = .{ .codepoint = vaxis.Key.enter } });
    try testing.expectEqual(@as(usize, 0), harness.sent.count(.prompt_send));
    try testing.expect(tui.toast != null);
    try testing.expect(std.mem.find(u8, tui.toast.?.text, "file") != null);
}

test "TUI recall, failed submit, search, and external editor preserve annotations safely" {
    var harness: Harness = undefined;
    try harness.init(testing.io);
    defer harness.deinit();
    const tui = harness.tui;

    const providers = try owned.dupe(testing.allocator, @as([]const attachments.AttachmentProvider, &.{
        .{ .name = "file", .prefix = "@", .description = "Files", .can_complete = true, .can_resolve = true },
    }));
    try harness.apply(.{ .attachment_providers = providers });

    try tui.pane.editor.insert("@old.zig");
    try tui.pane.editor.replaceCompletionRange(.{ .start = 0, .end = 8 }, "@old.zig", .{
        .range = .{ .start = 0, .end = 8 },
        .provider = try dupe("file"),
        .value = try dupe("old.zig"),
        .available = true,
    });
    _ = try tui.handle(.{ .key_press = .{ .codepoint = vaxis.Key.enter } });
    try testing.expectEqual(@as(usize, 1), harness.sent.count(.prompt_send));
    const sent_prompt = lastMethod(&harness).prompt_send;
    try testing.expectEqual(@as(usize, 1), sent_prompt.attachments.len);
    try testing.expectEqualStrings("old.zig", sent_prompt.attachments[0].kind.reference.value);

    try typeText(tui, "newer draft");
    try respondError(&harness, .action_failed, "missing file");
    try testing.expectEqualStrings("@old.zig\n\nnewer draft", tui.pane.editor.slice());
    try testing.expectEqual(@as(usize, 1), tui.pane.editor.annotations.items.len);
    try testing.expectEqual(attachments.ByteRange{ .start = 0, .end = 8 }, tui.pane.editor.annotations.items[0].range);

    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    try tui.replacePrompt(arena_state.allocator(), "@old.zig @new.zig");
    try testing.expectEqual(@as(usize, 1), tui.pane.editor.annotations.items.len);
    try testing.expectEqual(attachments.ByteRange{ .start = 0, .end = 8 }, tui.pane.editor.annotations.items[0].range);

    try tui.openSearch();
    _ = try tui.handle(.{ .key_press = .{ .codepoint = vaxis.Key.escape } });
    try testing.expect(!tui.search.open);
    try testing.expectEqualStrings("@old.zig @new.zig", tui.pane.editor.slice());
    try testing.expectEqual(@as(usize, 1), tui.pane.editor.annotations.items.len);

    tui.pane.editor.clear();
    try harness.apply(.{ .prompts_returned = .{
        .text = try dupe("check @a.zig"),
        .attachments = try owned.dupe(testing.allocator, @as([]const attachments.PromptAttachment, &.{
            .{
                .range = .{ .start = 6, .end = 12 },
                .kind = .{ .reference = .{ .provider = "file", .value = "a.zig" } },
            },
        })),
    } });
    try testing.expectEqualStrings("check @a.zig", tui.pane.editor.slice());
    try testing.expectEqual(@as(usize, 1), tui.pane.editor.annotations.items.len);
    try testing.expectEqual(attachments.ByteRange{ .start = 6, .end = 12 }, tui.pane.editor.annotations.items[0].range);
}
