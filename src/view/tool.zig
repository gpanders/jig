//! Tool renderers. The core does not render: it sends the call's arguments and
//! the result, and the view picks a renderer by tool name. A tool that ships no
//! renderer of its own gets the default one, so every tool is drawable.

const std = @import("std");
const vaxis = @import("vaxis");

const vxfw = vaxis.vxfw;

const tools = @import("../tools.zig");

const testing = std.testing;

pub const Renderers = struct {
    call: tools.CallRenderer,
    result: tools.ResultRenderer,
};

/// The renderers for a tool, by name.
pub fn lookup(name: []const u8) Renderers {
    inline for (tools.modules) |module| {
        if (!@hasDecl(module, "renderCall")) continue;
        if (std.mem.eql(u8, module.definition.name, name)) {
            return .{ .call = module.renderCall, .result = module.renderResult };
        }
    }
    return defaults;
}

/// The renderers for a tool that has none of its own.
pub const defaults: Renderers = .{ .call = defaultCall, .result = defaultResult };

/// Places what a renderer returned: content is laid out on the given
/// background, and a widget is drawn as the tool drew it. Returns null for
/// `.none`, so nothing is drawn.
pub fn place(arena: std.mem.Allocator, render: tools.Render, background: vaxis.Style) std.mem.Allocator.Error!?vxfw.Widget {
    switch (render) {
        .none => return null,
        .content => |content| return try layout(arena, content, background),
        .widget => |widget| return widget,
    }
}

/// Content on the given background. A newline starts a new line, and each line
/// wraps at the width it is given.
fn layout(arena: std.mem.Allocator, content: tools.content.Content, background: vaxis.Style) std.mem.Allocator.Error!vxfw.Widget {
    const spans = try arena.alloc(vaxis.Segment, content.len);
    for (content, 0..) |span, index| {
        spans[index] = .{
            .text = try lineBreaks(arena, span.text),
            .style = .{
                .fg = if (span.style.color) |color| .{ .index = color } else .default,
                .bg = background.bg,
                .bold = span.style.bold,
                .italic = span.style.italic,
            },
        };
    }
    const rich = try arena.create(vxfw.RichText);
    rich.* = .{ .text = spans, .base_style = background, .width_basis = .parent };
    return rich.widget();
}

/// Carriage returns become line breaks: the text layout breaks on `\n` only,
/// and a lone `\r` would be drawn or, in a CRLF pair, swallow the break.
fn lineBreaks(arena: std.mem.Allocator, text: []const u8) std.mem.Allocator.Error![]const u8 {
    if (std.mem.indexOfScalar(u8, text, '\r') == null) return text;
    var out: std.ArrayList(u8) = .empty;
    var index: usize = 0;
    while (index < text.len) : (index += 1) {
        if (text[index] != '\r') {
            try out.append(arena, text[index]);
            continue;
        }
        if (index + 1 < text.len and text[index + 1] == '\n') index += 1;
        try out.append(arena, '\n');
    }
    return out.items;
}

fn defaultCall(ctx: tools.CallContext) std.mem.Allocator.Error!tools.Render {
    return .{ .content = try tools.content.callLine(ctx.arena, ctx.name, ctx.args_json) };
}

/// One line while collapsed, so a failure is visible, and the full text once
/// the user expands it.
fn defaultResult(ctx: tools.ResultContext) std.mem.Allocator.Error!tools.Render {
    if (ctx.expanded) return .{ .content = try tools.content.text(ctx.arena, ctx.text) };
    const line = std.mem.sliceTo(ctx.text, '\n');
    if (line.len == 0) return .none;
    return .{ .content = try tools.content.text(ctx.arena, line) };
}

fn context(arena: std.mem.Allocator) vxfw.DrawContext {
    return .{
        .arena = arena,
        .min = .{},
        .max = .{ .width = 20, .height = null },
        .cell_size = .{},
    };
}

