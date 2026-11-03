//! The root widget: transcript viewport, prompt, the rows around the prompt and
//! the footer. Also owns the scroll and spinner state that outlives a frame.

const std = @import("std");
const vaxis = @import("vaxis");

const vxfw = vaxis.vxfw;

const chrome = @import("chrome.zig");
const editors = @import("../editor.zig");
const prompt_view = @import("prompt.zig");
const transcript_view = @import("transcript.zig");
const transcripts = @import("../transcript.zig");

const testing = std.testing;

pub const View = struct {
    io: std.Io,
    arena: std.heap.ArenaAllocator,
    list: vxfw.ListView = .{ .children = .{ .slice = &.{} }, .draw_cursor = false },
    builder: transcript_view.Builder,
    prompt: prompt_view.Prompt,
    spinner: vxfw.Spinner,
    top_border: chrome.Border = .{},
    working: bool = false,
    /// True while the view follows new output, i.e. while it sits at the bottom.
    follow: bool = true,
    /// Transcript rows drawn last frame; a page is one viewport.
    viewport: u16 = 1,
    /// The surface drawn last frame, for hit testing. Valid until the next
    /// frame resets the arena.
    last: ?vxfw.Surface = null,
    model: []const u8 = "",
    cwd: []const u8 = "",

    /// A scroll large enough to run past the last item, so that a last item
    /// taller than the viewport shows its bottom instead of its top.
    const follow_rows: i17 = 1 << 14;

    pub fn init(
        gpa: std.mem.Allocator,
        io: std.Io,
        transcript: *transcripts.Transcript,
        editor: *editors.Editor,
    ) View {
        return .{
            .io = io,
            .arena = .init(gpa),
            .builder = .{ .transcript = transcript, .arena = gpa },
            .prompt = .{ .editor = editor, .rows = 1 },
            .spinner = .{ .io = io },
        };
    }

    pub fn deinit(self: *View) void {
        self.arena.deinit();
    }

    pub fn widget(self: *View) vxfw.Widget {
        return .{
            .userdata = self,
            .drawFn = typeErasedDrawFn,
        };
    }

    fn typeErasedDrawFn(ptr: *anyopaque, ctx: vxfw.DrawContext) std.mem.Allocator.Error!vxfw.Surface {
        const self: *View = @ptrCast(@alignCast(ptr));
        return self.draw(ctx);
    }

    pub fn draw(self: *View, ctx: vxfw.DrawContext) std.mem.Allocator.Error!vxfw.Surface {
        const size = ctx.max.size();
        var surface = try vxfw.Surface.init(ctx.arena, self.widget(), size);
        if (size.height < 4 or size.width < 2) return surface;

        const prompt_rows: u16 = @intCast(@min(try self.prompt.editor.height(ctx.arena, size.width), size.height - 3));
        self.prompt.rows = prompt_rows;
        const bottom_row = size.height - 2;
        const prompt_row = bottom_row - prompt_rows;
        const top_row = prompt_row - 1;
        self.viewport = top_row;

        const list = try self.list.draw(ctx.withConstraints(
            .{ .width = size.width, .height = top_row },
            .{ .width = size.width, .height = top_row },
        ));
        self.follow = self.atBottom(list, self.builder.transcript.items.items.len, self.list.scroll.top, top_row);
        self.top_border.spinner = if (self.working) &self.spinner else null;

        var children: std.ArrayList(vxfw.SubSurface) = .empty;
        try children.append(ctx.arena, .{ .origin = .{ .row = 0, .col = 0 }, .surface = list });
        try children.append(ctx.arena, .{
            .origin = .{ .row = top_row, .col = 0 },
            .surface = try self.top_border.draw(rowContext(ctx, size.width, 1)),
        });
        try children.append(ctx.arena, .{
            .origin = .{ .row = prompt_row, .col = 0 },
            .surface = try self.prompt.draw(rowContext(ctx, size.width, prompt_rows)),
        });
        try children.append(ctx.arena, .{
            .origin = .{ .row = bottom_row, .col = 0 },
            .surface = try bottom_border.draw(rowContext(ctx, size.width, 1)),
        });
        try children.append(ctx.arena, .{
            .origin = .{ .row = size.height - 1, .col = 0 },
            .surface = try self.footer(ctx, size.width),
        });

        surface.children = children.items;
        return surface;
    }

    /// `MODEL · CWD` on the left, the interrupt hint on the right.
    fn footer(self: *View, ctx: vxfw.DrawContext, width: u16) std.mem.Allocator.Error!vxfw.Surface {
        const left: *vxfw.Text = try ctx.arena.create(vxfw.Text);
        left.* = .{
            .text = try std.fmt.allocPrint(ctx.arena, "{s} · {s}", .{ self.model, self.cwd }),
            .softwrap = false,
            .overflow = .clip,
            .width_basis = .parent,
        };
        const hint = "esc to interrupt";
        const right: *vxfw.Text = try ctx.arena.create(vxfw.Text);
        right.* = .{
            // A hint that would take the whole row is left out, like the prompt
            // text it would hide.
            .text = if (self.working and ctx.stringWidth(hint) < width) hint else "",
            .softwrap = false,
            .width_basis = .longest_line,
        };
        const items = try ctx.arena.alloc(vxfw.FlexItem, 2);
        items[0] = .{ .widget = left.widget(), .flex = 1 };
        items[1] = .{ .widget = right.widget(), .flex = 0 };
        const row: *vxfw.FlexRow = try ctx.arena.create(vxfw.FlexRow);
        row.* = .{ .children = items };
        return row.draw(rowContext(ctx, width, 1));
    }

    /// True when the last transcript row is on screen, so new output stays visible.
    fn atBottom(self: *View, list: vxfw.Surface, count: usize, top: u32, viewport: u16) bool {
        // A window this short draws no transcript; keep the position it had.
        if (viewport == 0) return self.follow;
        if (list.children.len == 0) return true;
        const last = list.children[list.children.len - 1];
        const index = @as(usize, top) + list.children.len - 1;
        return index + 1 == count and
            last.origin.row + @as(i17, @intCast(last.surface.size.height)) <= viewport;
    }

    /// Draws one frame into the window.
    pub fn render(self: *View, win: vaxis.Window) !void {
        self.last = null;
        _ = self.arena.reset(.retain_capacity);
        const arena = self.arena.allocator();
        self.builder.arena = arena;
        self.list.item_count = @intCast(self.builder.transcript.items.items.len);
        self.list.children = self.builder.source();
        if (self.follow) {
            self.list.scrollToBottom();
            self.list.scroll.pending_lines = follow_rows;
        }

        const screen = win.screen;
        vxfw.DrawContext.init(screen.width_method);
        const surface = try self.widget().draw(.{
            .arena = arena,
            .min = .{},
            .max = .{ .width = win.width, .height = win.height },
            .cell_size = .{
                .width = if (screen.width == 0) 0 else screen.width_pix / screen.width,
                .height = if (screen.height == 0) 0 else screen.height_pix / screen.height,
            },
        });
        win.hideCursor();
        surface.render(win, self.prompt.widget());
        self.last = surface;
    }

    /// Appends the widgets under a point from the last frame, innermost last.
    pub fn hitTest(self: *View, gpa: std.mem.Allocator, point: vxfw.Point, hits: *std.ArrayList(vxfw.HitResult)) !void {
        const surface = self.last orelse return;
        if (point.row >= surface.size.height or point.col >= surface.size.width) return;
        try surface.hitTest(gpa, hits, point);
    }

    /// Starts or stops the spinner and returns the tick it wants next, so the
    /// caller can arm its timer with the widget that armed it.
    pub fn setWorking(self: *View, working: bool) ?vxfw.Tick {
        if (self.working == working) return null;
        self.working = working;
        if (working) {
            const command = self.spinner.start() orelse return null;
            return command.tick;
        }
        self.spinner.stop();
        return null;
    }

    pub fn scrollUp(self: *View, rows: u16) void {
        self.list.scroll.pending_lines -|= @intCast(rows);
        self.follow = false;
    }

    pub fn scrollDown(self: *View, rows: u16) void {
        self.list.scroll.pending_lines +|= @intCast(rows);
    }

    pub fn pageUp(self: *View) void {
        self.scrollUp(self.viewport);
    }

    pub fn pageDown(self: *View) void {
        self.scrollDown(self.viewport);
    }

    /// Jumps to the newest output and keeps following it.
    pub fn toBottom(self: *View) void {
        self.follow = true;
    }
};

