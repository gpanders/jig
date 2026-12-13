//! Replay of a large synthetic session in a UI.

const std = @import("std");
const vaxis = @import("vaxis");
const bench_options = @import("bench_options");

const harness = @import("harness.zig");
const session = @import("session.zig");
const Journal = @import("../src/session/Journal.zig");
const protocol = @import("../src/protocol/protocol.zig");
const replay = @import("../src/core/replay.zig");
const Tui = @import("../src/tui/tui.zig").Tui;

const Harness = harness.Harness;
const Result = harness.Result;
const Allocator = std.mem.Allocator;

const fixture_dir = "zig-out/bench-replay";
const rows = 50;
const cols = 160;

pub fn tui40(h: *Harness) !Result {
    return tui(h, 40 << 20);
}

const Context = struct {
    h: *Harness,
    file: Journal.File,
    options: []const u8,
};

/// From a new TUI to its first frame: the attach, the replay messages of
/// the session, and one draw.
fn tui(h: *Harness, bytes: usize) !Result {
    var arena_state: std.heap.ArenaAllocator = .init(h.setup);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const cwd = std.Io.Dir.cwd();
    const dir = try cwd.createDirPathOpen(h.io, fixture_dir, .{});
    defer {
        dir.close(h.io);
        // A fixture that cannot be removed is not worth failing a benchmark over.
        // ziglint-ignore: Z026
        cwd.deleteTree(h.io, fixture_dir) catch {};
    }
    try session.write(h.setup, h.io, dir, bytes);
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
    return h.measure(&ctx, tuiRun);
}

fn tuiRun(ctx: *Context) !void {
    const gpa = ctx.h.allocator();
    const ui = try Tui.init(gpa, ctx.h.io);
    defer ui.deinit();
    ui.width = cols;
    var core: Core = .{ .gpa = gpa, .ui = ui };
    defer core.deinit();
    try ui.attach(core.sink());
    try core.answer(.{ .result = .{ .attach = .{
        .options = .{ .text = try gpa.dupe(u8, ctx.options) },
        .snapshot = .{ .session = .{ .model = try gpa.dupe(u8, "bench/model"), .cwd = try gpa.dupe(u8, "/work") } },
    } } });
    while (core.answered < core.requests.items.len) {
        try core.answer(.{ .result = .done(core.requests.items[core.answered].method) });
    }

    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    try core.deliver(.{ .replay_started = .{} });
    _ = try replay.messages(gpa, arena_state.allocator(), &ctx.file, null, null, &core);
    try core.deliver(.{ .replay_ended = .{} });
    if (core.failure) |err| return err;

    var screen = try vaxis.Screen.init(gpa, .{ .rows = rows, .cols = cols, .x_pixel = 0, .y_pixel = 0 });
    defer screen.deinit(gpa);
    try ui.draw(.{
        .x_off = 0,
        .y_off = 0,
        .parent_x_off = 0,
        .parent_y_off = 0,
        .width = cols,
        .height = rows,
        .screen = &screen,
    });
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

    pub fn send(self: *Core, message: protocol.Message) void {
        if (self.failure != null) return message.deinit(self.gpa);
        self.deliver(message) catch |err| {
            self.failure = err;
        };
    }
};