test "each builtin tool has its own renderers" {
    inline for (tools.modules) |module| {
        const renderers = lookup(module.definition.name);
        try testing.expect(renderers.call == module.renderCall);
        try testing.expect(renderers.result == module.renderResult);
        try testing.expect(renderers.call != defaults.call);
    }
}

test "a tool with no renderer of its own gets the default one" {
    const renderers = lookup("missing");
    try testing.expect(renderers.call == defaults.call);
    try testing.expect(renderers.result == defaults.result);
}

test "the default call shows the name in bold and the arguments" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const render = try defaults.call(.{ .arena = arena, .name = "grep", .args_json = "{}" });
    try testing.expectEqualStrings("grep", render.content[0].text);
    try testing.expect(render.content[0].style.bold);
    try testing.expectEqualStrings("{}", render.content[2].text);
}

test "the default result returns one line collapsed and the whole text expanded" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const collapsed = try defaults.result(.{ .arena = arena, .text = "one\ntwo", .details_json = "", .expanded = false });
    try testing.expectEqualStrings("one", collapsed.content[0].text);

    const open = try defaults.result(.{ .arena = arena, .text = "one\ntwo", .details_json = "", .expanded = true });
    try testing.expectEqualStrings("one\ntwo", open.content[0].text);
}

test "content is laid out on the background the view gives it" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    vxfw.DrawContext.init(.wcwidth);

    const render: tools.Render = .{ .content = try tools.content.text(arena, "one\ntwo") };
    const widget = (try place(arena, render, .{ .bg = .{ .index = 2 } })).?;
    const surface = try widget.draw(context(arena));

    try testing.expectEqual(@as(u16, 2), surface.size.height);
    try testing.expectEqual(@as(u8, 2), surface.readCell(0, 0).style.bg.index);
    try testing.expectEqualStrings("o", surface.readCell(0, 0).char.grapheme);
}

test "a span keeps its own styling and takes the view's background" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    vxfw.DrawContext.init(.wcwidth);

    const content = try tools.content.spans(arena, &.{
        .{ .text = "bold", .style = .{ .bold = true, .color = 3 } },
        .{ .text = " plain" },
    });
    const widget = (try place(arena, .{ .content = content }, .{ .bg = .{ .index = 2 } })).?;
    const surface = try widget.draw(context(arena));

    const bold = surface.readCell(0, 0).style;
    try testing.expect(bold.bold);
    try testing.expectEqual(@as(u8, 3), bold.fg.index);
    try testing.expectEqual(@as(u8, 2), bold.bg.index);
    try testing.expect(!surface.readCell(4, 0).style.bold);
}

test "a carriage return starts a new line" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    vxfw.DrawContext.init(.wcwidth);

    for ([_][]const u8{ "one\rtwo", "one\r\ntwo" }) |value| {
        const widget = (try place(arena, .{ .content = try tools.content.text(arena, value) }, .{})).?;
        const surface = try widget.draw(context(arena));
        try testing.expectEqual(@as(u16, 2), surface.size.height);
        try testing.expectEqualStrings("t", surface.readCell(0, 1).char.grapheme);
    }
}

test "a widget is placed as the tool drew it" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    vxfw.DrawContext.init(.wcwidth);

    const own: vxfw.Text = .{ .text = "hi", .style = .{ .bg = .{ .index = 4 } }, .width_basis = .parent };
    const widget = (try place(arena, .{ .widget = own.widget() }, .{ .bg = .{ .index = 2 } })).?;
    const surface = try widget.draw(context(arena));

    try testing.expectEqual(@as(u8, 4), surface.readCell(0, 0).style.bg.index);
}

test "none draws nothing and empty content draws no rows" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    vxfw.DrawContext.init(.wcwidth);

    try testing.expect(try place(arena, .none, .{}) == null);

    const empty = (try place(arena, .{ .content = &.{} }, .{})).?;
    try testing.expectEqual(@as(u16, 0), (try empty.draw(context(arena))).size.height);
}