fn rowContext(ctx: vxfw.DrawContext, width: u16, height: u16) vxfw.DrawContext {
    return ctx.withConstraints(
        .{ .width = width, .height = height },
        .{ .width = width, .height = height },
    );
}

const bottom_border: chrome.Border = .{};

const Fixture = struct {
    screen: vaxis.Screen,
    win: vaxis.Window,

    fn init(self: *Fixture, rows: u16, cols: u16) !void {
        self.screen = try vaxis.Screen.init(testing.allocator, .{
            .rows = rows,
            .cols = cols,
            .x_pixel = 0,
            .y_pixel = 0,
        });
        self.win = .{
            .x_off = 0,
            .y_off = 0,
            .parent_x_off = 0,
            .parent_y_off = 0,
            .width = cols,
            .height = rows,
            .screen = &self.screen,
        };
    }

    fn deinit(self: *Fixture) void {
        self.screen.deinit(testing.allocator);
    }

    fn row(self: *Fixture, line: u16, arena: std.mem.Allocator) ![]const u8 {
        var text: std.ArrayList(u8) = .empty;
        var col: u16 = 0;
        while (col < self.win.width) : (col += 1) {
            const cell = self.screen.readCell(col, line).?;
            try text.appendSlice(arena, cell.char.grapheme);
        }
        return text.items;
    }

    fn style(self: *Fixture, col: u16, line: u16) vaxis.Style {
        return self.screen.readCell(col, line).?.style;
    }
};

