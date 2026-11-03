//! Tool call and result widgets. The core does not render: it sends the call's
//! arguments and the result as JSON, and the view picks a renderer by tool
//! name. A tool that ships no renderer of its own gets the default one, so
//! every tool is drawable.

const std = @import("std");
const vaxis = @import("vaxis");

const vxfw = vaxis.vxfw;

const tools = @import("../tools.zig");

const testing = std.testing;

pub const CallContext = struct {
    arena: std.mem.Allocator,
    /// The tool that was called.
    name: []const u8,
    /// The call's arguments, as JSON.
    args_json: []const u8,
    style: vaxis.Style,
};

pub const ResultContext = struct {
    arena: std.mem.Allocator,
    /// The text the model sees.
    text: []const u8,
    /// The tool's details, as JSON. Empty when the tool has none.
    details_json: []const u8,
    /// True when the user expanded this call.
    expanded: bool,
    style: vaxis.Style,
};

/// Draws the call, or returns null to hide it.
pub const CallRenderer = *const fn (CallContext) std.mem.Allocator.Error!?vxfw.Widget;
/// Draws the result, or returns null to hide it.
pub const ResultRenderer = *const fn (ResultContext) std.mem.Allocator.Error!?vxfw.Widget;

pub const Widget = vxfw.Widget;
pub const Error = std.mem.Allocator.Error;

pub const Renderers = struct {
    call: CallRenderer,
    result: ResultRenderer,
};

/// The renderers for a tool, by name.
pub fn lookup(name: []const u8) Renderers {
    const table = .{
        .{ .name = tools.read.definition.name, .renderers = Renderers{ .call = tools.read.renderCall, .result = tools.read.renderResult } },
        .{ .name = tools.write.definition.name, .renderers = Renderers{ .call = tools.write.renderCall, .result = tools.write.renderResult } },
        .{ .name = tools.edit.definition.name, .renderers = Renderers{ .call = tools.edit.renderCall, .result = tools.edit.renderResult } },
        .{ .name = tools.bash.definition.name, .renderers = Renderers{ .call = tools.bash.renderCall, .result = tools.bash.renderResult } },
    };
    inline for (table) |entry| {
        if (std.mem.eql(u8, entry.name, name)) return entry.renderers;
    }
    return defaults;
}

/// The renderers for a tool that has none of its own.
pub const defaults: Renderers = .{ .call = defaultCall, .result = defaultResult };

/// The name in bold, then the parameters.
pub fn callLine(ctx: CallContext, params: []const u8) std.mem.Allocator.Error!vxfw.Widget {
    const spans = try ctx.arena.alloc(vaxis.Segment, 3);
    spans[0] = .{ .text = ctx.name, .style = .{ .bg = ctx.style.bg, .bold = true } };
    spans[1] = .{ .text = " ", .style = ctx.style };
    spans[2] = .{ .text = params, .style = ctx.style };
    const rich = try ctx.arena.create(vxfw.RichText);
    rich.* = .{ .text = spans, .base_style = ctx.style, .width_basis = .parent };
    return rich.widget();
}

/// Text that wraps at the width it is given.
pub fn text(ctx: ResultContext, content: []const u8) std.mem.Allocator.Error!vxfw.Widget {
    const widget = try ctx.arena.create(vxfw.Text);
    widget.* = .{
        .text = content,
        .style = ctx.style,
        .softwrap = true,
        .width_basis = .parent,
    };
    return widget.widget();
}

/// The first line of a text, for a collapsed block.
pub fn firstLine(text_value: []const u8) []const u8 {
    return text_value[0 .. std.mem.indexOfScalar(u8, text_value, '\n') orelse text_value.len];
}

fn defaultCall(ctx: CallContext) std.mem.Allocator.Error!?vxfw.Widget {
    return try callLine(ctx, ctx.args_json);
}

/// One line while collapsed, so a failure is visible, and the full text once
/// the user expands it.
fn defaultResult(ctx: ResultContext) std.mem.Allocator.Error!?vxfw.Widget {
    if (ctx.expanded) return try text(ctx, ctx.text);
    const line = firstLine(ctx.text);
    if (line.len == 0) return null;
    return try text(ctx, line);
}

fn context(arena: std.mem.Allocator) vxfw.DrawContext {
    return .{
        .arena = arena,
        .min = .{},
        .max = .{ .width = 20, .height = null },
        .cell_size = .{},
    };
}

fn rowText(arena: std.mem.Allocator, surface: vxfw.Surface, row: u16) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var col: u16 = 0;
    while (col < surface.size.width) : (col += 1) {
        try out.appendSlice(arena, surface.readCell(col, row).char.grapheme);
    }
    return std.mem.trimEnd(u8, out.items, " ");
}

test "a tool with no renderer of its own gets the default one" {
    const renderers = lookup("missing");
    try testing.expect(renderers.call == defaults.call);
    try testing.expect(renderers.result == defaults.result);
}

test "the default call shows the name and the arguments" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    vxfw.DrawContext.init(.wcwidth);

    const widget = (try defaults.call(.{ .arena = arena, .name = "grep", .args_json = "{}", .style = .{} })).?;
    const surface = try widget.draw(context(arena));
    try testing.expectEqualStrings("grep {}", try rowText(arena, surface, 0));
}

test "the default result shows one line collapsed and all of it expanded" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    vxfw.DrawContext.init(.wcwidth);

    const ctx: ResultContext = .{ .arena = arena, .text = "one\ntwo", .details_json = "", .expanded = false, .style = .{} };
    const collapsed = (try defaults.result(ctx)).?;
    try testing.expectEqual(@as(u16, 1), (try collapsed.draw(context(arena))).size.height);

    const open = (try defaults.result(.{ .arena = arena, .text = "one\ntwo", .details_json = "", .expanded = true, .style = .{} })).?;
    try testing.expectEqual(@as(u16, 2), (try open.draw(context(arena))).size.height);
}
