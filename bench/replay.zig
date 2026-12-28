//! Replay of a large synthetic session in a UI.

const std = @import("std");
const Allocator = std.mem.Allocator;

const bench_options = @import("bench_options");
const vaxis = @import("vaxis");

const replay = @import("../src/core/replay.zig");
const protocol = @import("../src/protocol/protocol.zig");
const Journal = @import("../src/session/Journal.zig");
const Tui = @import("../src/tui/tui.zig").Tui;
const harness = @import("harness.zig");
const Harness = harness.Harness;
const Result = harness.Result;
const session = @import("session.zig");

const fixture_dir = "zig-out/bench-replay";
const rows = 50;
const cols = 160;

pub fn tui40(h: *Harness) !Result {
    return tui(h, 40 << 20);
}

pub fn pages10(h: *Harness) !Result {
    return pages(h, 10 << 20);
}

const page_limit = 100;

const Context = struct {
    h: *Harness,
    file: Journal.File,
    options: []const u8,
};

/// From a new TUI to its first frame: the attach, the replay messages of
/// the session, and one draw.
fn tui(h: *Harness, bytes: usize) !Result {
    return run(h, bytes, tuiRun);
}

/// From a new TUI to the start of the session, one page at a time: the
/// latest page, then each earlier page with a frame drawn after each.
fn pages(h: *Harness, bytes: usize) !Result {
    return run(h, bytes, pagesRun);
}

fn run(h: *Harness, bytes: usize, comptime body: fn (*Context) anyerror!void) !Result {
    var arena_state: std.heap.ArenaAllocator = .init(h.setup);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const cwd: std.Io.Dir = .cwd();
    const dir = try cwd.createDirPathOpen(h.io, fixture_dir, .{});
    defer {
        dir.close(h.io);
        // A fixture that cannot be removed is not worth failing a benchmark over.
        cwd.deleteTree(h.io, fixture_dir) catch {};
    }
    try session.write(h.setup, h.io, dir, bytes, .{});
    const text = try dir.readFileAlloc(h.io, session.id ++ Journal.extension, arena, .unlimited);
    var ctx: Context = .{
        .h = h,
        .file = try Journal.read(arena, text),
        .options = try std.json.Stringify.valueAlloc(
            arena,
            .{ .syntax = .{ .grammars = .{bench_options.grammars_dir} } },
            .{},
        ),
    };
    return h.measure(&ctx, body);
}

fn tuiRun(ctx: *Context) !void {
    const gpa = ctx.h.allocator();
    const ui = try Tui.init(gpa, ctx.h.io);
    defer ui.deinit();
    ui.width = cols;
    var core: Core = .{ .gpa = gpa, .ui = ui };
    defer core.deinit();
    try attach(ctx, &core);

    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    try core.deliver(.{ .replay_ended = try replay.messages(gpa, arena_state.allocator(), &ctx.file, .{}, &core) });
    if (core.failure) |err| return err;

    var screen = try vaxis.Screen.init(gpa, .{ .rows = rows, .cols = cols, .x_pixel = 0, .y_pixel = 0 });
    defer screen.deinit(gpa);
    try draw(ui, &screen);
}

fn pagesRun(ctx: *Context) !void {
    const gpa = ctx.h.allocator();
    const ui = try Tui.init(gpa, ctx.h.io);
    defer ui.deinit();
    ui.width = cols;
    var core: Core = .{ .gpa = gpa, .ui = ui };
    defer core.deinit();
    try attach(ctx, &core);

    var screen = try vaxis.Screen.init(gpa, .{ .rows = rows, .cols = cols, .x_pixel = 0, .y_pixel = 0 });
    defer screen.deinit(gpa);
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();

    const arena = arena_state.allocator();
    var page = try replay.messages(gpa, arena, &ctx.file, .{ .limit = page_limit }, &core);
    try core.deliver(.{ .replay_ended = page });
    try draw(ui, &screen);
    ui.pane.view.follow = false;
    while (page.from) |from| {
        if (from == 0) break;
        ui.pane.view.bars.scroll_view.scroll = .{ .top = 0 };
        _ = arena_state.reset(.retain_capacity);
        page = try replay.messages(gpa, arena, &ctx.file, .{ .to = from - 1, .limit = page_limit }, &core);
        try core.deliver(.{ .replay_ended = page });
        if (core.failure) |err| return err;
        try draw(ui, &screen);
    }
}

fn draw(ui: *Tui, screen: *vaxis.Screen) !void {
    try ui.draw(.{
        .x_off = 0,
        .y_off = 0,
        .parent_x_off = 0,
        .parent_y_off = 0,
        .width = cols,
        .height = rows,
        .screen = screen,
    });
}

fn attach(ctx: *Context, core: *Core) !void {
    const gpa = ctx.h.allocator();
    try core.ui.attach(core.sink());
    try core.answer(.{ .result = .{ .attach = .{
        .options = .{ .text = try gpa.dupe(u8, ctx.options) },
        .snapshot = .{ .session = .{ .model = try gpa.dupe(u8, "bench/model"), .cwd = try gpa.dupe(u8, "/work") } },
    } } });
    while (core.answered < core.requests.items.len) {
        try core.answer(.{ .result = .done(core.requests.items[core.answered].method) });
    }
}

/// Answers the TUI's requests and hands it the messages of a core.
const Core = struct {
    gpa: Allocator,
    ui: *Tui,
    requests: std.ArrayList(protocol.Request) = .empty,
    answered: usize = 0,
    failure: ?anyerror = null,

    fn deinit(self: *Core) void {
        for (self.requests.items) |request| request.deinit(self.gpa);
        self.requests.deinit(self.gpa);
        self.* = undefined;
    }

    fn sink(self: *Core) protocol.Sink(protocol.Request, .blocking) {
        return .{ .ctx = self, .sendFn = keep };
    }

    fn keep(ctx: *anyopaque, request: protocol.Request) bool {
        const self: *Core = @ptrCast(@alignCast(ctx));
        self.requests.append(self.gpa, request) catch return false;
        return true;
    }

    fn answer(self: *Core, outcome: protocol.Response.Outcome) !void {
        const id = self.requests.items[self.answered].id;
        self.answered += 1;
        try self.deliver(.{ .response = .{ .id = id, .outcome = outcome } });
    }

    fn deliver(self: *Core, message: protocol.Message) !void {
        _ = try self.ui.handle(.{ .core = .{ .message = message } });
    }

    pub fn start(self: *Core, page: protocol.ReplayPage) void {
        self.send(.{ .replay_started = page }) catch |err| {
            self.failure = err;
        };
    }

    pub fn send(self: *Core, message: protocol.Message) !void {
        if (self.failure != null) return message.deinit(self.gpa);
        self.deliver(message) catch |err| {
            self.failure = err;
            return err;
        };
    }
};