const Draw = struct {
    view: View,
    fixture: Fixture,
    transcript: transcripts.Transcript,
    editor: editors.Editor,

    fn init(self: *Draw, rows: u16, cols: u16) !void {
        self.transcript = transcripts.Transcript.init(testing.allocator);
        self.editor = editors.Editor.init(testing.allocator);
        self.view = .init(testing.allocator, testing.io, &self.transcript, &self.editor);
        self.view.model = "fake";
        self.view.cwd = "/tmp";
        try self.fixture.init(rows, cols);
    }

    fn deinit(self: *Draw) void {
        self.view.deinit();
        self.transcript.deinit();
        self.editor.deinit();
        self.fixture.deinit();
    }

    fn redraw(self: *Draw) !void {
        try self.view.render(self.fixture.win);
    }

    fn user(self: *Draw, text: []const u8) void {
        const copy = testing.allocator.dupe(u8, text) catch unreachable;
        self.transcript.items.append(testing.allocator, .{ .user = copy }) catch unreachable;
    }

    fn assistant(self: *Draw, text: []const u8) void {
        const copy = testing.allocator.dupe(u8, text) catch unreachable;
        self.transcript.items.append(testing.allocator, .{ .assistant = copy }) catch unreachable;
    }

    fn thinking(self: *Draw, text: []const u8) void {
        const copy = testing.allocator.dupe(u8, text) catch unreachable;
        self.transcript.items.append(testing.allocator, .{ .thinking = copy }) catch unreachable;
    }

    fn tool(self: *Draw, name: []const u8, args_json: []const u8, state: transcripts.State, text: []const u8, details_json: []const u8, expanded: bool) void {
        const item: transcripts.ToolResult = .{
            .id = testing.allocator.dupe(u8, "call") catch unreachable,
            .name = testing.allocator.dupe(u8, name) catch unreachable,
            .args_json = testing.allocator.dupe(u8, args_json) catch unreachable,
            .state = state,
            .text = testing.allocator.dupe(u8, text) catch unreachable,
            .details_json = testing.allocator.dupe(u8, details_json) catch unreachable,
            .expanded = expanded,
        };
        self.transcript.items.append(testing.allocator, .{ .tool = item }) catch unreachable;
    }

    fn notice(self: *Draw, level: @import("../agent.zig").NoticeLevel, text: []const u8) void {
        const copy = testing.allocator.dupe(u8, text) catch unreachable;
        self.transcript.items.append(testing.allocator, .{ .notice = .{ .level = level, .text = copy } }) catch unreachable;
    }
};

