//! Mouse handling that the view's widgets share.

const std = @import("std");
const vaxis = @import("vaxis");

const vxfw = vaxis.vxfw;

/// Asks for the mouse `shape` without asking for a frame. The TUI draws a
/// frame only when the shape changes, so motion over one widget draws none.
pub fn setShape(ctx: *vxfw.EventContext, shape: vaxis.Mouse.Shape) std.mem.Allocator.Error!void {
    const redraw = ctx.redraw;
    try ctx.addCmd(.{ .set_mouse_shape = shape });
    ctx.redraw = redraw;
}

/// The handlers of a clickable widget with the state `T`.
pub fn Handlers(comptime T: type) type {
    return struct {
        /// Runs when the left button is released over the widget.
        click: fn (self: *T, ctx: *vxfw.EventContext) anyerror!void,
        /// Runs for each mouse event over the widget, before `click`.
        hover: ?fn (self: *T, ctx: *vxfw.EventContext) anyerror!void = null,
    };
}

/// A widget with a click action. The mouse has the pointer shape over it. It
/// consumes only the click and asks for a frame after it. It draws nothing, so
/// the caller sets the size and cells of its surface.
pub fn clickable(comptime T: type, target: *T, comptime on: Handlers(T)) vxfw.Widget {
    const Clickable = struct {
        fn widget(self: *T) vxfw.Widget {
            return .{ .userdata = self, .drawFn = draw, .eventHandler = handleEvent };
        }

        fn draw(ptr: *anyopaque, _: vxfw.DrawContext) std.mem.Allocator.Error!vxfw.Surface {
            return vxfw.Surface.empty(widget(@ptrCast(@alignCast(ptr))));
        }

        fn handleEvent(ptr: *anyopaque, ctx: *vxfw.EventContext, event: vxfw.Event) anyerror!void {
            const self: *T = @ptrCast(@alignCast(ptr));
            const mouse = switch (event) {
                .mouse => |mouse| mouse,
                else => return,
            };
            try setShape(ctx, .pointer);
            if (on.hover) |hover| try hover(self, ctx);
            if (mouse.button != .left or mouse.type != .release) return;
            try on.click(self, ctx);
            ctx.consumeAndRedraw();
        }
    };
    return Clickable.widget(target);
}

const testing = std.testing;

test "a clickable widget shows the pointer and acts only when the left button is released" {
    const Counter = struct {
        const Self = @This();

        clicks: usize = 0,

        fn click(self: *Self, _: *vxfw.EventContext) !void {
            self.clicks += 1;
        }
    };
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    var counter: Counter = .{};
    const widget = clickable(Counter, &counter, .{ .click = Counter.click });
    const cases = [_]struct { vaxis.Mouse.Button, vaxis.Mouse.Type, bool }{
        .{ .none, .motion, false },
        .{ .left, .press, false },
        .{ .left, .drag, false },
        .{ .wheel_up, .press, false },
        .{ .right, .release, false },
        .{ .left, .release, true },
    };
    for (cases) |case| {
        counter.clicks = 0;
        var ctx: vxfw.EventContext = .{
            .io = testing.io,
            .alloc = arena_state.allocator(),
            .cmds = .empty,
            .redraw = false,
        };
        try widget.handleEvent(&ctx, .{
            .mouse = .{ .row = 0, .col = 0, .button = case[0], .mods = .{}, .type = case[1] },
        });
        try testing.expectEqual(@as(usize, @intFromBool(case[2])), counter.clicks);
        try testing.expectEqual(case[2], ctx.consume_event);
        try testing.expectEqual(case[2], ctx.redraw);
        try testing.expectEqual(vaxis.Mouse.Shape.pointer, ctx.cmds.items[0].set_mouse_shape);
    }
}