test "a user message fills the row with palette color 8" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var draw_state: Draw = undefined;
    try draw_state.init(12, 20);
    defer draw_state.deinit();
    draw_state.user("hi");

    try draw_state.redraw();

    // rows: 0 blank padding, 1 text, 2 blank padding, then footer rows
    try testing.expectEqual(@as(u8, 8), draw_state.fixture.style(0, 0).bg.index);
    try testing.expectEqual(@as(u8, 8), draw_state.fixture.style(19, 2).bg.index);
    try testing.expect(std.mem.startsWith(u8, try draw_state.fixture.row(1, arena), " hi"));
}

test "assistant text is plain and thinking is italic" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var draw_state: Draw = undefined;
    try draw_state.init(12, 20);
    defer draw_state.deinit();
    draw_state.assistant("pong");
    draw_state.thinking("hm");

    try draw_state.redraw();

    try testing.expect(std.mem.startsWith(u8, try draw_state.fixture.row(0, arena), "pong"));
    try testing.expect(!draw_state.fixture.style(0, 0).bold);
    try testing.expectEqual(vaxis.Color.default, draw_state.fixture.style(0, 0).bg);
    // the thinking item starts after a separator row
    try testing.expect(std.mem.startsWith(u8, try draw_state.fixture.row(2, arena), "hm"));
    try testing.expect(draw_state.fixture.style(0, 2).italic);
}

test "tool blocks use the state color and a bold name" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var draw_state: Draw = undefined;
    try draw_state.init(24, 30);
    defer draw_state.deinit();
    draw_state.tool("read", "{\"files\":[{\"path\":\"a.txt\"}]}", .running, "", "", false);
    draw_state.tool("read", "{\"files\":[{\"path\":\"b.txt\"}]}", .ok, "read 1 file(s), 2 lines", "", false);
    draw_state.tool("bash", "{\"command\":\"false\",\"timeout\":10,\"cwd\":\".\"}", .failed, "boom", "", false);

    try draw_state.redraw();

    try testing.expectEqual(@as(u8, 8), draw_state.fixture.style(0, 1).bg.index);
    try testing.expectEqual(@as(u8, 2), draw_state.fixture.style(0, 5).bg.index);
    try testing.expectEqual(@as(u8, 1), draw_state.fixture.style(0, 9).bg.index);
    try testing.expect(draw_state.fixture.style(1, 1).bold);
    try testing.expect(std.mem.startsWith(u8, try draw_state.fixture.row(1, arena), " read a.txt"));
}

test "a click on a tool block expands only that block" {
    var draw_state: Draw = undefined;
    try draw_state.init(20, 40);
    defer draw_state.deinit();
    const args = "{\"command\":\"echo hi\",\"timeout\":10,\"cwd\":\".\"}";
    const output = "hi\n[exit code 0, elapsed 1.20s]";
    draw_state.tool("bash", args, .ok, output, "", false);
    draw_state.tool("bash", args, .ok, output, "", false);

    // Nothing was drawn yet, so there is nothing to hit.
    var hits: std.ArrayList(vxfw.HitResult) = .empty;
    defer hits.deinit(testing.allocator);
    try draw_state.view.hitTest(testing.allocator, .{ .row = 1, .col = 2 }, &hits);
    try testing.expectEqual(@as(usize, 0), hits.items.len);

    try draw_state.redraw();
    try draw_state.view.hitTest(testing.allocator, .{ .row = 1, .col = 2 }, &hits);
    try testing.expect(hits.items.len > 0);
    const target = hits.items[hits.items.len - 1];

    var ctx: vxfw.EventContext = .{
        .io = testing.io,
        .alloc = testing.allocator,
        .phase = .at_target,
        .cmds = .empty,
    };
    defer ctx.cmds.deinit(testing.allocator);
    try target.widget.handleEvent(&ctx, .{ .mouse = .{
        .row = 1,
        .col = 2,
        .button = .left,
        .mods = .{},
        .type = .press,
    } });

    try testing.expect(ctx.redraw);
    try testing.expect(draw_state.transcript.items.items[0].tool.expanded);
    try testing.expect(!draw_state.transcript.items.items[1].tool.expanded);

    // A right press or a release must not toggle.
    try target.widget.handleEvent(&ctx, .{ .mouse = .{ .row = 1, .col = 2, .button = .right, .mods = .{}, .type = .press } });
    try target.widget.handleEvent(&ctx, .{ .mouse = .{ .row = 1, .col = 2, .button = .left, .mods = .{}, .type = .release } });
    try testing.expect(draw_state.transcript.items.items[0].tool.expanded);
}

test "a collapsed bash call shows its status from the details" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var draw_state: Draw = undefined;
    try draw_state.init(12, 40);
    defer draw_state.deinit();
    draw_state.tool(
        "bash",
        "{\"command\":\"echo hi\",\"timeout\":10,\"cwd\":\".\"}",
        .ok,
        "hi\n[exit code 0, elapsed 1.23s]",
        "{\"exit_code\":0,\"elapsed_ms\":1230,\"killed\":\"none\"}",
        false,
    );

    try draw_state.redraw();

    const first = try draw_state.fixture.row(1, arena);
    try testing.expect(std.mem.startsWith(u8, first, " bash echo hi (.)"));
    const second = try draw_state.fixture.row(2, arena);
    try testing.expect(std.mem.startsWith(u8, second, " exit 0, 1.23s"));
    try testing.expect(std.mem.indexOf(u8, try draw_state.fixture.row(3, arena), "hi") == null);
}

test "a killed bash call says why in one line" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var draw_state: Draw = undefined;
    try draw_state.init(12, 40);
    defer draw_state.deinit();
    draw_state.tool(
        "bash",
        "{\"command\":\"sleep 30\",\"timeout\":1,\"cwd\":\".\"}",
        .ok,
        "[timed out after 1s, killed, elapsed 1.00s]",
        "{\"exit_code\":null,\"elapsed_ms\":1000,\"killed\":\"timed_out\"}",
        false,
    );

    try draw_state.redraw();

    const second = try draw_state.fixture.row(2, arena);
    try testing.expect(std.mem.startsWith(u8, second, " timed out after 1.00s"));
}

test "a collapsed read call shows how much it read" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var draw_state: Draw = undefined;
    try draw_state.init(12, 40);
    defer draw_state.deinit();
    draw_state.tool(
        "read",
        "{\"files\":[{\"path\":\"a.txt\"}]}",
        .ok,
        "<file path=\"a.txt\" start=\"1\" end=\"2\">\n1:0| one\n</file>\n",
        "{\"files\":1,\"lines\":2}",
        false,
    );

    try draw_state.redraw();

    const second = try draw_state.fixture.row(2, arena);
    try testing.expect(std.mem.startsWith(u8, second, " 1 file(s), 2 lines"));
}

test "a failed call keeps its own call line" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var draw_state: Draw = undefined;
    try draw_state.init(12, 40);
    defer draw_state.deinit();
    draw_state.tool("write", "{\"path\":\"a.txt\",\"content\":\"SECRET\"}", .failed, "a.txt: PermissionDenied", "", false);

    try draw_state.redraw();

    const first = try draw_state.fixture.row(1, arena);
    try testing.expect(std.mem.startsWith(u8, first, " write a.txt"));
    try testing.expect(std.mem.indexOf(u8, first, "SECRET") == null);
    const second = try draw_state.fixture.row(2, arena);
    try testing.expect(std.mem.startsWith(u8, second, " a.txt: PermissionDenied"));
}

test "notices are red for errors and yellow when interrupted" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var draw_state: Draw = undefined;
    try draw_state.init(12, 20);
    defer draw_state.deinit();
    draw_state.notice(.err, "bad");
    draw_state.notice(.interrupted, "stop");

    try draw_state.redraw();

    try testing.expect(std.mem.startsWith(u8, try draw_state.fixture.row(0, arena), "bad"));
    try testing.expectEqual(@as(u8, 1), draw_state.fixture.style(0, 0).fg.index);
    try testing.expectEqual(@as(u8, 3), draw_state.fixture.style(0, 2).fg.index);
}

test "text wraps by display width and wide characters take two cells" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var draw_state: Draw = undefined;
    try draw_state.init(12, 10);
    defer draw_state.deinit();
    draw_state.assistant("\u{4f60}\u{597d}\u{4e16}\u{754c}\u{4f60}\u{597d}");

    try draw_state.redraw();

    const first = try draw_state.fixture.row(0, arena);
    try testing.expect(std.mem.startsWith(u8, first, "\u{4f60}"));
    try testing.expectEqual(@as(u8, 2), draw_state.fixture.win.readCell(0, 0).?.char.width);
    // five wide glyphs per ten column row
    const second = try draw_state.fixture.row(1, arena);
    try testing.expect(std.mem.startsWith(u8, second, "\u{597d}"));
}

test "the status rows show borders, the spinner and the footer" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var draw_state: Draw = undefined;
    try draw_state.init(10, 40);
    defer draw_state.deinit();
    draw_state.editor.insert("hi") catch unreachable;
    _ = draw_state.view.setWorking(true);

    try draw_state.redraw();

    // footer, prompt bottom border, prompt row, prompt top border
    try testing.expect(std.mem.startsWith(u8, try draw_state.fixture.row(9, arena), "fake · /tmp"));
    try testing.expect(std.mem.endsWith(u8, try draw_state.fixture.row(9, arena), "esc to interrupt"));
    try testing.expect(std.mem.startsWith(u8, try draw_state.fixture.row(8, arena), "────"));
    try testing.expect(std.mem.startsWith(u8, try draw_state.fixture.row(7, arena), "hi"));
    const top = try draw_state.fixture.row(6, arena);
    try testing.expect(std.mem.startsWith(u8, top, "─ ⣶ Working"));
    try testing.expect(std.mem.endsWith(u8, top, "────"));
}

test "an expanded tool shows every line of its output" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var draw_state: Draw = undefined;
    try draw_state.init(20, 20);
    defer draw_state.deinit();
    var output: std.ArrayList(u8) = .empty;
    for (0..5) |line| {
        try output.print(arena, "line {d}\n", .{line});
    }
    draw_state.tool("bash", "{\"command\":\"seq 5\",\"timeout\":10,\"cwd\":\".\"}", .ok, output.items, "", true);

    try draw_state.redraw();

    var seen: usize = 0;
    var row: u16 = 0;
    while (row < 20) : (row += 1) {
        const text = try draw_state.fixture.row(row, arena);
        if (std.mem.indexOf(u8, text, "line ") != null) seen += 1;
    }
    try testing.expectEqual(@as(usize, 5), seen);
}

test "a notice stays on one line and ends in an ellipsis" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var draw_state: Draw = undefined;
    try draw_state.init(12, 20);
    defer draw_state.deinit();
    draw_state.notice(.err, "a very long error message that will not fit\nand a second line");

    try draw_state.redraw();

    const row = try draw_state.fixture.row(0, arena);
    try testing.expect(std.mem.endsWith(u8, row, "…"));
    try testing.expect(std.mem.indexOf(u8, try draw_state.fixture.row(1, arena), "second") == null);
}

test "a scrolled up view keeps its rows when new output arrives" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var draw_state: Draw = undefined;
    try draw_state.init(8, 20);
    defer draw_state.deinit();
    draw_state.assistant("one");
    draw_state.assistant("two");
    draw_state.assistant("three");
    try draw_state.redraw();

    draw_state.view.scrollUp(1);
    try draw_state.redraw();
    try testing.expect(!draw_state.view.follow);
    try testing.expect(std.mem.startsWith(u8, try draw_state.fixture.row(0, arena), "one"));

    draw_state.assistant("four");
    try draw_state.redraw();
    try testing.expect(std.mem.startsWith(u8, try draw_state.fixture.row(0, arena), "one"));
}

test "the wheel and the page keys move the view and it follows the bottom again" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var draw_state: Draw = undefined;
    try draw_state.init(8, 20);
    defer draw_state.deinit();
    draw_state.assistant("one");
    draw_state.assistant("two");
    draw_state.assistant("three");
    try draw_state.redraw();
    try testing.expect(draw_state.view.follow);

    draw_state.view.scrollUp(3);
    try draw_state.redraw();
    try testing.expect(std.mem.startsWith(u8, try draw_state.fixture.row(0, arena), "one"));

    draw_state.view.pageDown();
    try draw_state.redraw();
    try testing.expect(std.mem.startsWith(u8, try draw_state.fixture.row(3, arena), "three"));
    try testing.expect(draw_state.view.follow);

    draw_state.assistant("four");
    try draw_state.redraw();
    try testing.expect(std.mem.startsWith(u8, try draw_state.fixture.row(3, arena), "four"));
}

test "submitting jumps to the newest output" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var draw_state: Draw = undefined;
    try draw_state.init(8, 20);
    defer draw_state.deinit();
    draw_state.assistant("one");
    draw_state.assistant("two");
    draw_state.assistant("three");
    try draw_state.redraw();
    draw_state.view.scrollUp(3);
    try draw_state.redraw();

    draw_state.view.toBottom();
    try draw_state.redraw();
    try testing.expect(std.mem.startsWith(u8, try draw_state.fixture.row(3, arena), "three"));
}

test "the view follows a reply taller than the viewport" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var draw_state: Draw = undefined;
    try draw_state.init(8, 20);
    defer draw_state.deinit();
    draw_state.assistant("one");
    draw_state.assistant("a\nb\nc\nd\ne\nf");

    try draw_state.redraw();

    // The bottom rows of the tall item are visible and the view keeps following.
    try testing.expect(std.mem.startsWith(u8, try draw_state.fixture.row(3, arena), "f"));
    try testing.expect(draw_state.view.follow);

    draw_state.assistant("last");
    try draw_state.redraw();
    try testing.expect(std.mem.startsWith(u8, try draw_state.fixture.row(3, arena), "last"));
}

test "scrolling back to the bottom follows new output again" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var draw_state: Draw = undefined;
    try draw_state.init(8, 20);
    defer draw_state.deinit();
    draw_state.assistant("one");
    draw_state.assistant("two");
    draw_state.assistant("three");
    try draw_state.redraw();

    draw_state.view.scrollUp(1);
    try draw_state.redraw();
    try testing.expect(!draw_state.view.follow);

    draw_state.view.scrollDown(1);
    try draw_state.redraw();
    try testing.expect(draw_state.view.follow);

    draw_state.assistant("four");
    try draw_state.redraw();
    try testing.expect(std.mem.startsWith(u8, try draw_state.fixture.row(3, arena), "four"));
}

test "a twenty line prompt draws eight rows and keeps the transcript height" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var draw_state: Draw = undefined;
    try draw_state.init(20, 20);
    defer draw_state.deinit();
    for (0..20) |line| {
        try draw_state.editor.insert("l");
        try draw_state.editor.insert(try std.fmt.allocPrint(arena, "{d}", .{line}));
        if (line < 19) try draw_state.editor.newline();
    }

    try draw_state.redraw();

    // footer 19, bottom border 18, eight prompt rows 10-17, top border 9, transcript 0-8
    try testing.expect(std.mem.startsWith(u8, try draw_state.fixture.row(19, arena), "fake · /tmp"));
    try testing.expect(std.mem.startsWith(u8, try draw_state.fixture.row(18, arena), "────"));
    try testing.expect(std.mem.startsWith(u8, try draw_state.fixture.row(17, arena), "l19"));
    try testing.expect(std.mem.startsWith(u8, try draw_state.fixture.row(10, arena), "l12"));
    try testing.expect(std.mem.startsWith(u8, try draw_state.fixture.row(9, arena), "────"));
    try testing.expect(std.mem.indexOf(u8, try draw_state.fixture.row(8, arena), "─") == null);
}
